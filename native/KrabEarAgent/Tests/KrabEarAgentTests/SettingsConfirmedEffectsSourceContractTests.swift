import AppKit
import XCTest
@testable import KrabEarAgent

/// KC-S04: локальные эффекты настроек (флаги сервисов, перезагрузка истории, конфиг Gateway) — только после
/// подтверждённой записи; при отказе контрол возвращается к значению, которое знает бэкенд.
/// KC-S05/S06: каталог моделей LM Studio — один запрос в полёте, кэш с TTL, актуальный выбор при ответе.
/// Без окон; запись подменена committer'ом, загрузка каталога — `llmCatalogLoader`.
/// Имя класса содержит SourceContract: ручной фильтр PR-CI подбирает такие классы (см. QuickCaptureSettingsSync...Tests).
@MainActor
final class SettingsConfirmedEffectsSourceContractTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
    }

    private func makePanel(committer: (([String: Any]) -> Task<Bool, Never>)? = nil) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            settingsCommitter: committer,
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func drain(_ seconds: TimeInterval = 0.25) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - KC-S04: откат контролов при отказе записи

    func test_rejectedWrite_revertsToggles_toConfirmedValue() {
        let panel = makePanel(committer: { _ in Task { false } })
        let defaults = AgentSettings.default
        panel.pasteUndoButton.state = defaults.pasteUndoEnabled ? .off : .on
        panel.onPasteUndoChanged()
        panel.smartFieldFormatButton.state = defaults.smartFieldFormatEnabled ? .off : .on
        panel.onSmartFieldFormatChanged()
        panel.streamingPasteButton.state = defaults.streamingPasteEnabled ? .off : .on
        panel.onStreamingPasteChanged()
        panel.quickEditButton.state = defaults.quickEditEnabled ? .off : .on
        panel.onQuickEditChanged()
        waitUntil { panel.quickEditButton.state == (defaults.quickEditEnabled ? .on : .off) }
        drain()
        XCTAssertEqual(panel.pasteUndoButton.state, defaults.pasteUndoEnabled ? .on : .off)
        XCTAssertEqual(panel.smartFieldFormatButton.state, defaults.smartFieldFormatEnabled ? .on : .off)
        XCTAssertEqual(panel.streamingPasteButton.state, defaults.streamingPasteEnabled ? .on : .off)
        XCTAssertEqual(panel.quickEditButton.state, defaults.quickEditEnabled ? .on : .off)
        XCTAssertEqual(panel.quickEditTimeoutStepper.isEnabled, defaults.quickEditEnabled,
                       "строка таймаута следует подтверждённому значению, а не неподтверждённому клику")
    }

    func test_noCommitter_neverKeepsUnconfirmedToggle() {
        let panel = makePanel(committer: nil)
        let defaults = AgentSettings.default
        panel.pasteUndoButton.state = defaults.pasteUndoEnabled ? .off : .on
        panel.onPasteUndoChanged()
        waitUntil { panel.pasteUndoButton.state == (defaults.pasteUndoEnabled ? .on : .off) }
        XCTAssertEqual(panel.pasteUndoButton.state, defaults.pasteUndoEnabled ? .on : .off)
    }

    func test_pageSize_reloadsHistoryOnlyAfterConfirmedWrite() {
        var release: CheckedContinuation<Bool, Never>?
        let panel = makePanel(committer: { _ in Task { await withCheckedContinuation { release = $0 } } })
        if panel.historyPageSizeSelector.numberOfItems == 0 {
            panel.historyPageSizeSelector.addItems(withTitles: ["25", "50", "100", "200"])
        }
        panel.historyPageSizeSelector.selectItem(withTitle: "100")
        let before = panel.historyLoadGeneration
        panel.onHistoryPageSizeChanged()
        waitUntil { release != nil }
        drain()
        XCTAssertEqual(panel.historyLoadGeneration, before,
                       "loadInitial читает прежний размер страницы: до подтверждения историю не перезагружаем")
        release?.resume(returning: true)
        waitUntil { panel.historyLoadGeneration == before + 1 }
        XCTAssertEqual(panel.historyLoadGeneration, before + 1)
    }

    func test_pageSize_rejectedWrite_doesNotReloadHistory_andRevertsSelector() {
        let panel = makePanel(committer: { _ in Task { false } })
        if panel.historyPageSizeSelector.numberOfItems == 0 {
            panel.historyPageSizeSelector.addItems(withTitles: ["25", "50", "100", "200"])
        }
        panel.historyPageSizeSelector.selectItem(withTitle: "100")
        let before = panel.historyLoadGeneration
        panel.onHistoryPageSizeChanged()
        waitUntil { panel.historyPageSizeSelector.titleOfSelectedItem == "\(AgentSettings.default.historyPageSize)" }
        drain()
        XCTAssertEqual(panel.historyLoadGeneration, before)
        XCTAssertEqual(panel.historyPageSizeSelector.titleOfSelectedItem, "\(AgentSettings.default.historyPageSize)")
    }

    func test_gatewayURL_rejectedWrite_revertsField() {
        let panel = makePanel(committer: { _ in Task { false } })
        panel.voiceGatewayURLField.stringValue = "http://unsaved.example:9"
        panel.onVoiceGatewayURLChanged()
        waitUntil { panel.voiceGatewayURLField.stringValue == AgentSettings.default.voiceGatewayURL }
        XCTAssertEqual(panel.voiceGatewayURLField.stringValue, AgentSettings.default.voiceGatewayURL)
    }

    func test_staleRejection_doesNotRevertToggleOwnerSwitchedAgain() {
        // ABA для общего пути: ON(A), OFF(B), ON(C); отказ A не должен гасить выбор C.
        var releases: [CheckedContinuation<Bool, Never>] = []
        let panel = makePanel(committer: { _ in Task { await withCheckedContinuation { releases.append($0) } } })
        for state in [NSControl.StateValue.on, .off, .on] {
            panel.pasteUndoButton.state = state
            panel.onPasteUndoChanged()
        }
        waitUntil { releases.count == 3 }
        releases[0].resume(returning: false)
        drain()
        XCTAssertEqual(panel.pasteUndoButton.state, .on, "отказ устаревшей записи не откатывает более новый выбор")
        releases[1].resume(returning: true)
        releases[2].resume(returning: true)
        drain()
    }

    // MARK: - KC-S05/S06: каталог моделей

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    func test_lateCatalogResponse_usesLatestWantedModel_notTheCapturedOne() {
        let gate = DispatchSemaphore(value: 0)
        let counter = Counter()
        let panel = makePanel()
        panel.llmCatalogLoader = { counter.increment(); gate.wait(); return ["model-a", "model-b"] }
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        panel.fetchAndPopulateLLMModels(currentModel: "model-b")  // выбор сменился, пока каталог грузится
        gate.signal()
        waitUntil { !panel.llmCatalogFetchInFlight }
        drain(0.1)
        XCTAssertEqual(panel.llmModelSelector.titleOfSelectedItem, "model-b",
                       "запоздалый ответ не возвращает ранее захваченную модель")
        XCTAssertEqual(counter.value, 1, "второй вызов при запросе в полёте не порождает второй IPC")
    }

    func test_freshCatalog_isReusedWithoutSecondRequest_andForceRefreshBypassesIt() {
        let counter = Counter()
        let panel = makePanel()
        panel.llmCatalogLoader = { counter.increment(); return ["model-a", "model-b"] }
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        waitUntil { !panel.llmCatalogFetchInFlight && panel.llmCatalogModels != nil }
        drain(0.1)
        panel.fetchAndPopulateLLMModels(currentModel: "model-b")  // несвязанная синхронизация
        XCTAssertEqual(counter.value, 1, "свежий каталог не запрашивается повторно")
        XCTAssertEqual(panel.llmModelSelector.titleOfSelectedItem, "model-b", "список строится сразу из кэша")
        panel.fetchAndPopulateLLMModels(currentModel: "model-b", forceRefresh: true)
        waitUntil { counter.value == 2 }
        XCTAssertEqual(counter.value, 2)
        waitUntil { !panel.llmCatalogFetchInFlight }
    }

    func test_expiredCatalog_isRefetched() {
        let counter = Counter()
        let panel = makePanel()
        panel.llmCatalogLoader = { counter.increment(); return ["model-a"] }
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        waitUntil { !panel.llmCatalogFetchInFlight && panel.llmCatalogModels != nil }
        drain(0.1)
        panel.llmCatalogFetchedAt = Date().addingTimeInterval(-(HistoryPanelController.llmCatalogTTL + 1))
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        waitUntil { counter.value == 2 }
        XCTAssertEqual(counter.value, 2)
        waitUntil { !panel.llmCatalogFetchInFlight }
    }

    func test_failedCatalog_isCachedBrieflyOnly() {
        let counter = Counter()
        let panel = makePanel()
        panel.llmCatalogLoader = { counter.increment(); return nil }  // LM Studio недоступен
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        waitUntil { !panel.llmCatalogFetchInFlight && panel.llmCatalogModels != nil }
        drain(0.1)
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        XCTAssertEqual(counter.value, 1, "недоступный сервис не долбим на каждую смену настройки")
        XCTAssertFalse(panel.llmModelSelector.itemTitles.isEmpty, "рекомендованные остаются: каталог пуст = fail-open")
        panel.llmCatalogFetchedAt = Date().addingTimeInterval(-(HistoryPanelController.llmCatalogFailureTTL + 1))
        panel.fetchAndPopulateLLMModels(currentModel: "model-a")
        waitUntil { counter.value == 2 }
        XCTAssertEqual(counter.value, 2)
        waitUntil { !panel.llmCatalogFetchInFlight }
    }

    func test_populate_restoresSyncingFlag_ofCaller() {
        let panel = makePanel()
        panel.isSyncingSettings = true
        panel.populateLLMModelDropdown(currentModel: "model-a", lmStudioModels: ["model-a"])
        XCTAssertTrue(panel.isSyncingSettings, "вызов из середины syncSettingsControls не снимает защиту раньше времени")
        panel.isSyncingSettings = false
        panel.populateLLMModelDropdown(currentModel: "model-a", lmStudioModels: ["model-a"])
        XCTAssertFalse(panel.isSyncingSettings)
    }
}
