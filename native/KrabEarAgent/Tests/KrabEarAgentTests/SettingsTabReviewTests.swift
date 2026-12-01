import AppKit
import XCTest
@testable import KrabEarAgent

/// Ревью PR 5b (#2345): вывод «Диагностики» ведёт в «Настройки» → «Для разработчика»,
/// список групп управляется с клавиатуры, раскладка переживает смену варианта дизайна
/// на одном контроллере, выпадающий список работает через target/action.
@MainActor
final class SettingsTabReviewTests: XCTestCase {

    private var savedVariant: Any?
    private var savedGroup: Any?

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        _ = NSApplication.shared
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

    private func selectedTabId(_ controller: HistoryPanelController) -> String? {
        controller.mainTabView.selectedTabViewItem?.identifier as? String
    }

    // MARK: - 1. Вывод «Диагностики» (MAJOR)

    private func assertDiagnosticsOutputReachable(claudeDesign: Bool,
                                                  file: StaticString = #filePath, line: UInt = #line) throws {
        // Сохранённый выбор владельца — не умолчание: переход к выводу не должен его тронуть.
        UserDefaults.standard.set(SettingsGroup.privacy.rawValue, forKey: SettingsTabView.selectedGroupDefaultsKey)
        let controller = makeController(claudeDesign: claudeDesign)
        let window = try XCTUnwrap(controller.window, file: file, line: line)
        // Невысокое окно: секция вывода обязана оказаться в видимой области прокрутки.
        window.setContentSize(NSSize(width: 1280, height: 520))
        // Исходное состояние: владелец смотрит «Диктовку» в настройках, кнопку жмёт в «Диагностике».
        controller.settingsTabView.select(.dictation)
        controller.selectPanelTab(.diagnostics)

        let text = "=== Хранилище ===\nтест"
        controller.showDiagnosticsOutput(text)
        // Без принудительной раскладки перед проверкой: состояние — ровно то, что оставил метод.

        XCTAssertEqual(selectedTabId(controller), HistoryPanelController.PanelTab.settings.rawValue,
                       "вывод диагностики должен открывать «Настройки»", file: file, line: line)
        XCTAssertEqual(controller.settingsTabView.selectedGroup, .developer, file: file, line: line)
        XCTAssertEqual(controller.diagnosticsOutputView.string, text, file: file, line: line)
        XCTAssertFalse(controller.diagnosticsOutputView.isHiddenOrHasHiddenAncestor,
                       "вьюха вывода скрыта (чужая группа или вкладка)", file: file, line: line)
        let section = try XCTUnwrap(controller.diagnosticsSection, file: file, line: line)
        XCTAssertTrue(section.isExpanded, "секция вывода не раскрыта", file: file, line: line)
        XCTAssertEqual(UserDefaults.standard.string(forKey: SettingsTabView.selectedGroupDefaultsKey),
                       SettingsGroup.privacy.rawValue,
                       "программный переход не должен перезаписывать выбор владельца", file: file, line: line)
        let clip = controller.settingsTabView.scrollView.contentView
        let sectionInClip = clip.convert(section.bounds, from: section)
        XCTAssertGreaterThan(section.bounds.height, 0, "секция не получила геометрию", file: file, line: line)
        XCTAssertTrue(clip.bounds.intersects(sectionInClip),
                      "секция вывода вне видимой области: \(sectionInClip) vs \(clip.bounds)", file: file, line: line)
    }

    func test_gemini_diagnosticsOutput_opensDeveloperGroupInSettings() throws {
        try assertDiagnosticsOutputReachable(claudeDesign: false)
    }

    func test_claudeDesign_diagnosticsOutput_opensDeveloperGroupInSettings() throws {
        try assertDiagnosticsOutputReachable(claudeDesign: true)
    }

    // MARK: - 2. Клавиатура в списке групп (MAJOR)

