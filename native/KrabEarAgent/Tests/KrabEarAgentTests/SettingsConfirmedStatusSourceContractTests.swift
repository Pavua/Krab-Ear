import AppKit
import XCTest
@testable import KrabEarAgent

/// «Ложный успех» настроек в «Все настройки» и «Модель STT в памяти»: статус
/// «Сохранено» / «Применится…» шёл сразу после записи «выстрелил и забыл».
/// Теперь до ответа — «Сохраняю…», итог — только по подтверждённой записи.
/// Без окон: контролы создаются, но никуда не встраиваются; IPC — мёртвый сокет.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class SettingsConfirmedStatusSourceContractTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // Поздние алерты панели на мёртвом сокете — в тихий показчик, не на экран.
        _ = QuietTestUI.install(in: self)
    }

    private func makePanel(
        committer: (([String: Any]) -> Task<Bool, Never>)?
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

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    // MARK: - «Все настройки»

    private func commitField(key: String, value: String, result: Bool) -> (NSTextField, [String: Any]?) {
        var committed: [String: Any]?
        let panel = makePanel(committer: { patch in
            committed = patch
            return Task { result }
        })
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)
        let field = NSTextField(string: value)
        field.identifier = NSUserInterfaceItemIdentifier(key)
        panel.onAllSettingsFieldCommitted(field)
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSavingStatus(key: key),
                       "итог показан до ответа бэкенда")
        let final = HistoryPanelController.allSettingsSaveStatus(key: key, saved: result)
        waitUntil { label.stringValue == final }
        XCTAssertEqual(label.stringValue, final)
        return (label, committed)
    }

    func test_allSettings_confirmed_saysSaved_andKeepsNumericType() {
        let (_, committed) = commitField(key: "rt_partial_interval_sec", value: "2", result: true)
        XCTAssertEqual(committed?["rt_partial_interval_sec"] as? Int, 2)
    }

    func test_allSettings_rejected_saysNotSaved() {
        let (label, _) = commitField(key: "rt_partial_interval_sec", value: "2", result: false)
        XCTAssertFalse(label.stringValue.hasPrefix("Сохранено"))
    }

    // MARK: - «Модель STT в памяти»

    private func changeDevice(result: Bool) -> (NSPopUpButton, NSTextField, [String: Any]?) {
        var committed: [String: Any]?
        let panel = makePanel(committer: { patch in
            committed = patch
            return Task { result }
        })
        let picker = panel.makeSTTDevicePicker()
        let (_, _, label) = panel.makeSTTButtonsAndLabel()
        picker.selectItem(at: 1)  // cpu; в настройках — mps
        panel.onSTTDeviceChanged()
        XCTAssertEqual(label.stringValue, HistoryPanelController.sttDeviceSavingStatus,
                       "итог показан до ответа бэкенда")
        let final = HistoryPanelController.sttDeviceSaveStatus(saved: result)
        waitUntil { label.stringValue == final }
        XCTAssertEqual(label.stringValue, final)
        return (picker, label, committed)
    }

    func test_sttDevice_confirmed_keepsSelection() {
        let (picker, _, committed) = changeDevice(result: true)
        XCTAssertEqual(committed?["stt_gigaam_device"] as? String, "cpu")
        XCTAssertEqual(picker.indexOfSelectedItem, 1)
    }

    func test_sttDevice_rejected_revertsToActualDevice() {
        let (picker, _, _) = changeDevice(result: false)
        XCTAssertEqual(picker.indexOfSelectedItem, 0, "выбор не вернулся к фактическому устройству (mps)")
    }

    func test_noCommitter_neverClaimsSuccess() {
        let panel = makePanel(committer: nil)
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)
        let field = NSTextField(string: "x")
        field.identifier = NSUserInterfaceItemIdentifier("some_key")
        panel.onAllSettingsFieldCommitted(field)
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "some_key", saved: false))
    }
}
