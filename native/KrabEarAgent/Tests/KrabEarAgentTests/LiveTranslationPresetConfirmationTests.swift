import AppKit
import XCTest
@testable import KrabEarAgent

/// «Ложный успех» пресета Live Translation: сообщение «Включен пресет» шло сразу
/// после записи «выстрелил и забыл», даже когда бэкенд её не подтвердил.
/// Итог теперь показывается только по подтверждённой записи. Окон нет —
/// алерты уходят в тихий показчик.
@MainActor
final class LiveTranslationPresetConfirmationTests: XCTestCase {

    private var quiet: QuietAlertSheetPresenter!
    private let savedTitle = "Live Translation"
    private let failedTitle = "Пресет Live Translation не сохранён"

    override func setUp() {
        super.setUp()
        quiet = QuietTestUI.install(in: self)
    }

    private func makePanel(
        committer: (([String: Any]) -> Task<Bool, Never>)? = nil
    ) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            settingsCommitter: committer,
            onToggleRecording: {},
            onRestartAgent: {},
            onStopAgent: {},
            onPasteHistoryItem: { _ in },
            onSwapRuEsDirection: {}
        )
    }

    /// Алерты этого теста (поздние алерты словаря от панели на мёртвом сокете отсеиваем).
    private var presetAlerts: [String] {
        quiet.alertTitles.filter { $0 == savedTitle || $0 == failedTitle }
    }

    private func waitForPresetAlert(timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, presetAlerts.isEmpty {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// RED на старом коде: успех показывался без всякого подтверждения.
    /// Без committer подтверждать нечем — успеха быть не должно.
    func test_noCommitter_neverClaimsSuccess() {
        let panel = makePanel()
        panel.onEnableLiveTranslationPreset()
        waitForPresetAlert()
        XCTAssertEqual(presetAlerts, [failedTitle], "успех без подтверждённой записи")
    }

    func test_writeFailure_showsFailure_notSuccess() {
        var committed: [String: Any]?
        let panel = makePanel(committer: { patch in
            committed = patch
            return Task { false }
        })
        panel.onEnableLiveTranslationPreset()
        XCTAssertEqual(presetAlerts, [], "итог показан до ответа бэкенда")
        waitForPresetAlert()
        XCTAssertEqual(committed?["translation_mode"] as? String, "auto")
        XCTAssertEqual(committed?["realtime_preview_enabled"] as? Bool, true)
        XCTAssertEqual(presetAlerts, [failedTitle])
    }

    func test_confirmedWrite_showsSuccessOnce() {
        let panel = makePanel(committer: { _ in Task { true } })
        panel.onEnableLiveTranslationPreset()
        XCTAssertEqual(presetAlerts, [], "итог показан до ответа бэкенда")
        waitForPresetAlert()
        XCTAssertEqual(presetAlerts, [savedTitle])
    }
}