    private func keyDown(_ keyCode: UInt16, _ chars: String, window: NSWindow,
                         modifiers: NSEvent.ModifierFlags = [], ignoringModifiers: String? = nil) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: chars, charactersIgnoringModifiers: ignoringModifiers ?? chars,
            isARepeat: false, keyCode: keyCode))
    }

    /// Стрелки сами несут .function/.numericPad — как настоящая клавиатура.
    private let arrowFlags: NSEvent.ModifierFlags = [.function, .numericPad]

    private func makeStandaloneSettings() throws -> (SettingsTabView, NSWindow, UserDefaults, String) {
        let suite = "krab-settings-tab-review-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let view = SettingsTabView(defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.contentView?.layoutSubtreeIfNeeded()
        return (view, window, defaults, suite)
    }

    func test_sideList_keyboard_arrowsChangeGroup_focusRingVisible() throws {
        let suite = "krab-settings-tab-review-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = SettingsTabView(defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.mode, .side)
        XCTAssertEqual(view.selectedGroup, .dictation)

        XCTAssertTrue(view.sideList.acceptsFirstResponder)
        XCTAssertTrue(window.makeFirstResponder(view.sideList), "список групп не берёт фокус")
        XCTAssertTrue(view.sideList.hasKeyboardFocus)
        let selectedRow = try XCTUnwrap(view.rows.first(where: \.isSelected))
        XCTAssertTrue(selectedRow.isKeyboardFocusRingVisible, "фокус не виден рамкой")
        XCTAssertFalse(view.rows.filter { !$0.isSelected }.contains(where: \.isKeyboardFocusRingVisible))

        // Настоящие события клавиатуры через окно (до keyDown первого ответчика).
        window.sendEvent(try keyDown(125, "\u{F701}", window: window))  // вниз
        XCTAssertEqual(view.selectedGroup, .recognition)
        window.sendEvent(try keyDown(125, "\u{F701}", window: window))
        XCTAssertEqual(view.selectedGroup, .textAndAI)
        window.sendEvent(try keyDown(126, "\u{F700}", window: window))  // вверх
        XCTAssertEqual(view.selectedGroup, .recognition)
        XCTAssertEqual(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey),
                       SettingsGroup.recognition.rawValue, "выбор стрелками — выбор владельца")
        let movedRow = try XCTUnwrap(view.rows.first(where: \.isSelected))
        XCTAssertTrue(movedRow.isKeyboardFocusRingVisible, "рамка фокуса не переехала за выбором")

        // Границы: вверх с первой группы — остаёмся.
        view.select(.dictation)
        window.sendEvent(try keyDown(126, "\u{F700}", window: window))
        XCTAssertEqual(view.selectedGroup, .dictation)

        // Space/Return — выбор текущей группы (запоминается).
        view.select(.privacy)
        window.sendEvent(try keyDown(49, " ", window: window))
        XCTAssertEqual(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey),
                       SettingsGroup.privacy.rawValue)
        view.select(.system)
        window.sendEvent(try keyDown(36, "\r", window: window))
        XCTAssertEqual(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey),
                       SettingsGroup.system.rawValue)

        // Уход фокуса — рамка пропадает.
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(view.rows.contains(where: \.isKeyboardFocusRingVisible))
        window.close()
    }

    /// Клики и key-view loop AppKit обрабатывает только у окна на экране; alpha 0 —
    /// окно «видимо» для AppKit, но не мелькает перед владельцем.
    private func orderOnScreenInvisibly(_ window: NSWindow) {
        QuietTestUI.orderOnScreenInvisibly(window)
    }

    func test_resize_movesNavigatorFocus_bothDirections() throws {
        let (view, window, defaults, suite) = try makeStandaloneSettings()
        defer { defaults.removePersistentDomain(forName: suite); window.close() }
        XCTAssertEqual(view.mode, .side)
        XCTAssertTrue(window.makeFirstResponder(view.sideList))

        // Широкий → узкий: фокус ровно на выпадающем списке, не на скрытом списке и не на окне.
        window.setContentSize(NSSize(width: 640, height: 820))
        XCTAssertEqual(view.mode, .top)
        XCTAssertFalse(view.sideList.acceptsFirstResponder)
        XCTAssertTrue(window.firstResponder === view.groupPopUp,
                      "после сужения фокус у \(String(describing: window.firstResponder))")
        XCTAssertFalse(view.sideList.hasKeyboardFocus)
        XCTAssertFalse(view.rows.contains(where: \.isKeyboardFocusRingVisible), "рамка осталась на скрытом списке")

        // Узкий → широкий: фокус возвращается на список групп.
        window.setContentSize(NSSize(width: 1280, height: 820))
        XCTAssertEqual(view.mode, .side)
        XCTAssertTrue(window.firstResponder === view.sideList,
                      "после расширения фокус у \(String(describing: window.firstResponder))")
        XCTAssertTrue(view.sideList.hasKeyboardFocus)
    }

    func test_resize_withoutNavigatorFocus_doesNotStealFocus() throws {
        let (view, window, defaults, suite) = try makeStandaloneSettings()
        defer { defaults.removePersistentDomain(forName: suite); window.close() }
        window.makeFirstResponder(nil)
        window.setContentSize(NSSize(width: 640, height: 820))
        XCTAssertFalse(window.firstResponder === view.groupPopUp, "сужение украло фокус")
        window.setContentSize(NSSize(width: 1280, height: 820))
        XCTAssertFalse(window.firstResponder === view.sideList, "расширение украло фокус")
    }

    func test_mouseClickOnRow_focusesList_thenArrowMovesFromClickedGroup() throws {
        let (view, window, defaults, suite) = try makeStandaloneSettings()
        defer { defaults.removePersistentDomain(forName: suite); window.close() }
        orderOnScreenInvisibly(window)
        window.makeFirstResponder(nil)
        let all = SettingsGroup.allCases
        let row = view.rows[2]
        let point = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        XCTAssertEqual(view.selectedGroup, all[2], "клик не выбрал строку")
        XCTAssertTrue(window.firstResponder === view.sideList, "клик не отдал фокус списку")

        window.sendEvent(try keyDown(125, "\u{F701}", window: window, modifiers: arrowFlags))
        XCTAssertEqual(view.selectedGroup, all[3])

        // Программный выбор фокус не трогает.
        window.makeFirstResponder(nil)
        view.select(all[0])
        XCTAssertFalse(window.firstResponder === view.sideList)
    }

    func test_modifiedArrows_doNotChangeGroup() throws {
        let (view, window, defaults, suite) = try makeStandaloneSettings()
        defer { defaults.removePersistentDomain(forName: suite); window.close() }
        XCTAssertTrue(window.makeFirstResponder(view.sideList))
        let start = view.selectedGroup
        for mod in [NSEvent.ModifierFlags.option, .control, .command, .shift] {
            window.sendEvent(try keyDown(125, "\u{F701}", window: window, modifiers: arrowFlags.union(mod)))
            XCTAssertEqual(view.selectedGroup, start, "\(mod) + ↓ сменил группу")
        }
        XCTAssertNil(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey))
        // Без модификаторов (только флаги стрелки) — работает.
        window.sendEvent(try keyDown(125, "\u{F701}", window: window, modifiers: arrowFlags))
        XCTAssertNotEqual(view.selectedGroup, start)
    }

    func test_tabAndShiftTab_walkRealKeyViewLoop() throws {
        let (view, window, defaults, suite) = try makeStandaloneSettings()
        defer { defaults.removePersistentDomain(forName: suite); window.close() }
        let field = NSTextField(string: "")
        view.contentColumn.addArrangedSubview(field)
        orderOnScreenInvisibly(window)
        window.autorecalculatesKeyViewLoop = true
        window.contentView?.layoutSubtreeIfNeeded()
        window.recalculateKeyViewLoop()
        XCTAssertTrue(window.makeFirstResponder(view.sideList))

        window.sendEvent(try keyDown(48, "\t", window: window))
        XCTAssertNotNil(field.currentEditor(), "Tab не увёл фокус из списка к полю: \(String(describing: window.firstResponder))")
        XCTAssertFalse(view.sideList.hasKeyboardFocus)

        window.sendEvent(try keyDown(48, "\u{19}", window: window, modifiers: .shift, ignoringModifiers: "\t"))
        XCTAssertTrue(window.firstResponder === view.sideList,
                      "Shift-Tab не вернул фокус списку: \(String(describing: window.firstResponder))")
    }

    // MARK: - 3. Смена варианта на одном контроллере (F03) и popup через target/action (F05)

    private func assertSingleActiveStack(_ controller: HistoryPanelController, claudeDesign: Bool,
                                         file: StaticString = #filePath, line: UInt = #line) {
        // settingsBar (Gemini) приватный: проверяем через activeSettingsStack и колонку,
        // в которой обязан лежать ровно один стек — активный.
        let active = controller.activeSettingsStack
        XCTAssertEqual(active === controller.settingsBarCD, claudeDesign,
                       "активен не тот вариант стека", file: file, line: line)
        if !claudeDesign {
            XCTAssertNil(controller.settingsBarCD.superview, "CD-стек остался в иерархии", file: file, line: line)
        }
        let column = controller.settingsTabView.contentColumn
        XCTAssertEqual(column.arrangedSubviews.count, 1, "в колонке не один стек", file: file, line: line)
        XCTAssertTrue(column.arrangedSubviews.first === active,
                      "в колонке «Настроек» не активный стек", file: file, line: line)
        XCTAssertFalse(active.isHiddenOrHasHiddenAncestor, "активный стек скрыт", file: file, line: line)
        let visible = active.arrangedSubviews.filter { !$0.isHidden }
        XCTAssertFalse(visible.isEmpty, "выбранная группа пустая", file: file, line: line)
    }

    func test_variantSwitch_onOneController_keepsSingleVisibleStack() throws {
        let controller = makeController(claudeDesign: false)
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 1280, height: 820))
        for claudeDesign in [false, true, false, true] {
            UserDefaults.standard.useClaudeDesignVariant = claudeDesign
            controller.applyVisualTheme()
            controller.selectPanelTab(.settings)
            controller.settingsTabView.select(.privacy)
            XCTAssertEqual(selectedTabId(controller), HistoryPanelController.PanelTab.settings.rawValue)
            assertSingleActiveStack(controller, claudeDesign: claudeDesign)
        }
    }

    func test_popUp_dispatchesThroughTargetAction() throws {
        let suite = "krab-settings-tab-review-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = SettingsTabView(defaults: defaults)
        let popUp = view.groupPopUp
        XCTAssertTrue(popUp.target === view, "target выпадающего списка не раздел")
        XCTAssertEqual(popUp.action, #selector(SettingsTabView.groupPopUpChanged(_:)))
        popUp.selectItem(withTitle: SettingsGroup.developer.title)
        XCTAssertTrue(popUp.sendAction(popUp.action, to: popUp.target), "action не доставлен")
        XCTAssertEqual(view.selectedGroup, .developer)
        XCTAssertEqual(defaults.string(forKey: SettingsTabView.selectedGroupDefaultsKey),
                       SettingsGroup.developer.rawValue)
    }
}
