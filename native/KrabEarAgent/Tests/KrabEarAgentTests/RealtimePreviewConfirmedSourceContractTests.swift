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
}
