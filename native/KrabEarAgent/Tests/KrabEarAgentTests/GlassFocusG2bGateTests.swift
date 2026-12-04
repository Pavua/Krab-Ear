/*
 GlassFocusG2bGateTests — замечания гейта G2b на `29f03106` (карточка
 `docs/superpowers/plans/2026-12-03-glass-focus-g2b-wiring.md`, раздел «Гейт G2b»).

   - P2-1: статус в шапке нового каркаса не врёт о записи. Опрос `get_recording_state` идёт и
     при выключенном превью на другом разделе, пока новый каркас в окне; без свежего ответа —
     нейтральный статус, а не «Готов» и не «Запись · …»; «Готов» не показывается до первого ответа;
   - P3: выключение ключа возвращает `mainTabView.nextKeyView` как было;
   - P3: циклы вкл/выкл не копят ограничение ширины 320 у `GlobalStatusBar`;
   - P3: ⌃⌘S при новом каркасе не переключает отсоединённую боковую панель прежнего вида.

 IPC — подставной провайдер (без сокета и бэкенда), UserDefaults восстанавливаются в tearDown.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

@MainActor
final class GlassFocusG2bGateTests: XCTestCase {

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

    private func makeController(spy: RecordingStateSpy = RecordingStateSpy(),
                                previewEnabled: Bool = false) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-g2b-gate.sock", socketProvider: spy)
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

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - P2-1: статус не врёт о записи

    func test_statusProjection_staleOrMissingPhase_isNeutral() {
        let now = Date()
        let stale = now.addingTimeInterval(-(GlassFocusStatus.phaseFreshness + 0.1))
        XCTAssertEqual(GlassFocusStatus.projection(phase: .idle, updatedAt: nil, now: now),
                       .unknown, "до первого ответа")
        XCTAssertEqual(GlassFocusStatus.projection(phase: .recording(durationSec: 12), updatedAt: stale, now: now),
                       .unknown, "устаревшая запись")
        XCTAssertEqual(GlassFocusStatus.projection(phase: .idle, updatedAt: stale, now: now),
                       .unknown, "устаревший покой")
        XCTAssertEqual(GlassFocusStatus.projection(phase: .idle, updatedAt: now.addingTimeInterval(-1), now: now),
                       .ready, "свежий покой — «Готов»")
        XCTAssertEqual(GlassFocusStatus.projection(phase: .recording(durationSec: 12),
                                                   updatedAt: now.addingTimeInterval(-1), now: now),
                       GlassFocusStatus(.recording, "Запись · 00:12"), "свежая запись")
    }

    func test_keyOn_beforeFirstReply_statusIsNotReady() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        XCTAssertEqual(shell.statusView.status, .unknown, "сразу после сборки")
    }

    /// Ключ включён, превью выключено, открыта «История»: ход таймера без ответа не оставляет
    /// в шапке ни прошлую «Запись · 00:12», ни прошлое «Готов».
    func test_previewOff_historyTab_tickWithoutReply_dropsStalePhase() {
        GlassFocusPreferences.setEnabled(true)
        let spy = RecordingStateSpy()
        spy.setReply(nil)
        let controller = makeController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        controller.selectPanelTab(.history)

        let cases: [(DictationPhase, GlassFocusStatus)] = [
            (.recording(durationSec: 12), GlassFocusStatus(.recording, "Запись · 00:12")),
            (.idle, .ready),
        ]
        for (phase, fresh) in cases {
            controller.applyDictationPhase(phase)
            XCTAssertEqual(shell.statusView.status, fresh, "предусловие: свежая фаза в шапке")
            // Состариваем без перерисовки: сменить статус может только ход таймера.
            controller.dictationPhaseUpdatedAt = Date().addingTimeInterval(-10)
            XCTAssertEqual(shell.statusView.status, fresh, "предусловие: до хода таймера шапка прежняя")
            controller.refreshRealtimePreview()
            XCTAssertEqual(shell.statusView.status, .unknown, "после хода таймера")
        }
    }

    /// Пока новый каркас в окне, опрос идёт и при выключенном превью на другом разделе:
    /// запись, начатая хоткеем, видна в шапке.
    func test_previewOff_historyTab_pollsWhileGlassShellInstalled() async {
        GlassFocusPreferences.setEnabled(true)
        let spy = RecordingStateSpy()
        spy.setReply(#"{"is_recording":true,"duration_sec":5}"#)
        let controller = makeController(spy: spy)
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        // Тест окно не показывает: опрос ради шапки требует видимого окна.
        controller.panelVisibilityOverride = { true }
        controller.selectPanelTab(.history)

        controller.refreshRealtimePreview()
        let polled = await waitUntil { spy.recordingStateCalls >= 1 }
        XCTAssertTrue(polled, "опрос get_recording_state при новом каркасе")
        let shown = await waitUntil { shell.statusView.status == GlassFocusStatus(.recording, "Запись · 00:05") }
        XCTAssertTrue(shown, "запись из ответа видна в шапке, сейчас: \(shell.statusView.status)")
    }

    /// Прежний вид: без превью и без «Диктовки» опроса нет, как раньше (без новой нагрузки).
    func test_keyOff_previewOff_historyTab_noPoll() async {
        let spy = RecordingStateSpy()
        let controller = makeController(spy: spy)
        // Видимое окно: отсутствие опроса объясняется выключенным ключом, а не скрытым окном.
        controller.panelVisibilityOverride = { true }
        controller.selectPanelTab(.history)
        controller.refreshRealtimePreview()
        _ = await waitUntil(0.3) { spy.recordingStateCalls >= 1 }
        XCTAssertEqual(spy.recordingStateCalls, 0)
    }

    // MARK: - P3: выключение возвращает прежнее

    func test_keyOnThenOff_restoresMainTabViewNextKeyView() {
        let controller = makeController()
        let before = controller.mainTabView.nextKeyView
        GlassFocusPreferences.setEnabled(true)
        controller.applyPanelShellMode()
        GlassFocusPreferences.setEnabled(false)
        controller.applyPanelShellMode()
        XCTAssertTrue(controller.mainTabView.nextKeyView === before,
                      "nextKeyView раздела не ведёт в отсоединённый каркас: \(String(describing: controller.mainTabView.nextKeyView))")
    }

    /// Механизм на уровне каркаса: снятие сцены возвращает её последнему виду прежний nextKeyView.
    /// (Тест окна выше прошёл и до исправления — NSTabView, видимо, сам ведёт свой nextKeyView;
    /// этот тест проверяет возврат напрямую.)
    func test_stageKeyViewsCleared_restoresOriginalNextKeyView() {
        let shell = GlassFocusShellView(tab: .history)
        let stage = NSButton(title: "сцена", target: nil, action: nil)
        let outside = NSButton(title: "снаружи", target: nil, action: nil)
        stage.nextKeyView = outside
        shell.stageKeyViews = (first: stage, last: stage)
        XCTAssertFalse(stage.nextKeyView === outside, "каркас встроил сцену в свою цепочку")
        shell.stageKeyViews = nil
        XCTAssertTrue(stage.nextKeyView === outside, "снятие сцены вернуло прежний nextKeyView")
        // Повторное встраивание и снятие — тот же результат.
        shell.stageKeyViews = (first: stage, last: stage)
        shell.stageKeyViews = nil
        XCTAssertTrue(stage.nextKeyView === outside)
    }

    func test_onOffCycles_doNotAccumulateStatusBarWidthConstraint() {
        let controller = makeController()
        func preferredWidthCount() -> Int {
            controller.globalStatusBar.constraints.filter {
                $0.firstAttribute == .width && $0.secondItem == nil && $0.constant == 320
            }.count
        }
        let initial = preferredWidthCount()
        XCTAssertEqual(initial, 1, "полоса статуса в шапке прежнего вида")
        for _ in 0..<3 {
            GlassFocusPreferences.setEnabled(true)
            controller.applyPanelShellMode()
            GlassFocusPreferences.setEnabled(false)
            controller.applyPanelShellMode()
        }
        XCTAssertEqual(preferredWidthCount(), initial, "циклы вкл/выкл не копят 320@750")
        XCTAssertTrue(controller.globalStatusBar.superview === controller.panelShell.header)
    }

    // MARK: - P3: ⌃⌘S

    func test_sidebarShortcut_noOpWhileGlassShellInstalled() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        let mode = controller.panelShell.sidebar.mode
        XCTAssertFalse(controller.handleSidebarShortcut(), "при новом каркасе ⌃⌘S не перехватывается")
        XCTAssertEqual(controller.panelShell.sidebar.mode, mode, "отсоединённая боковая панель не меняется")
    }

    func test_sidebarShortcut_keyOff_togglesAsBefore() {
        let controller = makeController()
        let mode = controller.panelShell.sidebar.mode
        XCTAssertTrue(controller.handleSidebarShortcut())
        XCTAssertNotEqual(controller.panelShell.sidebar.mode, mode)
    }
}

/// Подставной транспорт: считает `get_recording_state` и отвечает заданным результатом
/// (`nil` — ошибка транспорта). Прочие методы получают пустой успешный ответ.
private final class RecordingStateSpy: IPCSocketProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var reply: String?

    var recordingStateCalls: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    func setReply(_ json: String?) {
        lock.lock(); defer { lock.unlock() }
        reply = json
    }

    /// Синхронно под замком: в async-контексте NSLock.lock() недоступен (Swift 6).
    private func record(_ method: String?) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard method == "get_recording_state" else { return "{}" }
        calls += 1
        return reply
    }

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let firstLine = Data(payload.prefix(while: { $0 != UInt8(ascii: "\n") }))
        let method = ((try? JSONSerialization.jsonObject(with: firstLine)) as? [String: Any])?["method"] as? String
        guard let result = record(method) else { throw IPCError.invalidResponse }
        let response = IPCFakeServerSupport.echoingRequestID(
            request: Array(payload), into: #"{"ok":true,"result":\#(result)}"#)
        return Data((response + "\n").utf8)
    }
}
