import AppKit
import XCTest
@testable import KrabEarAgent

/// Реальный контроллер и секции AppKit, без NSWindow, показа панели и живого IPC.
@MainActor
// XCTest вызывает синхронные lifecycle hooks вне actor-аннотации;
// всё изменяемое состояние этого финального класса защищено MainActor.
final class SettingsFocusReceiverTests: XCTestCase, @unchecked Sendable {
    private var savedDefaults: [String: Any] = [:]
    private let keys = [UserDefaults.krabUseClaudeDesignKey, SettingsTabView.selectedGroupDefaultsKey,
                        "CollapsibleSection_dictation_hotkeys", "CollapsibleSection_cd_hotkeys",
                        "CollapsibleSection_all_settings_table", "CollapsibleSection_cd_all_settings_table"]

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
            for key in keys { savedDefaults[key] = UserDefaults.standard.object(forKey: key) }
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            for key in keys {
                if let value = savedDefaults[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        super.tearDown()
    }

    private func makeController(
        cd: Bool, committer: (([String: Any]) -> Task<Bool, Never>)? = nil
    ) -> (HistoryPanelController, CollapsibleSectionView, CollapsibleSectionView) {
        UserDefaults.standard.useClaudeDesignVariant = cd
        let ipc = IPCClient(socketPath: "/unused", socketProvider: FocusSettingsProvider())
        let controller = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default }, settingsCommitter: committer,
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        controller.mainTabView.frame = NSRect(x: 0, y: 0, width: 860, height: 820)
        controller.mainTabView.tabViewType = .noTabsNoBorder
        for id in ["history", "settings"] {
            let item = NSTabViewItem(identifier: id)
            item.view = id == "settings" ? controller.settingsTabView : NSView()
            controller.mainTabView.addTabViewItem(item)
        }
        let (hotkey, all) = rebuildFocusSections(controller, cd: cd)
        return (controller, hotkey, all)
    }

