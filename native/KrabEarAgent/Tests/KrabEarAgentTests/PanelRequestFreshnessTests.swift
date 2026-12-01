/*
 PanelRequestFreshnessTests — регресс волны K5b по находкам ChatGPT PD-02, SCH-02, SCH-03,
 SCH-04, MTG-01, MTG-02 (Swift UI приватности, планировщика записей и отчёта встречи).

 Три части:
 1) поведенческие тесты поколений запросов (`LatestRequestGate`, `PanelRequestState`);
 2) тесты реального контроллера без живого IPC: IPC подменяется швом
    `PanelRequestState.callOverride`, тосты — `PanelRequestState.toast`; ответ первого запроса
    приходит ПОСЛЕ второго через управляемые ворота-семафоры, ожидания идут по условию;
 3) source-контракты на проводку (UI не поднимаем, проверяем реальный source).

 Тесты stale-async обязаны падать без проверки поколения: после снятия ворот старый ответ
 применяется последним и затирает свежее состояние (проверяется по содержимому карточки).
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Помощники тестов

private final class K5bBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    @discardableResult
    func mutate<Output>(_ body: (inout Value) -> Output) -> Output {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// IPC-заглушка с управляемыми воротами: подходящие под `shouldBlock` вызовы стоят на фоновом
/// потоке, пока тест не вызовет `release()`. Считает начатые и завершённые вызовы по методам.
private final class K5bControlledIPC: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let shouldBlock: @Sendable (String, [String: Any]) -> Bool
    private let handler: PanelIPCCall
    private var started: [String: Int] = [:]
    private var finished: [String: Int] = [:]

    init(
        shouldBlock: @escaping @Sendable (String, [String: Any]) -> Bool = { _, _ in false },
        handler: @escaping PanelIPCCall
    ) {
        self.shouldBlock = shouldBlock
        self.handler = handler
    }

    var call: PanelIPCCall {
        return { [self] method, params in
            self.record(method, isStart: true)
            defer { self.record(method, isStart: false) }
            if self.shouldBlock(method, params) {
                // Страховка: упавший тест не должен навсегда занять рабочий поток.
                _ = self.gate.wait(timeout: .now() + 30)
            }
            return try self.handler(method, params)
        }
    }

    /// Отпускает один заблокированный вызов.
    func release() { gate.signal() }

    func startedCount(_ method: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return started[method] ?? 0
    }

    func finishedCount(_ method: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return finished[method] ?? 0
    }

    private func record(_ method: String, isStart: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if isStart {
            started[method, default: 0] += 1
        } else {
            finished[method, default: 0] += 1
        }
    }
}

private func k5bPrivacyResponse(privacy: Bool) -> [String: Any] {
    let storage: [String: Any] = ["item_count": 3, "transcripts_count": 1, "total_data_mb": 1.5]
    let retention: [String: Any] = ["auto_purge_enabled": false, "auto_purge_retention_days": 30]
    let audit: [String: Any] = ["total_events": 2]
    let result: [String: Any] = [
        "ok": true,
        "privacy_mode": privacy,
        "encryption_enabled": false,
        "storage": storage,
        "retention": retention,
        "audit": audit,
        "purge_available": false,
    ]
    return ["ok": true, "result": result]
}

private func k5bSchedulesResponse(_ labels: [String]) -> [String: Any] {
    let schedules: [[String: Any]] = labels.enumerated().map { index, label in
        [
            "id": "sched-\(index)-\(label)",
            "start_time": "2030-01-0\(index + 1)T10:00:00Z",
            "duration_sec": 1800,
            "label": label,
            "status": "pending",
        ]
    }
    return ["ok": true, "result": ["schedules": schedules, "count": schedules.count]]
}

private func k5bMeetingResponse(summary: String) -> [String: Any] {
    let result: [String: Any] = [
        "ok": true,
        "summary": summary,
        "summary_is_llm": false,
        "action_items": [String](),
        "decisions": [String](),
        "questions": [String](),
        "speakers": [[String: Any]](),
        "speaker_count": 0,
        "word_count": 0,
        "ts": "2030-01-01 10:00",
        "markdown": "# \(summary)",
    ]
    return ["ok": true, "result": result]
}

@MainActor
private func k5bDescendants(of view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap { k5bDescendants(of: $0) }
}

@MainActor
private func k5bLabels(in root: NSView) -> [String] {
    k5bDescendants(of: root).compactMap { ($0 as? NSTextField)?.stringValue }
}

@MainActor
private func k5bPrivacyToggle(in root: NSView) -> NSButton? {
    k5bDescendants(of: root)
        .compactMap { $0 as? NSButton }
        .first { $0.accessibilityLabel()?.hasPrefix("Режим приватности") == true }
}

// MARK: - 1. Поколения запросов

/// Без @MainActor: тесты поколений гоняют код из нескольких потоков.
final class PanelRequestFreshnessPureTests: XCTestCase {
    func test_gate_onlyLatestTokenIsCurrent() {
        let gate = LatestRequestGate()
        let first = gate.begin()
        XCTAssertTrue(gate.isCurrent(first))
        let second = gate.begin()
        XCTAssertFalse(gate.isCurrent(first), "после нового запроса прежний токен устарел")
        XCTAssertTrue(gate.isCurrent(second))
    }

    func test_gate_tokensAreUniqueUnderConcurrentBegin() {
        let gate = LatestRequestGate()
        let tokens = K5bBox<[Int]>([])
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            let token = gate.begin()
            tokens.mutate { $0.append(token) }
        }
        let all = tokens.get()
        XCTAssertEqual(Set(all).count, 200)
        XCTAssertEqual(all.filter { gate.isCurrent($0) }.count, 1, "актуален ровно один — последний выданный")
    }

    func test_state_gatesOfDifferentSourcesAreIndependent() {
        let state = PanelRequestState()
        let geminiToken = state.privacyGate(isClaudeDesign: false).begin()
        _ = state.privacyGate(isClaudeDesign: true).begin()
        XCTAssertTrue(state.privacyGate(isClaudeDesign: false).isCurrent(geminiToken),
                      "запрос CD-карточки не должен обесценивать Gemini-карточку")
        let schedulerToken = state.scheduler.begin()
        _ = state.meetingOpen.begin()
        XCTAssertTrue(state.scheduler.isCurrent(schedulerToken), "планировщик и встреча не связаны")
    }

    func test_state_ipcCallPrefersOverride() throws {
        let state = PanelRequestState()
        let client = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        state.callOverride = { method, _ in ["echo": method] }
        let response = try state.ipcCall(client)("probe", [:])
        XCTAssertEqual(response["echo"] as? String, "probe")
    }
}

// MARK: - 2. Реальный контроллер

@MainActor
final class PanelRequestFreshnessControllerTests: XCTestCase {
    private var quiet: QuietAlertSheetPresenter!
    private let toasts = K5bBox<[String]>([])

    override func setUp() {
        super.setUp()
        quiet = QuietTestUI.install(in: self)
        _ = NSApplication.shared
        toasts.mutate { $0.removeAll() }
    }

    /// Контроллер без живого IPC. Его начальные загрузки идут в несуществующий сокет и падают;
    /// тест сразу ставит свой шов и новые запросы, так что те результаты устарели по токену.
    private func makePanel(withWindow: Bool = false) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        let log = toasts
        if withWindow {
            let panel = HistoryPanelController(
                ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
                settingsProvider: { .default }, settingsUpdater: { _ in .default },
                onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
                onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
            )
            panel.panelRequestState.toast = { message, _ in log.mutate { $0.append(message) } }
            return panel
        }
        let panel = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        panel.panelRequestState.toast = { message, _ in log.mutate { $0.append(message) } }
        return panel
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func drain(_ seconds: TimeInterval = 0.3) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func immediate(_ handler: @escaping PanelIPCCall) -> K5bControlledIPC {
        K5bControlledIPC(handler: handler)
    }

    // MARK: PD-02: устаревший GET не перезаписывает свежее состояние

    func test_privacy_lateStaleResponseDoesNotOverwriteNewerState() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        state.callOverride = immediate { _, _ in k5bPrivacyResponse(privacy: false) }.call
        let section = panel.buildPrivacyDashboardSection()

        let stale = K5bControlledIPC(shouldBlock: { _, _ in true }) { _, _ in k5bPrivacyResponse(privacy: false) }
        state.callOverride = stale.call
        panel.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)
        let fresh = immediate { _, _ in k5bPrivacyResponse(privacy: true) }
        state.callOverride = fresh.call
        panel.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)

        XCTAssertTrue(waitUntil { k5bPrivacyToggle(in: section)?.state == .on }, "свежий ответ должен показать .on")
        stale.release()
        XCTAssertTrue(waitUntil { stale.finishedCount("get_privacy_dashboard") == 1 })
        drain()
        XCTAssertEqual(k5bPrivacyToggle(in: section)?.state, .on, "запоздалый старый ответ затёр свежее состояние")
    }

    func test_privacy_lateStaleFailureDoesNotShowNoData() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        state.callOverride = immediate { _, _ in k5bPrivacyResponse(privacy: true) }.call
        let section = panel.buildPrivacyDashboardSection()

        let stale = K5bControlledIPC(shouldBlock: { _, _ in true }) { _, _ in throw IPCError.timeout }
        state.callOverride = stale.call
        panel.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)
        let fresh = immediate { _, _ in k5bPrivacyResponse(privacy: true) }
        state.callOverride = fresh.call
        panel.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)

        XCTAssertTrue(waitUntil { k5bPrivacyToggle(in: section)?.state == .on })
        stale.release()
        XCTAssertTrue(waitUntil { stale.finishedCount("get_privacy_dashboard") == 1 })
        drain()
        XCTAssertFalse(k5bLabels(in: section).contains("Нет данных — бэкенд недоступен"),
                       "поздняя ошибка старого запроса не должна затирать свежую карточку")
        XCTAssertEqual(k5bPrivacyToggle(in: section)?.state, .on)
    }

    // MARK: PD-02: пока идёт запись, активный переключатель не возвращается

    func test_privacy_rebuildDuringWriteKeepsToggleUnconfirmedUntilWriteEnds() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        let backend = immediate { _, _ in k5bPrivacyResponse(privacy: true) }
        state.callOverride = backend.call
        let section = panel.buildPrivacyDashboardSection()

        XCTAssertTrue(waitUntil {
            let toggle = k5bPrivacyToggle(in: section)
            return toggle?.state == .on && toggle?.isEnabled == true
        })
        XCTAssertTrue(k5bLabels(in: section).contains("Вкл"), "до записи бейдж показывает подтверждённое «Вкл»")

        panel.privacyWriteBegan()
        XCTAssertEqual(state.privacyWritesInFlight, 1)
        var toggle = try XCTUnwrap(k5bPrivacyToggle(in: section))
        XCTAssertEqual(toggle.state, .mixed)
        XCTAssertFalse(toggle.isEnabled)
        XCTAssertTrue(k5bLabels(in: section).contains(HistoryPanelController.pdPrivacyWritingText))
        XCTAssertFalse(k5bLabels(in: section).contains("Вкл"), "бейдж не должен держать старое «Вкл» во время записи")

        // «Обновить» посреди записи: rebuild не возвращает активный переключатель.
        let before = backend.finishedCount("get_privacy_dashboard")
        panel.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)
        XCTAssertTrue(waitUntil { backend.finishedCount("get_privacy_dashboard") > before })
        drain()
        toggle = try XCTUnwrap(k5bPrivacyToggle(in: section))
        XCTAssertEqual(toggle.state, .mixed, "rebuild во время записи вернул активный переключатель")
        XCTAssertFalse(toggle.isEnabled)

        panel.privacyWriteFinished(saved: true)
        XCTAssertEqual(state.privacyWritesInFlight, 0)
        XCTAssertTrue(waitUntil {
            let confirmed = k5bPrivacyToggle(in: section)
            return confirmed?.state == .on && confirmed?.isEnabled == true
        }, "после подтверждения записи карточка снова показывает подтверждённое состояние")
    }

    // MARK: SCH-02: устаревший список планировщика

    func test_scheduler_lateStaleListDoesNotOverwriteNewerList() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        state.callOverride = immediate { _, _ in k5bSchedulesResponse([]) }.call
        let section = panel.buildRecordingSchedulerSection()

        let stale = K5bControlledIPC(shouldBlock: { _, _ in true }) { _, _ in k5bSchedulesResponse(["Alpha"]) }
        state.callOverride = stale.call
        panel.fetchAndRebuildSchedulerCard()
        let fresh = immediate { _, _ in k5bSchedulesResponse(["Bravo"]) }
        state.callOverride = fresh.call
        panel.fetchAndRebuildSchedulerCard()

        XCTAssertTrue(waitUntil { k5bLabels(in: section).contains("Bravo") })
        stale.release()
        XCTAssertTrue(waitUntil { stale.finishedCount("list_scheduled_recordings") == 1 })
        drain()
        let labels = k5bLabels(in: section)
        XCTAssertTrue(labels.contains("Bravo"))
        XCTAssertFalse(labels.contains("Alpha"), "запоздалый старый список затёр новый")
    }

    func test_scheduler_lateStaleFailureDoesNotShowUnavailable() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        state.callOverride = immediate { _, _ in k5bSchedulesResponse([]) }.call
        let section = panel.buildRecordingSchedulerSection()

        let stale = K5bControlledIPC(shouldBlock: { _, _ in true }) { _, _ in throw IPCError.timeout }
        state.callOverride = stale.call
        panel.fetchAndRebuildSchedulerCard()
        let fresh = immediate { _, _ in k5bSchedulesResponse(["Bravo"]) }
        state.callOverride = fresh.call
        panel.fetchAndRebuildSchedulerCard()

        XCTAssertTrue(waitUntil { k5bLabels(in: section).contains("Bravo") })
        stale.release()
        XCTAssertTrue(waitUntil { stale.finishedCount("list_scheduled_recordings") == 1 })
        drain()
        XCTAssertFalse(k5bLabels(in: section).contains("Список запланированных записей недоступен"))
        XCTAssertTrue(k5bLabels(in: section).contains("Bravo"))
    }

    // MARK: SCH-03: ответ на отправку A не затирает черновик B

    private struct SchedulerWidgets {
        let date: NSDatePicker
        let duration: NSTextField
        let label: NSTextField
        let button: NSButton
    }

    private func schedulerWidgets(in section: NSView) throws -> SchedulerWidgets {
        let all = k5bDescendants(of: section)
        let date = try XCTUnwrap(all.compactMap { $0 as? NSDatePicker }.first)
        let fields = all.compactMap { $0 as? NSTextField }
        let duration = try XCTUnwrap(fields.first { $0.placeholderString == "30" })
        let label = try XCTUnwrap(fields.first { ($0.placeholderString ?? "").hasPrefix("Описание") })
        let button = try XCTUnwrap(all.compactMap { $0 as? NSButton }.first { $0.title == "Запланировать" })
        return SchedulerWidgets(date: date, duration: duration, label: label, button: button)
    }

    private func scheduleBackend(
        blockSchedule: Bool,
        scheduleResult: @escaping @Sendable () throws -> [String: Any]
    ) -> K5bControlledIPC {
        K5bControlledIPC(shouldBlock: { method, _ in blockSchedule && method == "schedule_recording" }) { method, _ in
            switch method {
            case "schedule_recording": return try scheduleResult()
            default: return k5bSchedulesResponse([])
            }
        }
    }

    func test_scheduler_successKeepsDraftTypedWhileRequestWasInFlight() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        let backend = scheduleBackend(blockSchedule: true) { ["ok": true, "result": ["schedule": ["id": "x"]]] }
        state.callOverride = backend.call
        let section = panel.buildRecordingSchedulerSection()
        let widgets = try schedulerWidgets(in: section)

        widgets.duration.stringValue = "45"
        widgets.label.stringValue = "A"
        panel.onScheduleRecording(widgets.button)
        XCTAssertFalse(widgets.button.isEnabled, "кнопка блокируется на время отправки")

        // Пока ответ на A в пути, пользователь вводит черновик B.
        widgets.duration.stringValue = "60"
        widgets.label.stringValue = "B"
        let draftDate = widgets.date.dateValue.addingTimeInterval(7200)
        widgets.date.dateValue = draftDate
        let draftDateRead = widgets.date.dateValue

        backend.release()
        XCTAssertTrue(waitUntil { widgets.button.isEnabled }, "ответ должен вернуть кнопку")
        XCTAssertEqual(widgets.label.stringValue, "B", "ответ на A стёр черновик B")
        XCTAssertEqual(widgets.duration.stringValue, "60")
        XCTAssertEqual(widgets.date.dateValue, draftDateRead)
        XCTAssertTrue(toasts.get().contains("Запись запланирована"))
    }

    func test_scheduler_successResetsFieldsThatWereNotEdited() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        let backend = scheduleBackend(blockSchedule: true) { ["ok": true, "result": ["schedule": ["id": "x"]]] }
        state.callOverride = backend.call
        let section = panel.buildRecordingSchedulerSection()
        let widgets = try schedulerWidgets(in: section)

        widgets.duration.stringValue = "45"
        widgets.label.stringValue = "A"
        panel.onScheduleRecording(widgets.button)
        backend.release()
        XCTAssertTrue(waitUntil { widgets.button.isEnabled })
        XCTAssertEqual(widgets.label.stringValue, "")
        XCTAssertEqual(widgets.duration.stringValue, "")
    }

    func test_scheduler_secondClickWhileInFlightDoesNotSendDuplicate() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        let backend = scheduleBackend(blockSchedule: true) { ["ok": true, "result": ["schedule": ["id": "x"]]] }
        state.callOverride = backend.call
        let section = panel.buildRecordingSchedulerSection()
        let widgets = try schedulerWidgets(in: section)

        widgets.duration.stringValue = "45"
        panel.onScheduleRecording(widgets.button)
        panel.onScheduleRecording(widgets.button)
        backend.release()
        XCTAssertTrue(waitUntil { widgets.button.isEnabled })
        drain()
        XCTAssertEqual(backend.startedCount("schedule_recording"), 1, "повторный клик создал дубликат расписания")
    }

    // MARK: SCH-04: обрыв IPC после записи — список обновляется, форма не сбрасывается

    func test_scheduler_transportFailureRefreshesListAndKeepsForm() throws {
        let panel = makePanel()
        let state = panel.panelRequestState
        let attempted = K5bBox(false)
        let backend = K5bControlledIPC(handler: { method, _ in
            switch method {
            case "schedule_recording":
                attempted.mutate { $0 = true }
                // Обрыв после фактического сохранения на стороне backend.
                throw IPCError.readFailed
            default:
                return attempted.get() ? k5bSchedulesResponse(["Saved"]) : k5bSchedulesResponse([])
            }
        })
        state.callOverride = backend.call
        let section = panel.buildRecordingSchedulerSection()
        let widgets = try schedulerWidgets(in: section)
        XCTAssertTrue(waitUntil { backend.finishedCount("list_scheduled_recordings") >= 1 })

        widgets.duration.stringValue = "45"
        widgets.label.stringValue = "A"
        panel.onScheduleRecording(widgets.button)

        XCTAssertTrue(waitUntil { k5bLabels(in: section).contains("Saved") },
                      "после сбоя отправки список обязан обновиться (запись могла сохраниться)")
        XCTAssertEqual(widgets.duration.stringValue, "45", "форма не сбрасывается при неизвестном исходе")
        XCTAssertEqual(widgets.label.stringValue, "A")
        XCTAssertTrue(widgets.button.isEnabled)
        XCTAssertTrue(toasts.get().contains { $0.contains("Проверьте список") },
                      "тост должен просить сверить список, а не сообщать однозначный отказ")
    }

    // MARK: MTG-01: запоздалый отчёт встречи A не показывается после запроса B

    func test_meeting_lateStaleReportIsNotPresentedAfterNewerRequest() throws {
        let panel = makePanel(withWindow: true)
        let state = panel.panelRequestState
        let backend = K5bControlledIPC(
            shouldBlock: { _, params in (params["id"] as? String) == "A" }
        ) { _, params in
            k5bMeetingResponse(summary: "report-\(params["id"] as? String ?? "?")")
        }
        state.callOverride = backend.call

        panel.requestMeetingReport(itemID: "A")
        panel.requestMeetingReport(itemID: "B")

        XCTAssertTrue(waitUntil { self.quiet.windowSheetTitles.filter { $0 == "Встреча" }.count == 1 },
                      "отчёт B должен быть показан")
        backend.release()
        XCTAssertTrue(waitUntil { backend.finishedCount("get_meeting_report") == 2 })
        drain()
        XCTAssertEqual(quiet.windowSheetTitles.filter { $0 == "Встреча" }.count, 1,
                       "запоздалый отчёт A показан поверх B")
    }

    func test_meeting_lateStaleFailureDoesNotShowAlertAfterSuccessfulNewerRequest() throws {
        let panel = makePanel(withWindow: true)
        let state = panel.panelRequestState
        let backend = K5bControlledIPC(
            shouldBlock: { _, params in (params["id"] as? String) == "A" }
        ) { _, params in
            if (params["id"] as? String) == "A" { throw IPCError.timeout }
            return k5bMeetingResponse(summary: "report-B")
        }
        state.callOverride = backend.call

        panel.requestMeetingReport(itemID: "A")
        panel.requestMeetingReport(itemID: "B")

        XCTAssertTrue(waitUntil { self.quiet.windowSheetTitles.filter { $0 == "Встреча" }.count == 1 })
        backend.release()
        XCTAssertTrue(waitUntil { backend.finishedCount("get_meeting_report") == 2 })
        drain()
        XCTAssertEqual(quiet.alertTitles.filter { $0 == "Встреча" }.count, 0,
                       "безымянный алерт об ошибке A появился поверх успешного B")
    }

    func test_meeting_singleRequestStillPresentsReport() throws {
        let panel = makePanel(withWindow: true)
        panel.panelRequestState.callOverride = immediate { _, _ in k5bMeetingResponse(summary: "only") }.call
        panel.requestMeetingReport(itemID: "A")
        XCTAssertTrue(waitUntil { self.quiet.windowSheetTitles.filter { $0 == "Встреча" }.count == 1 })
    }
}

// MARK: - MTG-02: копирование дайджеста встречи

@MainActor
final class MeetingReportCopyTests: XCTestCase {
    private func makeReport() -> MeetingReportViewController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return MeetingReportViewController(
            summary: "s", summaryIsLLM: false, actionItems: [], decisions: [], questions: [],
            speakers: [], speakerCount: 0, wordCount: 0, ts: "", markdown: "# digest",
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc)
        )
    }

    func test_failedPasteboardWrite_doesNotReportCopied() {
        let report = makeReport()
        let messages = K5bBox<[String]>([])
        let written = K5bBox<[String]>([])
        report.pasteboardWriter = { text in
            written.mutate { $0.append(text) }
            return false
        }
        report.copyFeedback = { message in messages.mutate { $0.append(message) } }
        report.onCopyMarkdown()
        XCTAssertEqual(written.get(), ["# digest"])
        XCTAssertFalse(messages.get().contains("Скопировано"), "ложное «Скопировано» при отказе записи в буфер")
        XCTAssertEqual(messages.get(), ["Не удалось скопировать в буфер обмена"])
    }

    func test_successfulPasteboardWrite_reportsCopied() {
        let report = makeReport()
        let messages = K5bBox<[String]>([])
        report.pasteboardWriter = { _ in true }
        report.copyFeedback = { message in messages.mutate { $0.append(message) } }
        report.onCopyMarkdown()
        XCTAssertEqual(messages.get(), ["Скопировано"])
    }
}

// MARK: - 3. Source-контракты проводки

final class PanelRequestFreshnessSourceContractTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent("Sources/KrabEarAgent/\(name)"), encoding: .utf8)
    }

    /// Тело функции по маркеру: от первой `{` после маркера до парной `}`.
    private func body(of marker: String, in src: String) throws -> String {
        let start = try XCTUnwrap(src.range(of: marker), "нет \(marker)")
        let open = try XCTUnwrap(src[start.upperBound...].firstIndex(of: "{"))
        var depth = 0
        var index = open
        while index < src.endIndex {
            if src[index] == "{" { depth += 1 }
            if src[index] == "}" {
                depth -= 1
                if depth == 0 { return String(src[open...index]) }
            }
            index = src.index(after: index)
        }
        XCTFail("не нашлась парная скобка для \(marker)")
        return ""
    }

    func test_fetchesBeginGenerationBeforeIPCAndCheckItBeforeApplying() throws {
        let cases: [(file: String, marker: String, gate: String)] = [
            ("HistoryPanelController+PrivacyDashboard.swift",
             "func fetchAndRebuildPrivacyDashboardCard(", "gate"),
            ("HistoryPanelController+RecordingScheduler.swift",
             "func fetchAndRebuildSchedulerCard()", "state.scheduler"),
        ]
        for item in cases {
            let fn = try body(of: item.marker, in: try source(item.file))
            let begin = try XCTUnwrap(fn.range(of: "\(item.gate).begin()"), "\(item.marker): нет begin()")
            let ipc = try XCTUnwrap(fn.range(of: "DispatchQueue.global"), item.marker)
            XCTAssertLessThan(begin.lowerBound, ipc.lowerBound, "\(item.marker): токен берётся до ухода в фон")
            let check = try XCTUnwrap(fn.range(of: "\(item.gate).isCurrent(token)"), "\(item.marker): нет isCurrent")
            let main = try XCTUnwrap(fn.range(of: "DispatchQueue.main.async"), item.marker)
            XCTAssertGreaterThan(check.lowerBound, main.lowerBound, "\(item.marker): проверка поколения на main")
        }
    }

    func test_meetingOpen_checksGenerationInSuccessAndErrorBranches() throws {
        let fn = try body(
            of: "func requestMeetingReport(", in: try source("HistoryPanelController+MeetingMode.swift"))
        XCTAssertTrue(fn.contains("state.meetingOpen.begin()"))
        XCTAssertEqual(fn.components(separatedBy: "state.meetingOpen.isCurrent(token)").count - 1, 2,
                       "и успех, и ошибка обязаны сверять поколение")
        let action = try body(
            of: "@objc func onOpenMeeting()", in: try source("HistoryPanelController+MeetingMode.swift"))
        XCTAssertTrue(action.contains("requestMeetingReport(itemID:"))
    }

    func test_scheduleSubmit_refreshesListOutsideSuccessBranch() throws {
        let fn = try body(
            of: "@objc func onScheduleRecording(", in: try source("HistoryPanelController+RecordingScheduler.swift"))
        let unknown = try XCTUnwrap(fn.range(of: "case .unknown"))
        let refresh = try XCTUnwrap(fn.range(of: "self?.fetchAndRebuildSchedulerCard()"))
        XCTAssertGreaterThan(refresh.lowerBound, unknown.lowerBound,
                             "обновление списка обязано идти после разбора исхода, при любом исходе")
        XCTAssertTrue(fn.contains("schedulerSubmitInFlight"))
        XCTAssertTrue(fn.contains("SchedulerFormSnapshot("))
    }

    func test_privacyToggle_marksWriteBeforeMutationAndClearsBeforeRefetch() throws {
        let src = try source("HistoryPanelController+PrivacyDashboard.swift")
        let toggled = try body(of: "@objc func onPrivacyModeToggled(", in: src)
        let began = try XCTUnwrap(toggled.range(of: "privacyWriteBegan()"))
        let mutation = try XCTUnwrap(toggled.range(of: "performSettingsMutation("))
        XCTAssertLessThan(began.lowerBound, mutation.lowerBound)
        XCTAssertTrue(toggled.contains("privacyWriteFinished(saved: saved)"))

        let finished = try body(of: "func privacyWriteFinished(", in: src)
        let decrement = try XCTUnwrap(finished.range(of: "privacyWritesInFlight = max(0"))
        let refetch = try XCTUnwrap(finished.range(of: "fetchAndRebuildPrivacyDashboardCard("))
        XCTAssertLessThan(decrement.lowerBound, refetch.lowerBound)
    }

    func test_copyMarkdown_neverDiscardsPasteboardResult() throws {
        let src = try source("HistoryPanelController+MeetingMode.swift")
        let copy = try body(of: "@objc func onCopyMarkdown()", in: src)
        XCTAssertFalse(copy.contains("setString("), "запись идёт через проверяемый pasteboardWriter")
        XCTAssertTrue(copy.contains("if pasteboardWriter(markdown)"))
        XCTAssertTrue(src.contains("return pb.setString(text, forType: .string)"),
                      "результат NSPasteboard.setString обязан возвращаться, а не отбрасываться")
    }
}
