import AppKit
import XCTest
@testable import KrabEarAgent

/// Контролы, которых нет в syncSettingsControls, после отказа бэкенда оставались в положении,
/// которое бэкенд не принял: общий путь applySettingsPatch откатывает только то, что
/// синхронизирует syncSettingsControls. Теперь — запись с подтверждением и откат к факту.
/// Без окон: контролы не встраиваются, IPC — мёртвый сокет.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class UnsyncedControlsRevertSourceContractTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // Поздние алерты панели на мёртвом сокете — в тихий показчик, не на экран.
        _ = QuietTestUI.install(in: self)
    }

    private func makePanel(result: Bool, committed: ((([String: Any]) -> Void))? = nil) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            settingsCommitter: { patch in
                committed?(patch)
                return Task { result }
            },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
    }

    private func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    // MARK: - «Все настройки»: тумблер

    func test_allSettingsToggle_rejected_revertsAndSaysNotSaved() {
        let panel = makePanel(result: false)
        let label = NSTextField(labelWithString: "")
        panel.installAllSettingsStatusLabelForTest(label)
        let toggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        toggle.identifier = NSUserInterfaceItemIdentifier("some_flag")
        toggle.state = .on  // владелец включил; в бэкенде — выкл
        panel.onAllSettingsToggle(toggle)
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSavingStatus(key: "some_flag"))
        waitUntil { toggle.state == .off }
        XCTAssertEqual(toggle.state, .off, "бэкенд не принял — тумблер обязан вернуться")
        XCTAssertEqual(label.stringValue, HistoryPanelController.allSettingsSaveStatus(key: "some_flag", saved: false))
    }

    func test_allSettingsToggle_confirmed_keepsState() {
        var patch: [String: Any]?
        let panel = makePanel(result: true, committed: { patch = $0 })
        let toggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        toggle.identifier = NSUserInterfaceItemIdentifier("some_flag")
        toggle.state = .on
        panel.onAllSettingsToggle(toggle)
        settle()
        XCTAssertEqual(toggle.state, .on)
        XCTAssertEqual(patch?["some_flag"] as? Bool, true)
    }

    // MARK: - «Модель STT в памяти»

    func test_sttWarmup_rejected_revertsToActual() {
        let panel = makePanel(result: false)
        let toggle = panel.makeSTTWarmupToggle()  // по настройкам — выкл
        toggle.state = .on
        panel.onSTTWarmupOnStartupChanged()
        waitUntil { toggle.state == .off }
        XCTAssertEqual(toggle.state, .off)
    }

    func test_sttEnforce_rejected_revertsToActual_andRowAvailability() {
        let panel = makePanel(result: false)
        let toggle = panel.makeSTTEnforceToggle()  // по настройкам — выкл
        let (_, stepper) = panel.makeSTTIdleStepperAndLabel()
        toggle.state = .on
        panel.onSTTEnforceUnloadChanged()
        waitUntil { toggle.state == .off }
        XCTAssertEqual(toggle.state, .off)
        XCTAssertFalse(stepper.isEnabled, "выгрузка при простое не включилась — простой недоступен")
    }

    func test_sttIdle_rejected_revertsStepperAndLabel() {
        let panel = makePanel(result: false)
        let (label, stepper) = panel.makeSTTIdleStepperAndLabel()  // по настройкам — 10 мин
        stepper.integerValue = 30
        panel.onSTTIdleUnloadChanged()
        waitUntil { stepper.integerValue == 10 }
        XCTAssertEqual(stepper.integerValue, 10)
        XCTAssertEqual(label.stringValue, "10 мин")
    }

    func test_sttIdle_confirmed_keepsValue() {
        var patch: [String: Any]?
        let panel = makePanel(result: true, committed: { patch = $0 })
        let (label, stepper) = panel.makeSTTIdleStepperAndLabel()
        stepper.integerValue = 30
        panel.onSTTIdleUnloadChanged()
        settle()
        XCTAssertEqual(stepper.integerValue, 30)
        XCTAssertEqual(label.stringValue, "30 мин")
        XCTAssertEqual(patch?["gigaam_idle_unload_sec"] as? Double, 1800)
    }

    func test_rejected_doesNotRevert_ifOwnerChangedAgain() {
        var release: CheckedContinuation<Bool, Never>?
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        let panel = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            settingsCommitter: { _ in Task { await withCheckedContinuation { release = $0 } } },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
        let (_, stepper) = panel.makeSTTIdleStepperAndLabel()
        stepper.integerValue = 30
        panel.onSTTIdleUnloadChanged()
        waitUntil { release != nil }
        stepper.integerValue = 45  // владелец успел изменить ещё раз
        release?.resume(returning: false)
        settle()
        XCTAssertEqual(stepper.integerValue, 45, "откат не должен затирать более новый ввод")
    }

    // MARK: - Наблюдатель звонков

    func test_callObserverHud_rejected_reverts() {
        let panel = makePanel(result: false)
        let toggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        toggle.state = .off  // владелец выключил; в бэкенде — вкл
        panel.onCallObserverHudEnabledChanged(toggle)
        waitUntil { toggle.state == .on }
        XCTAssertEqual(toggle.state, .on)
    }

    func test_callObserverAutoplay_rejected_reverts() {
        let panel = makePanel(result: false)
        let toggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        toggle.state = .on
        panel.onCallObserverAutoplayChanged(toggle)
        waitUntil { toggle.state == .off }
        XCTAssertEqual(toggle.state, .off)
    }

    // MARK: - Микрофон («Диагностика»)

    func test_audioDevice_rejected_revertsToSavedDevice() {
        let panel = makePanel(result: false)
        let picker = panel.audioDeviceSelector
        picker.removeAllItems()
        picker.addItems(withTitles: [HistoryPanelController.defaultAudioDeviceTitle, "USB Mic"])
        picker.selectItem(at: 1)
        panel.onAudioDeviceChanged()
        waitUntil { picker.indexOfSelectedItem == 0 }
        XCTAssertEqual(picker.indexOfSelectedItem, 0, "в настройках устройство не задано — «По умолчанию»")
    }

    func test_audioDevice_confirmed_keepsSelection() {
        var patch: [String: Any]?
        let panel = makePanel(result: true, committed: { patch = $0 })
        let picker = panel.audioDeviceSelector
        picker.removeAllItems()
        picker.addItems(withTitles: [HistoryPanelController.defaultAudioDeviceTitle, "USB Mic"])
        picker.selectItem(at: 1)
        panel.onAudioDeviceChanged()
        settle()
        XCTAssertEqual(picker.indexOfSelectedItem, 1)
        XCTAssertEqual(patch?["selected_input_device"] as? String, "USB Mic")
    }
}
