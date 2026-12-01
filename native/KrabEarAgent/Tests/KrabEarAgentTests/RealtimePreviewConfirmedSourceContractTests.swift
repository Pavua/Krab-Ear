import AppKit
import XCTest
@testable import KrabEarAgent

/// Переключатель «Realtime превью»: метка «выключен» шла сразу после записи «выстрелил и забыл».
/// Теперь до ответа — «сохраняю…», итог по подтверждённой записи; при отказе контрол возвращается.
/// Без окон: контролы не встраиваются, IPC — мёртвый сокет.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class RealtimePreviewConfirmedSourceContractTests: XCTestCase {

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
    }

    private func makePanel(committer: (([String: Any]) -> Task<Bool, Never>)?) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            settingsCommitter: committer,
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func test_pending_saysSaving_notOff() {
        var release: CheckedContinuation<Bool, Never>?
        let panel = makePanel(committer: { _ in Task { await withCheckedContinuation { release = $0 } } })
        panel.realtimePreviewButton.state = .off
        panel.onRealtimePreviewChanged()
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewSavingStatus,
                       "до ответа бэкенда нельзя говорить «выключен»")
        waitUntil { release != nil }
        release?.resume(returning: true)
        waitUntil { panel.realtimeStatusLabel.stringValue == "Realtime: выключен" }
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, "Realtime: выключен")
    }

    func test_rejectedDisable_revertsCheckbox_andSaysNotSaved() {
        let panel = makePanel(committer: { _ in Task { false } })
        panel.realtimePreviewButton.state = .off  // владелец снял галочку
        panel.onRealtimePreviewChanged()
        waitUntil { panel.realtimeStatusLabel.stringValue == HistoryPanelController.realtimePreviewNotSavedStatus }
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewNotSavedStatus)
        XCTAssertEqual(panel.realtimePreviewButton.state, .on, "превью в бэкенде осталось включённым")
        XCTAssertNotEqual(panel.realtimeTextView.string, "Realtime preview отключен в настройках.")
    }

    func test_noCommitter_neverClaimsOff() {
        let panel = makePanel(committer: nil)
        panel.realtimePreviewButton.state = .off
        panel.onRealtimePreviewChanged()
        waitUntil { panel.realtimeStatusLabel.stringValue == HistoryPanelController.realtimePreviewNotSavedStatus }
        XCTAssertNotEqual(panel.realtimeStatusLabel.stringValue, "Realtime: выключен")
    }

    // MARK: - Опрос превью не затирает сообщение о сохранении/отказе

    func test_pollingTick_doesNotOverwriteSavingStatus() {
        var release: CheckedContinuation<Bool, Never>?
        let panel = makePanel(committer: { _ in Task { await withCheckedContinuation { release = $0 } } })
        panel.realtimePreviewButton.state = .off
        panel.onRealtimePreviewChanged()
        panel.setRealtimeStatusUnlessHeld("Realtime: idle")  // тик опроса
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewSavingStatus)
        waitUntil { release != nil }
        release?.resume(returning: true)
    }

    func test_pollingTick_doesNotOverwriteFailureWithinHold_butDoesAfter() {
        let panel = makePanel(committer: { _ in Task { false } })
        panel.realtimePreviewButton.state = .off
        panel.onRealtimePreviewChanged()
        waitUntil { panel.realtimeStatusLabel.stringValue == HistoryPanelController.realtimePreviewNotSavedStatus }
        panel.setRealtimeStatusUnlessHeld("Realtime: idle")
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewNotSavedStatus,
                       "отказ должен прожить дольше одного тика опроса")
        panel.realtimeStatusHoldUntil = Date().addingTimeInterval(-1)  // срок удержания истёк
        panel.setRealtimeStatusUnlessHeld("Realtime: idle")
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, "Realtime: idle")
    }

    // MARK: - ABA: запоздалый итог первой записи не владеет состоянием более нового выбора (KC-S03)

    private func drain(_ seconds: TimeInterval = 0.25) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// ON(A), OFF(B), ON(C): три записи в полёте, итоги управляются тестом.
    private func startABA() -> (HistoryPanelController, () -> [CheckedContinuation<Bool, Never>]) {
        var releases: [CheckedContinuation<Bool, Never>] = []
        let panel = makePanel(committer: { _ in Task { await withCheckedContinuation { releases.append($0) } } })
        for state in [NSControl.StateValue.on, .off, .on] {
            panel.realtimePreviewButton.state = state
            panel.onRealtimePreviewChanged()
        }
        waitUntil { releases.count == 3 }
        return (panel, { releases })
    }

    func test_ABA_staleFailureOfFirstWrite_doesNotRollBackNewerChoiceOrDropHold() {
        let (panel, releases) = startABA()
        XCTAssertEqual(releases().count, 3)
        releases()[0].resume(returning: false)  // отказ A приходит, пока C в полёте
        drain()
        XCTAssertEqual(panel.realtimePreviewButton.state, .on, "выбор C не откатывается итогом A")
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewSavingStatus)
        XCTAssertEqual(panel.realtimeStatusHoldUntil, .distantFuture, "hold C не заменяется 5-секундным hold отказа A")
        releases()[1].resume(returning: true)
        releases()[2].resume(returning: false)
        drain()
    }

    func test_ABA_staleSuccessOfEarlierWrites_doesNotClearHoldOrClaimOff() {
        let (panel, releases) = startABA()
        releases()[0].resume(returning: true)
        releases()[1].resume(returning: true)  // «выключено» от B, пока выбран ON
        drain()
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewSavingStatus)
        XCTAssertNotEqual(panel.realtimeTextView.string, "Realtime preview отключен в настройках.")
        XCTAssertEqual(panel.realtimeStatusHoldUntil, .distantFuture)
        releases()[2].resume(returning: false)
        drain()
    }

    func test_ABA_latestFailure_reportsNotSaved_andRevertsToConfirmedValue() {
        let (panel, releases) = startABA()
        releases()[0].resume(returning: true)
        releases()[1].resume(returning: true)
        releases()[2].resume(returning: false)  // C (ON) не прошла: итог последней записи владеет контролом
        waitUntil { panel.realtimeStatusLabel.stringValue == HistoryPanelController.realtimePreviewNotSavedStatus }
        XCTAssertEqual(panel.realtimeStatusLabel.stringValue, HistoryPanelController.realtimePreviewNotSavedStatus)
        XCTAssertEqual(panel.realtimePreviewButton.state, AgentSettings.default.realtimePreviewEnabled ? .on : .off)
        XCTAssertNotEqual(panel.realtimeStatusHoldUntil, .distantFuture, "после отказа последней записи hold ограничен")
    }
}
