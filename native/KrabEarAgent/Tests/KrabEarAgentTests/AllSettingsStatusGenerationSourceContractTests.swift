import AppKit
import XCTest
@testable import KrabEarAgent

/// Строка статуса «Все настройки» одна на все ключи. Итог записи, завершившейся ПОЗЖЕ более
/// нового действия, не должен перетирать статус этого действия: иначе после двойного клика
/// владелец видит итог первой записи («Не сохранено»), хотя последняя прошла.
/// Без окон: секция не строится, IPC — мёртвый сокет, коммиттер отпускается вручную.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class AllSettingsStatusGenerationSourceContractTests: XCTestCase {

    private var pending: [CheckedContinuation<Bool, Never>] = []

    override func setUp() {
        super.setUp()
        _ = QuietTestUI.install(in: self)
        pending = []
    }

    private func makePanel() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            settingsCommitter: { [weak self] _ in
                Task { @MainActor in
                    await withCheckedContinuation { self?.pending.append($0) }
                }
            },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
    }

    private func toggle(_ key: String, _ state: NSControl.StateValue) -> NSButton {
        let button = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        button.identifier = NSUserInterfaceItemIdentifier(key)
        button.state = state
        return button
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }

    func test_olderWriteFinishingLast_doesNotOverwriteNewerResult() {
        let panel = makePanel()
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)

        panel.onAllSettingsToggle(toggle("flag_a", .on))
        waitUntil { pending.count == 1 }
        panel.onAllSettingsToggle(toggle("flag_b", .on))
        waitUntil { pending.count == 2 }
        XCTAssertEqual(pending.count, 2)

        pending[1].resume(returning: true)   // новая запись подтверждена
        waitUntil { label.stringValue == HistoryPanelController.allSettingsSaveStatus(key: "flag_b", saved: true) }
        pending[0].resume(returning: false)  // старая отказала позже
        settle()

        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "flag_b", saved: true),
                       "итог устаревшей записи не должен перетирать статус более нового действия")
    }

    func test_doubleClickSameKey_showsLatestWriteResult() {
        let panel = makePanel()
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)
        let button = toggle("flag_a", .on)

        panel.onAllSettingsToggle(button)
        waitUntil { pending.count == 1 }
        button.state = .off  // владелец кликнул ещё раз
        panel.onAllSettingsToggle(button)
        waitUntil { pending.count == 2 }

        pending[1].resume(returning: true)
        settle()
        pending[0].resume(returning: false)
        settle()

        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "flag_a", saved: true))
        XCTAssertEqual(button.state, .off, "отказ старой записи не откатывает более новый клик")
    }

    func test_newerWritePending_olderResultDoesNotReplaceSavingStatus() {
        let panel = makePanel()
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)

        panel.onAllSettingsToggle(toggle("flag_a", .on))
        waitUntil { pending.count == 1 }
        panel.onAllSettingsToggle(toggle("flag_b", .on))
        waitUntil { pending.count == 2 }

        pending[0].resume(returning: true)
        settle()
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSavingStatus(key: "flag_b"),
                       "пока последняя запись не завершилась, строка говорит «сохраняю» про неё")

        pending[1].resume(returning: false)
        waitUntil { label.stringValue != HistoryPanelController.allSettingsSavingStatus(key: "flag_b") }
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "flag_b", saved: false))
    }

    func test_fieldThenToggle_fieldResultFinishingLast_doesNotOverwrite() {
        let panel = makePanel()
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)
        let field = NSTextField(string: "42")
        field.identifier = NSUserInterfaceItemIdentifier("some_number")

        panel.onAllSettingsFieldCommitted(field)
        waitUntil { pending.count == 1 }
        panel.onAllSettingsToggle(toggle("flag_b", .on))
        waitUntil { pending.count == 2 }

        pending[1].resume(returning: true)
        settle()
        pending[0].resume(returning: false)
        settle()

        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "flag_b", saved: true))
    }

    func test_singleWrite_stillReportsItsResult() {
        let panel = makePanel()
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)

        panel.onAllSettingsToggle(toggle("flag_a", .on))
        waitUntil { pending.count == 1 }
        pending[0].resume(returning: true)
        waitUntil { label.stringValue == HistoryPanelController.allSettingsSaveStatus(key: "flag_a", saved: true) }
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "flag_a", saved: true))
    }
}
