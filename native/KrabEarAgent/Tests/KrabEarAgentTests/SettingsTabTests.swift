import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 5b редизайна: отдельный раздел «Настройки» (8-й пункт, ⌘8).
/// План — docs/design/PR5_SETTINGS_PLAN_2026-11.md §3 (вариант B).
@MainActor
final class SettingsTabTests: XCTestCase {

    private typealias Tab = HistoryPanelController.PanelTab

    private var savedVariant: Any?
    private var savedGroup: Any?

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        savedVariant = UserDefaults.standard.object(forKey: UserDefaults.krabUseClaudeDesignKey)
        savedGroup = UserDefaults.standard.object(forKey: SettingsTabView.selectedGroupDefaultsKey)
        UserDefaults.standard.removeObject(forKey: SettingsTabView.selectedGroupDefaultsKey)
    }

    override func tearDown() {
        for (key, saved) in [(UserDefaults.krabUseClaudeDesignKey, savedVariant),
                             (SettingsTabView.selectedGroupDefaultsKey, savedGroup)] {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    private func makeController(claudeDesign: Bool) -> HistoryPanelController {
        UserDefaults.standard.useClaudeDesignVariant = claudeDesign
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            onToggleRecording: {},
            onRestartAgent: {},
            onStopAgent: {},
            onPasteHistoryItem: { _ in },
            onSwapRuEsDirection: {}
        )
    }

    private func tabView(_ tab: Tab, in controller: HistoryPanelController) throws -> NSView {
        let idx = controller.mainTabView.indexOfTabViewItem(withIdentifier: tab.rawValue)
        XCTAssertNotEqual(idx, NSNotFound, "нет вкладки \(tab.rawValue)")
        return try XCTUnwrap(controller.mainTabView.tabViewItem(at: idx).view)
    }

    private func section(_ id: String, under root: NSView) -> CollapsibleSectionView? {
        if let s = root as? CollapsibleSectionView, s.sectionId == id { return s }
        for sub in root.subviews { if let found = section(id, under: sub) { return found } }
        return nil
    }

    // MARK: - Раздел и белый список ui_last_tab

    func test_settingsTab_isEighthSection_withGearSymbol() {
        XCTAssertEqual(Tab.ordered.count, 8)
        XCTAssertEqual(Tab.ordered.last, .settings)
        XCTAssertEqual(Tab.settings.rawValue, "settings", "значение ui_last_tab — контракт с бэкендом")
        XCTAssertEqual(Tab.settings.title, "Настройки")
        XCTAssertEqual(Tab.settings.symbolName, "gearshape")
        XCTAssertNotNil(NSImage(systemSymbolName: Tab.settings.symbolName, accessibilityDescription: nil))
    }

    func test_fromSettingsValue_restoresSettings_andUnknownStillFallsBackToDictation() {
        XCTAssertEqual(Tab.from(settingsValue: "settings"), .settings)
        XCTAssertEqual(Tab.from(settingsValue: "nonsense"), .dictation)
        for tab in Tab.ordered { XCTAssertEqual(Tab.from(settingsValue: tab.rawValue), tab) }
    }

    func test_shortcutDigits_followOrderedSections() {
        for (i, tab) in Tab.ordered.enumerated() {
            XCTAssertEqual(Tab.forShortcutDigit("\(i + 1)"), tab, "⌘\(i + 1)")
        }
        XCTAssertEqual(Tab.forShortcutDigit("8"), .settings)
        XCTAssertNil(Tab.forShortcutDigit("9"))
        XCTAssertNil(Tab.forShortcutDigit("0"))
        XCTAssertNil(Tab.forShortcutDigit("f"))
        XCTAssertNil(Tab.forShortcutDigit(nil))
        let help = HistoryPanelController.keyboardShortcutsHelpText()
        XCTAssertTrue(help.contains("⌘8"))
        XCTAssertTrue(help.contains("Настройки"))
    }

    func test_tabViewItems_matchOrderedSections() {
        let controller = makeController(claudeDesign: false)
        let ids = controller.mainTabView.tabViewItems.map { String(describing: $0.identifier ?? "") }
        XCTAssertEqual(ids, Tab.ordered.map(\.rawValue))
    }

    // MARK: - Переезд настроек и аналитики

    private func assertSettingsMoved(claudeDesign: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let controller = makeController(claudeDesign: claudeDesign)
        let stack = controller.activeSettingsStack
        XCTAssertTrue(stack.isDescendant(of: controller.settingsTabView.contentColumn),
                      "настройки не в разделе «Настройки»", file: file, line: line)
        XCTAssertTrue(stack.isDescendant(of: try tabView(.settings, in: controller)), file: file, line: line)
        XCTAssertFalse(stack.isDescendant(of: try tabView(.dictation, in: controller)),
                       "настройки остались в «Диктовке»", file: file, line: line)
    }

    func test_gemini_settingsLiveInSettingsTab_notInDictation() throws {
        try assertSettingsMoved(claudeDesign: false)
    }

    func test_claudeDesign_settingsLiveInSettingsTab_notInDictation() throws {
        try assertSettingsMoved(claudeDesign: true)
    }

    func test_analyticsAndHealth_liveInDiagnostics_notInDictation() throws {
        for cd in [false, true] {
            let controller = makeController(claudeDesign: cd)
            let diagnostics = try tabView(.diagnostics, in: controller)
            let dictation = try tabView(.dictation, in: controller)
            for id in ["dictation_analytics", "dictation_health"] {
                XCTAssertNotNil(section(id, under: diagnostics), "\(id) нет в «Диагностике» (cd=\(cd))")
                XCTAssertNil(section(id, under: dictation), "\(id) осталась в «Диктовке» (cd=\(cd))")
            }
        }
    }

    // MARK: - Фильтр групп

    private func visibleEntries(_ stack: NSStackView) -> [String] {
        stack.arrangedSubviews.filter { !$0.isHidden }.map { view in
            if let s = view as? CollapsibleSectionView { return s.sectionId }
            return view.identifier?.rawValue ?? "?"
        }
    }

    private func assertFilter(claudeDesign: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let controller = makeController(claudeDesign: claudeDesign)
        let table = SettingsGroupLayout.table(for: claudeDesign ? .claudeDesign : .gemini)
        for entry in table {
            controller.settingsTabView.select(entry.group)
            let visible = visibleEntries(controller.activeSettingsStack)
            XCTAssertEqual(visible, [entry.group.headerIdentifier] + entry.sectionIds,
                           "группа \(entry.group.rawValue): видно лишнее или не всё", file: file, line: line)
        }
    }

    func test_gemini_groupFilter_showsOnlySelectedGroup() {
        assertFilter(claudeDesign: false)
    }

    func test_claudeDesign_groupFilter_showsOnlySelectedGroup() {
        assertFilter(claudeDesign: true)
    }

    func test_firstOpen_showsDictationGroup() {
        let controller = makeController(claudeDesign: false)
        XCTAssertEqual(controller.settingsTabView.selectedGroup, .dictation)
    }

    // MARK: - Навигатор групп

    func test_navigatorMode_hysteresis() {
        XCTAssertEqual(SettingsTabView.mode(forWidth: 652, current: .top), .top)
        XCTAssertEqual(SettingsTabView.mode(forWidth: 719, current: .top), .top)
        XCTAssertEqual(SettingsTabView.mode(forWidth: 720, current: .top), .side)
        XCTAssertEqual(SettingsTabView.mode(forWidth: 705, current: .side), .side, "гистерезис")
        XCTAssertEqual(SettingsTabView.mode(forWidth: 699, current: .side), .top)
    }

    func test_selection_isMarkedNotOnlyByColor() {
        let view = SettingsTabView(defaults: UserDefaults(suiteName: "krab-settings-tab-test-\(UUID().uuidString)")!)
        view.select(.privacy)
        let selected = view.rows.filter(\.isSelected)
        XCTAssertEqual(selected.map(\.group), [.privacy])
        let row = selected[0]
        XCTAssertTrue(row.isAccentBarVisible, "нет полосы у выбранной группы")
        XCTAssertTrue(row.isTitleBold, "выбранная группа не выделена начертанием")
        XCTAssertTrue(row.isAccessibilitySelected())
        XCTAssertEqual(row.accessibilityLabel(), SettingsGroup.privacy.title)
        XCTAssertGreaterThanOrEqual(row.titleFontSize, 15)
        for other in view.rows where other !== row {
            XCTAssertFalse(other.isAccentBarVisible)
            XCTAssertFalse(other.isTitleBold)
        }
        XCTAssertEqual(view.groupPopUp.titleOfSelectedItem, SettingsGroup.privacy.title)
    }

    /// Длинные имена групп жирным (выбранное состояние) помещаются в боковой список
    /// без многоточия: владельцу с плохим зрением обрезка мешает читать.
    func test_sideList_fitsLongestGroupTitle_inBold() {
        let bold = NSFont.systemFont(ofSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .bold)
        let padding = KrabEarTheme.Metrics.comfortable + KrabEarTheme.Metrics.standard
        for group in SettingsGroup.allCases {
            let width = (group.title as NSString).size(withAttributes: [.font: bold]).width
            XCTAssertLessThanOrEqual(ceil(width) + padding, SettingsTabView.sideListWidth,
                                     "«\(group.title)» обрежется в боковом списке")
        }
    }

    func test_userSelection_isRemembered_programmaticIsNot() throws {
        let suite = "krab-settings-tab-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = SettingsTabView(defaults: defaults)
        view.select(.system)
        XCTAssertNil(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey), "программный выбор не сохраняется")
        view.rows.first { $0.group == .recognition }?.simulateClick()
        XCTAssertEqual(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey), "recognition")
        XCTAssertEqual(SettingsTabView(defaults: defaults).selectedGroup, .recognition)
        defaults.set("garbage", forKey: SettingsTabView.selectedGroupDefaultsKey)
        XCTAssertEqual(SettingsTabView(defaults: defaults).selectedGroup, .dictation)
    }

    func test_popUpSelection_selectsGroup() throws {
        let suite = "krab-settings-tab-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = SettingsTabView(defaults: defaults)
        XCTAssertEqual(view.groupPopUp.numberOfItems, SettingsGroup.allCases.count)
        view.groupPopUp.selectItem(withTitle: SettingsGroup.developer.title)
        view.groupPopUpChanged(view.groupPopUp)
        XCTAssertEqual(view.selectedGroup, .developer)
        XCTAssertEqual(view.rows.filter(\.isSelected).map(\.group), [.developer])
    }

    /// Окно 640 / 860 — селектор сверху, 1280 — список слева; карточки не шире 760 pt.
    func test_navigatorLayout_at640_860_1280() throws {
        let expected: [(CGFloat, SettingsTabView.NavigatorMode)] = [(640, .top), (860, .top), (1280, .side)]
        for cd in [false, true] {
            for (width, mode) in expected {
                let controller = makeController(claudeDesign: cd)
                let window = try XCTUnwrap(controller.window)
                controller.selectPanelTab(.settings)
                window.setContentSize(NSSize(width: width, height: 820))
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.layoutSubtreeIfNeeded()
                let view = controller.settingsTabView
                let name = "cd=\(cd) \(Int(width))"
                XCTAssertEqual(window.contentView?.frame.width ?? 0, width, accuracy: 1, "\(name): окно распёрло")
                XCTAssertEqual(view.mode, mode, name)
                XCTAssertEqual(view.topBar.isHidden, mode == .side, name)
                XCTAssertEqual(view.sideList.isHidden, mode == .top, name)
                let column = view.contentColumn.frame
                XCTAssertGreaterThan(column.width, 300, "\(name): колонка схлопнулась")
                XCTAssertLessThanOrEqual(column.width, SettingsTabView.contentMaxWidth + 0.5, "\(name): шире 760")
                XCTAssertLessThanOrEqual(view.scrollView.frame.maxX, view.bounds.maxX + 0.5, name)
                if mode == .side {
                    XCTAssertEqual(view.sideList.frame.width, SettingsTabView.sideListWidth, accuracy: 0.5, name)
                    XCTAssertGreaterThanOrEqual(view.scrollView.frame.minX, view.sideList.frame.maxX, name)
                } else {
                    XCTAssertGreaterThanOrEqual(view.topBar.frame.height, 36, name)
                }
                XCTAssertFalse(view.hasAmbiguousLayout, "\(name): неоднозначная раскладка")
            }
        }
    }
}
