/*
 GlassFocusG2bStatusFreshnessTests — внешнее ревью G2b на `f00a60f0` (статус записи в шапке
 нового каркаса).

   - P2-01: опросы `get_recording_state` идут каждые 0,9 с и не ждут друг друга. Поздний ответ
     (или ошибка) старого запроса не откатывает статус и не портит счётчик неудач; медленный, но
     упорядоченный бэкенд не остаётся проигнорированным; свежесть считается от времени запроса;
   - P2-02: ради одной шапки нового каркаса опрашиваем только при видимом окне;
   - P2-03: выключение ключа, закрытие, скрытие и повторное открытие окна отменяют ответы в полёте;
   - P2-04: успешный ответ без булева `is_recording` — это «нет ответа», а не «Готов»;
   - P3: справка по клавишам не обещает ⌃⌘S при новом каркасе.

 IPC — подставной провайдер, отдающий ответы по команде теста (в любом порядке), без сокета и
 бэкенда. UserDefaults восстанавливаются в tearDown.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

@MainActor
final class GlassFocusG2bStatusFreshnessTests: XCTestCase {

    private static let idle = #"{"is_recording":false,"is_finalizing":false}"#
    private static let offline = GlassFocusStatus(.error, "Нет связи")

    private static func recording(_ seconds: Int) -> String {
        #"{"is_recording":true,"duration_sec":\#(seconds)}"#
    }

    private static func recordingStatus(_ seconds: Int) -> GlassFocusStatus {
        GlassFocusStatus(.recording, "Запись · \(HistoryPanelController.formatDuration(Double(seconds)))")
    }

    private var savedUse: Any?
    private var savedAppearance: Any?

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        let defaults = UserDefaults.standard
        savedUse = defaults.object(forKey: GlassFocusPreferences.enabledKey)
        savedAppearance = defaults.object(forKey: GlassFocusPreferences.appearanceKey)
        defaults.removeObject(forKey: GlassFocusPreferences.enabledKey)
        defaults.removeObject(forKey: GlassFocusPreferences.appearanceKey)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for (key, value) in [(GlassFocusPreferences.enabledKey, savedUse),
                             (GlassFocusPreferences.appearanceKey, savedAppearance)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    private func makeController(spy: GatedRecordingStateSpy,
                                previewEnabled: Bool = false) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-g2b-freshness.sock", socketProvider: spy)
        var draft = AgentSettings.default
        draft.realtimePreviewEnabled = previewEnabled
        let settings = draft
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { settings },
            settingsUpdater: { _ in settings },
            onToggleRecording: {},
            onRestartAgent: {},
            onStopAgent: {},
            onPasteHistoryItem: { _ in },
            onSwapRuEsDirection: {}
        )
    }

    /// Новый каркас, «История», окно считается видимым (настоящее окно здесь не показываем).
    private func makeVisibleGlassController(spy: GatedRecordingStateSpy) -> HistoryPanelController {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController(spy: spy)
        controller.panelVisibilityOverride = { true }
        controller.selectPanelTab(.history)
        return controller
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// Ход опроса: ждём, пока запрос дойдёт до транспорта, и возвращаем его номер у шпиона.
    private func issuePoll(_ controller: HistoryPanelController, _ spy: GatedRecordingStateSpy,
                           file: StaticString = #filePath, line: UInt = #line) async -> Int {
        let index = spy.requestCount
        controller.refreshRealtimePreview()
        let arrived = await waitUntil { spy.requestCount > index }
        XCTAssertTrue(arrived, "опрос get_recording_state не дошёл до транспорта", file: file, line: line)
        return index
    }

    /// Отдаёт ответ и ждёт, пока контроллер его обработает (в том числе отбросит): без этого
    /// проверка «ничего не изменилось» прошла бы просто потому, что ответ ещё не дошёл.
    private func deliver(_ controller: HistoryPanelController, _ release: () -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        let handled = controller.dictationRepliesHandled
        release()
        let done = await waitUntil { controller.dictationRepliesHandled > handled }
        XCTAssertTrue(done, "ответ опроса не обработан", file: file, line: line)
    }

    // MARK: - P2-01: порядок ответов

    func test_lateOlderReply_doesNotOverwriteNewer() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let older = await issuePoll(controller, spy)
        let newer = await issuePoll(controller, spy)

        await deliver(controller) { spy.reply(newer, Self.idle) }
        XCTAssertEqual(shell.statusView.status, .ready)
        await deliver(controller) { spy.reply(older, Self.recording(12)) }
        XCTAssertEqual(shell.statusView.status, .ready, "поздний старый ответ не возвращает «Запись»")
        XCTAssertEqual(controller.dictationPhase, .idle)
    }

    func test_lateOlderErrors_doNotCountAsFailures() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let first = await issuePoll(controller, spy)
        let second = await issuePoll(controller, spy)
        let third = await issuePoll(controller, spy)

        await deliver(controller) { spy.reply(third, Self.idle) }
        await deliver(controller) { spy.fail(first) }
        await deliver(controller) { spy.fail(second) }
        XCTAssertEqual(controller.dictationStateFailures, 0, "ошибки старых запросов не считаются")
        XCTAssertEqual(shell.statusView.status, .ready)
    }

    func test_lateOlderSuccess_doesNotResetFailureCounter() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let first = await issuePoll(controller, spy)
        let second = await issuePoll(controller, spy)
        let third = await issuePoll(controller, spy)

        await deliver(controller) { spy.fail(second) }
        XCTAssertEqual(controller.dictationStateFailures, 1)
        await deliver(controller) { spy.reply(first, Self.idle) }
        XCTAssertEqual(controller.dictationStateFailures, 1, "старый успех не обнуляет счётчик")
        await deliver(controller) { spy.fail(third) }
        XCTAssertEqual(controller.dictationStateFailures, 2)
        XCTAssertEqual(shell.statusView.status, Self.offline)
    }

    /// Медленный, но упорядоченный бэкенд: каждый ответ приходит, когда уже выданы более новые
    /// запросы, и всё равно применяется (правило «только последний выданный» заморозило бы статус).
    func test_slowButOrderedReplies_areAllApplied() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let first = await issuePoll(controller, spy)
        let second = await issuePoll(controller, spy)
        let third = await issuePoll(controller, spy)

        await deliver(controller) { spy.reply(first, Self.recording(5)) }
        XCTAssertEqual(shell.statusView.status, Self.recordingStatus(5))
        await deliver(controller) { spy.reply(second, Self.recording(6)) }
        XCTAssertEqual(shell.statusView.status, Self.recordingStatus(6))
        await deliver(controller) { spy.reply(third, Self.idle) }
        XCTAssertEqual(shell.statusView.status, .ready)
    }

    func test_freshness_isStampedWithRequestTime() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        let poll = await issuePoll(controller, spy)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let releasedAt = Date()
        await deliver(controller) { spy.reply(poll, Self.idle) }
        guard let stamp = controller.dictationPhaseUpdatedAt else { return XCTFail("нет отметки свежести") }
        XCTAssertGreaterThanOrEqual(releasedAt.timeIntervalSince(stamp), 0.3,
                                    "свежесть — от времени запроса, а не прихода ответа")
    }

    /// «Нет связи» — наблюдение о транспорте в момент отказа: отметка временем запроса спрятала бы
    /// долгий таймаут за «Проверяю…».
    func test_offline_isStampedWhenFailureObserved() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        let first = await issuePoll(controller, spy)
        let second = await issuePoll(controller, spy)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let releasedAt = Date()
        await deliver(controller) { spy.fail(first) }
        await deliver(controller) { spy.fail(second) }
        guard let stamp = controller.dictationPhaseUpdatedAt else { return XCTFail("нет отметки свежести") }
        XCTAssertGreaterThanOrEqual(stamp, releasedAt)
    }

    // MARK: - P2-02: скрытое окно

    func test_neverShownWindow_previewOff_shellDoesNotPoll() async {
        GlassFocusPreferences.setEnabled(true)
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeController(spy: spy)
        controller.selectPanelTab(.history)
        XCTAssertEqual(controller.window?.isVisible, false, "предусловие: окно не показано")
        controller.refreshRealtimePreview()
        _ = await waitUntil(0.3) { spy.requestCount > 0 }
        XCTAssertEqual(spy.requestCount, 0)
    }

    /// Настоящее AppKit-окно (невидимое владельцу): после `orderOut` опрос ради шапки прекращается.
    func test_orderedOutWindow_stopsShellOnlyPolling() async {
        GlassFocusPreferences.setEnabled(true)
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeController(spy: spy)
        controller.selectPanelTab(.history)
        guard let window = controller.window else { return XCTFail("нет окна") }
        defer { window.orderOut(nil) }
        QuietTestUI.orderOnScreenInvisibly(window)
        XCTAssertTrue(window.isVisible, "предусловие: окно на экране")
        let shown = await issuePoll(controller, spy)
        await deliver(controller) { spy.reply(shown, Self.idle) }

        window.orderOut(nil)
        XCTAssertFalse(window.isVisible)
        controller.refreshRealtimePreview()
        _ = await waitUntil(0.3) { spy.requestCount > 1 }
        XCTAssertEqual(spy.requestCount, 1, "скрытое окно не опрашиваем")
    }

    func test_hiddenWindow_previewOn_pollsAsBefore() async {
        GlassFocusPreferences.setEnabled(true)
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeController(spy: spy, previewEnabled: true)
        controller.panelVisibilityOverride = { false }
        controller.selectPanelTab(.history)
        _ = await issuePoll(controller, spy)
    }

    func test_reopen_pollsImmediately() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        defer { controller.stopPreviewPolling() }
        controller.panelVisibilityOverride = { false }
        let hidden = controller.dictationRequestSequence
        controller.refreshRealtimePreview()
        XCTAssertEqual(controller.dictationRequestSequence, hidden, "предусловие: скрытое окно молчит")

        controller.panelVisibilityOverride = { true }
        controller.startPreviewPolling()  // путь showPanel()
        XCTAssertEqual(controller.dictationRequestSequence, hidden + 1, "опрос сразу, без ожидания тика")
        let arrived = await waitUntil { spy.requestCount >= 1 }
        XCTAssertTrue(arrived)
    }

    // MARK: - P2-03: ответы из прошлого

    func test_replyAfterWindowClose_isIgnored_andNextPollApplies() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let inFlight = await issuePoll(controller, spy)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))

        await deliver(controller) { spy.reply(inFlight, Self.recording(12)) }
        XCTAssertEqual(shell.statusView.status, .unknown)
        XCTAssertNil(controller.dictationPhaseUpdatedAt)
        XCTAssertEqual(controller.dictationPhase, .idle)

        let next = await issuePoll(controller, spy)
        await deliver(controller) { spy.reply(next, Self.idle) }
        XCTAssertEqual(shell.statusView.status, .ready, "новые опросы после отмены применяются")
    }

    func test_windowClose_dropsCachedFreshStatus() {
        let spy = GatedRecordingStateSpy()
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        controller.applyDictationPhase(.idle)
        XCTAssertEqual(shell.statusView.status, .ready)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        XCTAssertEqual(shell.statusView.status, .unknown)
    }

    func test_replyFromBeforeKeyOffOn_isIgnored() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let inFlight = await issuePoll(controller, spy)
        GlassFocusPreferences.setEnabled(false)
        controller.applyPanelShellMode()
        GlassFocusPreferences.setEnabled(true)
        controller.applyPanelShellMode()

        await deliver(controller) { spy.reply(inFlight, Self.recording(12)) }
        XCTAssertEqual(shell.statusView.status, .unknown)
        XCTAssertNil(controller.dictationPhaseUpdatedAt)
    }

    func test_replyFromBeforeReopen_isIgnored() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        defer { controller.stopPreviewPolling() }
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        let inFlight = await issuePoll(controller, spy)
        controller.startPreviewPolling()  // повторный showPanel() после скрытия
        let reissued = await waitUntil { spy.requestCount > inFlight + 1 }
        XCTAssertTrue(reissued)

        await deliver(controller) { spy.reply(inFlight, Self.recording(12)) }
        XCTAssertEqual(shell.statusView.status, .unknown)
    }

    /// Esc прячет окно через `orderOut` без `windowWillClose`; монитор клавиш требует key-окна,
    /// поэтому проверяем тело ветки по исходнику.
    func test_escape_invalidatesInFlightPolls() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent/HistoryPanelController+KeyboardShortcuts.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let escape = try XCTUnwrap(source.range(of: "if event.keyCode == Keycode.escape.rawValue {"))
        let rest = source[escape.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "\n            }"))
        let body = String(rest[..<end.lowerBound])
        XCTAssertTrue(body.contains("self.invalidateDictationStateRequests()"))
    }

    // MARK: - P2-04: ответ без is_recording

    func test_successWithoutBooleanIsRecording_isMissingAnswer() async {
        for malformed in ["{}", #"{"is_recording":0}"#, #"{"is_recording":"false"}"#] {
            let spy = GatedRecordingStateSpy()
            defer { spy.drain() }
            let controller = makeVisibleGlassController(spy: spy)
            guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }

            let first = await issuePoll(controller, spy)
            await deliver(controller) { spy.reply(first, malformed) }
            XCTAssertEqual(shell.statusView.status, .unknown, "\(malformed): не «Готов»")
            XCTAssertEqual(controller.dictationStateFailures, 1, malformed)

            let second = await issuePoll(controller, spy)
            await deliver(controller) { spy.reply(second, malformed) }
            XCTAssertEqual(shell.statusView.status, Self.offline, malformed)
            XCTAssertEqual(controller.dictationStateFailures, 2, malformed)
        }
    }

    func test_malformedReply_doesNotTurnRecordingIntoReady() async {
        let spy = GatedRecordingStateSpy()
        defer { spy.drain() }
        let controller = makeVisibleGlassController(spy: spy)
        let first = await issuePoll(controller, spy)
        await deliver(controller) { spy.reply(first, Self.recording(8)) }
        let second = await issuePoll(controller, spy)
        await deliver(controller) { spy.reply(second, "{}") }
        XCTAssertEqual(controller.dictationPhase, .recording(durationSec: 8))
    }

    // MARK: - P3: справка по клавишам

    func test_helpText_doesNotAdvertiseSidebarShortcutWithGlassShell() {
        XCTAssertTrue(HistoryPanelController.keyboardShortcutsHelpText().contains("Ctrl+⌘S"))
        let glass = HistoryPanelController.keyboardShortcutsHelpText(glassFocusShellInstalled: true)
        XCTAssertFalse(glass.contains("⌘S"))
        XCTAssertTrue(glass.contains("⌘/"), "остальные клавиши на месте")
    }
}

/// Подставной транспорт: каждый `get_recording_state` ждёт, пока тест не ответит ему или не
/// провалит его, — в любом порядке. Прочие методы сразу получают пустой успешный ответ.
private final class GatedRecordingStateSpy: IPCSocketProviding, @unchecked Sendable {
    private struct Pending {
        let request: Data
        let continuation: CheckedContinuation<Data, Error>
    }

    private let lock = NSLock()
    private var pending: [Pending?] = []

    /// Сколько `get_recording_state` дошло до транспорта.
    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return pending.count
    }

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let firstLine = Data(payload.prefix(while: { $0 != UInt8(ascii: "\n") }))
        let method = ((try? JSONSerialization.jsonObject(with: firstLine)) as? [String: Any])?["method"] as? String
        guard method == "get_recording_state" else { return Self.frame(payload, result: "{}") }
        return try await withCheckedThrowingContinuation { continuation in
            hold(Pending(request: payload, continuation: continuation))
        }
    }

    func reply(_ index: Int, _ result: String) {
        guard let item = take(index) else { return }
        item.continuation.resume(returning: Self.frame(item.request, result: result))
    }

    func fail(_ index: Int) {
        take(index)?.continuation.resume(throwing: IPCError.invalidResponse)
    }

    /// Проваливает всё, что осталось без ответа, чтобы продолжения не утекали.
    func drain() {
        for index in 0..<requestCount { fail(index) }
    }

    /// Замок только в синхронных методах: в async-контексте NSLock.lock() недоступен (Swift 6).
    private func hold(_ item: Pending) {
        lock.lock(); defer { lock.unlock() }
        pending.append(item)
    }

    private func take(_ index: Int) -> Pending? {
        lock.lock(); defer { lock.unlock() }
        guard pending.indices.contains(index) else { return nil }
        let item = pending[index]
        pending[index] = nil
        return item
    }

    private static func frame(_ request: Data, result: String) -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(
            request: Array(request), into: #"{"ok":true,"result":\#(result)}"#)
        return Data((response + "\n").utf8)
    }
}