    /// Пересобираем только затронутые секции: applyVisualTheme без окна намеренно ничего не делает.
    private func rebuildFocusSections(
        _ controller: HistoryPanelController, cd: Bool
    ) -> (CollapsibleSectionView, CollapsibleSectionView) {
        UserDefaults.standard.useClaudeDesignVariant = cd
        // Сначала отсоединяем CD-стек: без superview activeSettingsStack вернёт Gemini-стек.
        let column = controller.settingsTabView.contentColumn
        for view in column.arrangedSubviews {
            column.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for stack in [controller.activeSettingsStack, controller.settingsBarCD] {
            for view in stack.arrangedSubviews {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
        }
        let hotkey = cd ? controller.cdBuildHotkeySection() : controller.buildHotkeySection()
        let all = cd ? controller.cdBuildAllSettingsSection() : controller.buildAllSettingsSection()
        let stack = cd ? controller.settingsBarCD : controller.activeSettingsStack
        controller.settingsTabView.contentColumn.addArrangedSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalTo: controller.settingsTabView.contentColumn.widthAnchor).isActive = true
        let groups = controller.arrangeSettingsGroups([hotkey, all], into: stack,
                                                       variant: cd ? .claudeDesign : .gemini)
        controller.settingsTabView.setGroupViews(groups)
        hotkey.setExpanded(false, animated: false)
        all.setExpanded(false, animated: false)
        controller.settingsTabView.select(.system)
        return (hotkey, all)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func test_layoutSequence_movesSharedControlsWithoutDuplicatesOrLosingDraft() {
        let (controller, initialHotkey, initialAll) = makeController(cd: false)
        let field = controller.hfTokenField
        let hotkeyControls: [NSView] = [controller.hotkeySelector, controller.hotkeyProfileSelector]
        let tokenControls: [NSView] = [field, controller.hfTokenSaveButton, controller.hfTokenStatusLabel]
        let draft = " hf_synthetic_unsaved_draft "
        field.stringValue = draft
        // Удерживаем прежние деревья: перенос обязан удалить контролы и из скрытых родителей.
        var oldSections: [NSView] = [initialHotkey, initialAll]
        for cd in [true, true, false, false, true, false] {
            let (hotkey, all) = rebuildFocusSections(controller, cd: cd)
            let oldViews = oldSections.flatMap { descendants(of: $0) }
            let currentViews = [hotkey, all].flatMap { descendants(of: $0) }
            for control in hotkeyControls + tokenControls {
                XCTAssertEqual(currentViews.filter { $0 === control }.count, 1)
                XCTAssertFalse(oldViews.contains { $0 === control }, "контрол остался в прежней раскладке")
            }
            for control in hotkeyControls { XCTAssertTrue(control.isDescendant(of: hotkey)) }
            for control in tokenControls { XCTAssertTrue(control.isDescendant(of: all)) }
            XCTAssertEqual((oldViews + currentViews).compactMap { $0 as? NSSecureTextField }.count, 1)
            XCTAssertEqual(currentViews.compactMap { $0 as? NSPopUpButton }.count, 2)
            XCTAssertEqual(field.stringValue, draft, "пересборка не должна затирать черновик")
            XCTAssertNil(controller.window)
            oldSections.append(contentsOf: [hotkey, all])
        }
    }

    func test_layoutSequence_reassignsHFTokenActionAndSavesOncePerFieldAction() async {
        var submittedTokens: [String] = []
        let (controller, _, _) = makeController(cd: false, committer: { patch in
            submittedTokens.append(patch["hf_token"] as? String ?? "")
            return Task { true }
        })
        let field = controller.hfTokenField
        var expectedTokens: [String] = []
        for (index, cd) in [true, true, false, false, true, false].enumerated() {
            let draft = "hf_synthetic_sequence_\(index)"
            field.stringValue = draft
            // Проверяем именно повторное назначение, а не случайно уцелевшую проводку.
            field.target = nil
            field.action = nil
            controller.hfTokenSaveButton.target = nil
            controller.hfTokenSaveButton.action = nil
            _ = rebuildFocusSections(controller, cd: cd)
            XCTAssertTrue(field.target === controller)
            XCTAssertEqual(field.action, #selector(HistoryPanelController.onHFTokenCommitted(_:)))
            XCTAssertTrue(controller.hfTokenSaveButton.target === controller)
            XCTAssertEqual(controller.hfTokenSaveButton.action, field.action)
            XCTAssertEqual(field.stringValue, draft)
            XCTAssertEqual(submittedTokens, expectedTokens, "сборка сама не сохраняет токен")

            XCTAssertTrue(field.sendAction(field.action, to: field.target))
            await waitForSave(controller)
            await Task.yield()
            expectedTokens.append(draft)
            XCTAssertEqual(submittedTokens, expectedTokens, "одно действие — ровно одна запись")
            XCTAssertEqual(field.stringValue, "", "подтверждённое действие дошло до обработчика")
            XCTAssertEqual(controller.hfTokenStatusLabel.stringValue, "Токен Hugging Face сохранён")
            XCTAssertNil(controller.window)
        }
    }

    private func waitForSettings(_ controller: HistoryPanelController) async {
        for _ in 0..<100 {
            if controller.mainTabView.selectedTabViewItem?.identifier as? String == "settings" { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func test_hotkeyNotification_selectsDictationAndExpandsHotkeys_inBothVariants() async {
        for cd in [false, true] {
            let (controller, hotkey, all) = makeController(cd: cd)
            NotificationCenter.default.post(name: .focusHotkeyTab, object: nil)
            await waitForSettings(controller)
            XCTAssertEqual(controller.mainTabView.selectedTabViewItem?.identifier as? String, "settings")
            XCTAssertEqual(controller.settingsTabView.selectedGroup, .dictation)
            XCTAssertTrue(hotkey.isExpanded)
            XCTAssertFalse(hotkey.isHidden)
            XCTAssertFalse(all.isExpanded)
            XCTAssertNil(controller.window)
        }
    }

    func test_hfNotification_selectsDeveloperAndExpandsAllSettings_inBothVariants() async {
        for cd in [false, true] {
            let (controller, hotkey, all) = makeController(cd: cd)
            NotificationCenter.default.post(name: .focusHFTokenSetting, object: nil)
            await waitForSettings(controller)
            XCTAssertEqual(controller.mainTabView.selectedTabViewItem?.identifier as? String, "settings")
            XCTAssertEqual(controller.settingsTabView.selectedGroup, .developer)
            XCTAssertTrue(all.isExpanded)
            XCTAssertFalse(all.isHidden)
            XCTAssertFalse(hotkey.isExpanded)
            XCTAssertNil(controller.window)
            XCTAssertTrue(controller.hfTokenField.isDescendant(of: all))
            XCTAssertEqual(controller.hfTokenField.stringValue, "", "секрет из ответа не копируется в редактор")
        }
    }

    /// Свёрнутый NSStackView вправе отсоединить скрытое содержимое.
    /// Искусственно воспроизводим только эту границу; физический фокус требует UI-приёмки.
    func test_sectionIsExpandedEvenWhenCollapsedContentHasNoSuperview() async {
        for cd in [false, true] {
            for isHF in [false, true] {
                let (controller, hotkey, all) = makeController(cd: cd)
                let section = isHF ? all : hotkey
                section.contentStackView.removeFromSuperview()
                XCTAssertNil(section.contentStackView.superview)
                NotificationCenter.default.post(name: isHF ? .focusHFTokenSetting : .focusHotkeyTab, object: nil)
                await waitForSettings(controller)
                XCTAssertTrue(section.isExpanded, "секция ищется в активной раскладке, не по скрытому контролу")
            }
        }
    }

    func test_backgroundPost_isDeliveredOnMainActor() async {
        let (controller, hotkey, _) = makeController(cd: false)
        await Task.detached {
            NotificationCenter.default.post(name: .focusHotkeyTab, object: nil)
        }.value
        await waitForSettings(controller)
        XCTAssertEqual(controller.settingsTabView.selectedGroup, .dictation)
        XCTAssertTrue(hotkey.isExpanded)
    }

    func test_teardownCancelsQueuedDeliveryAndFurtherNotifications() async {
        let (controller, hotkey, all) = makeController(cd: false)
        // Task обработчика ещё не мог выполниться: мы удерживаем MainActor.
        NotificationCenter.default.post(name: .focusHotkeyTab, object: nil)
        controller.stopObservingSettingsFocus()
        NotificationCenter.default.post(name: .focusHFTokenSetting, object: nil)
        await waitForSettings(controller)
        XCTAssertEqual(controller.mainTabView.selectedTabViewItem?.identifier as? String, "history")
        XCTAssertEqual(controller.settingsTabView.selectedGroup, .system)
        XCTAssertFalse(hotkey.isExpanded)
        XCTAssertFalse(all.isExpanded)
    }

    func test_observersDoNotRetainController() async {
        weak var released: HistoryPanelController?
        autoreleasepool {
            let (controller, _, _) = makeController(cd: false)
            released = controller
            NotificationCenter.default.post(name: .focusHotkeyTab, object: nil)
        }
        XCTAssertNil(released)
        NotificationCenter.default.post(name: .focusHFTokenSetting, object: nil)
        await Task.yield()
        XCTAssertNil(released)
    }

    private func waitForSave(_ controller: HistoryPanelController) async {
        for _ in 0..<100 {
            if !controller.hfTokenSavePending { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("сохранение не завершилось")
    }

    func test_secureEditorSavesOnlyNewTokenAndClearsAcknowledgedDraft() async {
        var patch: [String: Any] = [:]
        let (controller, _, _) = makeController(cd: true, committer: {
            patch = $0
            return Task { true }
        })
        controller.hfTokenField.stringValue = " hf_synthetic_test "
        controller.onHFTokenCommitted(nil)
        await waitForSave(controller)
        XCTAssertEqual(patch["hf_token"] as? String, "hf_synthetic_test")
        XCTAssertEqual(patch.count, 1)
        XCTAssertEqual(controller.hfTokenField.stringValue, "")
        XCTAssertEqual(controller.hfTokenStatusLabel.stringValue, "Токен Hugging Face сохранён")
        XCTAssertTrue(controller.hfTokenSaveButton.isEnabled)
    }

    func test_secureEditorPreservesDraftOnRefusalOrMissingCommitter() async {
        for committer: (([String: Any]) -> Task<Bool, Never>)? in [nil, { _ in Task { false } }] {
            let (controller, _, _) = makeController(cd: false, committer: committer)
            controller.hfTokenField.stringValue = "hf_synthetic_test"
            controller.onHFTokenCommitted(nil)
            await waitForSave(controller)
            XCTAssertEqual(controller.hfTokenField.stringValue, "hf_synthetic_test")
            XCTAssertEqual(controller.hfTokenStatusLabel.stringValue, "Бэкенд не подтвердил сохранение токена")
            XCTAssertFalse(controller.hfTokenStatusLabel.stringValue.contains("hf_synthetic_test"))
        }
    }

    func test_secureEditorDoesNotClearNewerDraftOrSubmitTwice() async {
        var writes = 0
        let (controller, _, _) = makeController(cd: false, committer: { _ in
            writes += 1
            return Task { true }
        })
        controller.hfTokenField.stringValue = "hf_synthetic_old"
        controller.onHFTokenCommitted(nil)
        controller.hfTokenField.stringValue = "hf_synthetic_new"
        controller.onHFTokenCommitted(nil)
        await waitForSave(controller)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(controller.hfTokenField.stringValue, "hf_synthetic_new")
        XCTAssertEqual(controller.hfTokenStatusLabel.stringValue,
                       "Предыдущий токен сохранён; новый ввод ещё не сохранён")
    }

    func test_reservedRedactionMarkerIsNotSubmittedOrReportedSaved() async {
        var writes = 0
        let (controller, _, _) = makeController(cd: false, committer: { _ in
            writes += 1
            return Task { true }
        })
        controller.hfTokenField.stringValue = " REDACTED \n"
        controller.onHFTokenCommitted(nil)
        await waitForSave(controller)
        XCTAssertEqual(writes, 0, "бэкенд пропускает REDACTED без записи, даже при успешном ACK")
        XCTAssertEqual(controller.hfTokenField.stringValue, " REDACTED \n")
        XCTAssertEqual(controller.hfTokenStatusLabel.stringValue, "Введите новый токен Hugging Face")
    }

    func test_emptyEditorDoesNotEraseSavedToken() {
        var writes = 0
        let (controller, _, _) = makeController(cd: false, committer: { _ in
            writes += 1
            return Task { true }
        })
        controller.hfTokenField.stringValue = "   "
        controller.onHFTokenCommitted(nil)
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(controller.hfTokenSavePending)
    }
}

private struct FocusSettingsProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(
            request: Array(payload), into: #"{"ok":true,"result":{"hf_token":"REDACTED"}}"#)
        return Data((response + "\n").utf8)
    }
}
