import AppKit
import XCTest
@testable import KrabEarAgent

/// «Ключ сохранён (скрыт)» обещалось сразу после записи «выстрелил и забыл». Теперь до ответа бэкенда
/// карточка в состоянии «проверяю», итог — только по подтверждённой записи, при отказе — прежний статус
/// и слова об отказе. Без окон: контролы не встраиваются, IPC — мёртвый сокет.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class VoiceGatewayKeyConfirmedSourceContractTests: XCTestCase {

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

    func test_pendingWrite_cardIsChecking_notSaved() {
        var release: CheckedContinuation<Bool, Never>?
        let panel = makePanel(committer: { _ in Task { await withCheckedContinuation { release = $0 } } })
        panel.voiceGatewayConnectionView.apply(keyStatus: .missing)
        panel.commitVoiceGatewayKey("test-key")
        XCTAssertEqual(panel.voiceGatewayConnectionView.keyStatus, .unknown,
                       "до ответа бэкенда нельзя сказать «ключ сохранён»")
        waitUntil { release != nil }
        release?.resume(returning: true)
        waitUntil { panel.voiceGatewayConnectionView.keyStatus == .saved }
        XCTAssertEqual(panel.voiceGatewayConnectionView.keyStatus, .saved)
    }

    func test_rejectedWrite_restoresPreviousStatus_andSaysNotSaved() {
        let panel = makePanel(committer: { _ in Task { false } })
        panel.voiceGatewayConnectionView.apply(keyStatus: .missing)
        panel.commitVoiceGatewayKey("test-key")
        waitUntil { panel.voiceGatewayConnectionView.keyStatusText.hasPrefix("Ключ не сохранён") }
        XCTAssertEqual(panel.voiceGatewayConnectionView.keyStatus, .missing)
        XCTAssertTrue(panel.voiceGatewayConnectionView.keyStatusText.hasPrefix("Ключ не сохранён"))
    }

    func test_rejectedDelete_keepsSavedStatus() {
        let panel = makePanel(committer: { _ in Task { false } })
        panel.voiceGatewayConnectionView.apply(keyStatus: .saved)
        panel.commitVoiceGatewayKey("")
        waitUntil { panel.voiceGatewayConnectionView.keyStatusText.hasPrefix("Ключ не сохранён") }
        XCTAssertEqual(panel.voiceGatewayConnectionView.keyStatus, .saved,
                       "удаление не подтверждено — ключ по-прежнему сохранён")
    }

    func test_noCommitter_neverClaimsSaved() {
        let panel = makePanel(committer: nil)
        panel.voiceGatewayConnectionView.apply(keyStatus: .missing)
        panel.commitVoiceGatewayKey("test-key")
        waitUntil { panel.voiceGatewayConnectionView.keyStatusText.hasPrefix("Ключ не сохранён") }
        XCTAssertNotEqual(panel.voiceGatewayConnectionView.keyStatus, .saved)
    }

    func test_legacyEnterPath_usesConfirmedCommit() {
        let panel = makePanel(committer: { _ in Task { false } })
        panel.voiceGatewayConnectionView.apply(keyStatus: .missing)
        panel.voiceGatewayAPIKeyField.stringValue = "test-key"
        panel.onVoiceGatewayAPIKeyChanged()
        waitUntil { panel.voiceGatewayConnectionView.keyStatusText.hasPrefix("Ключ не сохранён") }
        XCTAssertNotEqual(panel.voiceGatewayConnectionView.keyStatus, .saved)
    }
}
