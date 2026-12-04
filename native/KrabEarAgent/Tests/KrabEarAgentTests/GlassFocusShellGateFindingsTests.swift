/*
 GlassFocusShellGateFindingsTests — замечания независимого гейта G2a (03.12), шаг G2b Task 0
 (карточка `docs/superpowers/plans/2026-12-03-glass-focus-g2b-wiring.md`).

   0.1 строка заголовка и капсула управления при нехватке места обрезают подписи, а не наезжают;
   0.2 строка меню разделов нажимается из доступности тем же путём, что мышью;
   0.3 порядок фокуса: заголовок → сцена → капсула управления;
   0.4 повторная капсула работы не копит ограничения; фокус уходит с отключённой кнопки темы.

 Окно без показа на экране, без IPC, сети и микрофона.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

@MainActor
final class GlassFocusShellGateFindingsTests: XCTestCase {

    private typealias Tab = HistoryPanelController.PanelTab

    private var savedMotion: (() -> Bool)!

    override func setUp() {
        super.setUp()
        savedMotion = KrabEarAccessibility.reduceMotion
        KrabEarAccessibility.reduceMotion = { true }
    }

    override func tearDown() {
        KrabEarAccessibility.reduceMotion = savedMotion
        KrabEarTheme.Typography.scale = 1.0
        super.tearDown()
    }

    // MARK: - Помощники

    private func host(_ shell: GlassFocusShellView, width: CGFloat = 860) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView()
        window.contentView = content
        content.addSubview(shell)
        NSLayoutConstraint.activate([
            shell.topAnchor.constraint(equalTo: content.topAnchor),
            shell.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            shell.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            shell.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        return window
    }

    private func layout(_ window: NSWindow, width: CGFloat, dark: Bool) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(NSSize(width: width, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func isVisible(_ view: NSView, under root: NSView) -> Bool {
        var cur: NSView? = view
        while let c = cur, c !== root {
            if c.isHidden || c.alphaValue == 0 { return false }
            cur = c.superview
        }
        return cur === root
    }

    // MARK: - 0.1 Наезд вместо обрезки

    /// Самое длинное название раздела + длинный статус операции на 640 × 1.15: видимые элементы
    /// строки заголовка не пересекаются и не выходят за окно; слово статуса обрезается.
    func test_longStatus_titleRow_elementsDoNotIntersect() {
        KrabEarTheme.Typography.scale = 1.15
        let longStatus = "Транскрибирую файл 3 из 12 · обработка аудио"
        var violations: [String] = []
        for withWork in [false, true] {
            for dark in [false, true] {
                let shell = GlassFocusShellView(tab: .conversation,
                                                status: GlassFocusStatus(.working, longStatus))
                shell.setControls(primary: GlassFocusControlItem(title: "Начать", handler: {}),
                                  actions: [GlassFocusControlItem(title: "Копировать", handler: {})])
                if withWork {
                    shell.setWorkCapsule(GlassFocusStatusView(status: GlassFocusStatus(.recording, "Перевод · 12:03")))
                }
                let window = host(shell)
                shell.refreshTypography()
                layout(window, width: 640, dark: dark)
                let tag = "\(withWork ? "work" : "nowork") \(dark ? "тёмная" : "светлая")"

                var items: [(String, NSView)] = [("раздел", shell.sectionButton), ("статус", shell.statusView),
                                                 ("тема", shell.themeButton), ("действия", shell.actionsButton)]
                if let work = shell.workCapsule { items.append(("капсула работы", work)) }
                let visible = items.filter { isVisible($0.1, under: shell) }
                let frames = visible.map { ($0.0, $0.1.convert($0.1.bounds, to: shell)) }
                for (name, frame) in frames where frame.minX < -0.5 || frame.maxX > shell.bounds.width + 0.5 {
                    violations.append("\(tag): \(name) за краем окна \(frame)")
                }
                for i in frames.indices {
                    for j in frames.indices where j > i {
                        let overlap = frames[i].1.insetBy(dx: 0.5, dy: 0.5).intersection(frames[j].1.insetBy(dx: 0.5, dy: 0.5))
                        if !overlap.isNull, overlap.width > 0 {
                            violations.append("\(tag): «\(frames[i].0)» наезжает на «\(frames[j].0)» на \(Int(overlap.width)) pt")
                        }
                    }
                }
                let label = shell.statusView.label
                if label.frame.width + 0.5 < label.intrinsicContentSize.width {
                    // обрезано — так и должно быть; многоточие обязательно
                    if label.lineBreakMode != .byTruncatingTail {
                        violations.append("\(tag): статус обрезан без многоточия")
                    }
                }
                window.close()
            }
        }
        XCTAssertTrue(violations.isEmpty, "строка заголовка (\(violations.count)):\n" + violations.joined(separator: "\n"))
    }

    /// Длинные подписи капсулы управления на 640 × 1.15: кнопки целиком внутри капсулы.
    func test_controlCapsule_buttonsInsideCapsule_whenNarrow() {
        KrabEarTheme.Typography.scale = 1.15
        var violations: [String] = []
        for dark in [false, true] {
            let shell = GlassFocusShellView(tab: .liveTranslation)
            shell.setControls(
                primary: GlassFocusControlItem(title: "Остановить перевод", handler: {}),
                actions: [
                    GlassFocusControlItem(title: "Сменить пару языков", handler: {}),
                    GlassFocusControlItem(title: "Скопировать перевод", handler: {}),
                    GlassFocusControlItem(title: "Очистить поток фраз", handler: {}),
                ])
            let window = host(shell)
            shell.refreshTypography()
            layout(window, width: 640, dark: dark)
            let capsule = shell.controlCapsule.bounds
            let buttons = ([shell.primaryControl].compactMap { $0 } + shell.visibleActionControls)
            for button in buttons {
                let frame = button.convert(button.bounds, to: shell.controlCapsule)
                if frame.minX < -0.5 || frame.maxX > capsule.width + 0.5 {
                    violations.append("\(dark ? "тёмная" : "светлая"): «\(button.titleLabel.stringValue)» вне капсулы \(frame) / \(capsule)")
                }
            }
            let capsuleInShell = shell.controlCapsule.convert(capsule, to: shell)
            if capsuleInShell.minX < -0.5 || capsuleInShell.maxX > shell.bounds.width + 0.5 {
                violations.append("капсула за краем окна \(capsuleInShell)")
            }
            window.close()
        }
        XCTAssertTrue(violations.isEmpty, violations.joined(separator: "\n"))
    }

    // MARK: - 0.2 Меню разделов: нажатие из доступности

    /// VoiceOver «нажать» на строке → тот же путь, что `mouseUp`: `onSelect` ровно один раз.
    func test_sectionMenuRow_accessibilityPress_routesLikeMouseUp() {
        let menu = GlassFocusSectionMenu(tabs: Tab.ordered, current: .dictation, mood: .standard)
        var selected: [Tab] = []
        menu.onSelect = { selected.append($0) }
        guard let row = menu.rows.first(where: { $0.tab == .history }) else {
            return XCTFail("нет строки «История»")
        }
        XCTAssertTrue(row.accessibilityPerformPress(), "строка должна принимать нажатие доступности")
        XCTAssertEqual(selected, [.history])
    }

    /// Строка меню — один элемент доступности с той же подписью, что пункт меню (+ сочетание);
    /// дочерние подписи не торчат отдельными элементами.
    func test_sectionMenuRow_accessibility_consistentWithMenuItem() {
        let menu = GlassFocusSectionMenu(tabs: Tab.ordered, current: .settings, mood: .standard)
        for (item, row) in zip(menu.nsMenu.items, menu.rows) {
            XCTAssertEqual(item.title, row.tab.title)
            XCTAssertEqual(row.accessibilityLabel(), "\(row.tab.title), \(GlassFocusSectionMenuRow.shortcut(for: row.tab))")
            XCTAssertEqual(row.accessibilityRole(), .menuItem)
            for child in row.subviews {
                XCTAssertFalse(child.isAccessibilityElement(), "дочерний вид строки «\(row.tab.title)» — отдельный элемент")
            }
        }
    }

    // MARK: - 0.3 Порядок фокуса

    /// Tab: раздел → тема → «Все действия» → сцена → главная кнопка → действия → снова раздел.
    func test_keyViewLoop_title_stage_capsule() {
        let shell = GlassFocusShellView(tab: .history)
        shell.setControls(primary: GlassFocusControlItem(title: "Скопировать", handler: {}),
                          actions: [GlassFocusControlItem(title: "Вставить ещё раз", handler: {}),
                                    GlassFocusControlItem(title: "Удалить…", handler: {})])
        let stageFirst = NSButton(title: "первый", target: nil, action: nil)
        let stageLast = NSButton(title: "последний", target: nil, action: nil)
        for button in [stageFirst, stageLast] {
            button.translatesAutoresizingMaskIntoConstraints = false
            shell.stageContentHost.addSubview(button)
        }
        stageFirst.nextKeyView = stageLast
        shell.stageKeyViews = (first: stageFirst, last: stageLast)
        let window = host(shell)
        layout(window, width: 860, dark: false)

        guard let primary = shell.primaryControl else { return XCTFail("нет главной кнопки") }
        let actions = shell.visibleActionControls
        XCTAssertTrue(shell.sectionButton.nextKeyView === shell.themeButton, "раздел → тема")
        XCTAssertTrue(shell.themeButton.nextKeyView === shell.actionsButton, "тема → «Все действия»")
        XCTAssertTrue(shell.actionsButton.nextKeyView === stageFirst, "«Все действия» → сцена")
        XCTAssertTrue(stageFirst.nextKeyView === stageLast, "внутренний порядок сцены не тронут")
        XCTAssertTrue(stageLast.nextKeyView === primary, "сцена → главная кнопка")
        XCTAssertTrue(primary.nextKeyView === actions.first, "главная → первое действие")
        XCTAssertTrue(actions.last?.nextKeyView === shell.sectionButton, "последнее действие → раздел")

        // Узкий вид с капсулой работы: тема скрыта и выпадает из цепочки.
        shell.setWorkCapsule(GlassFocusStatusView(status: GlassFocusStatus(.recording, "01:12")))
        layout(window, width: 640, dark: false)
        XCTAssertTrue(shell.themeButton.isHidden)
        XCTAssertTrue(shell.sectionButton.nextKeyView === shell.actionsButton, "скрытая тема пропущена")
        XCTAssertTrue(shell.visibleActionControls.last?.nextKeyView === shell.sectionButton,
                      "скрытое третье действие пропущено")
        window.close()
    }

    // MARK: - 0.4 Мелочи

    /// Каркас задаёт высоту капсулы работы одним помеченным ограничением: повтор не копит,
    /// снятие капсулы его снимает (своя высота вида статуса не трогается).
    func test_setWorkCapsule_repeated_noConstraintAccumulation() {
        let shell = GlassFocusShellView(tab: .dictation)
        let work = GlassFocusStatusView(status: GlassFocusStatus(.recording, "01:12"))
        func shellHeights() -> [NSLayoutConstraint] {
            work.constraints.filter { $0.isActive && $0.identifier == GlassFocusShellView.workCapsuleHeightIdentifier }
        }
        let ownHeightsBefore = work.constraints.filter { $0.isActive && $0.firstAttribute == .height }.count
        for _ in 0..<3 { shell.setWorkCapsule(work) }
        XCTAssertEqual(shellHeights().count, 1, "высота капсулы работы от каркаса задана \(shellHeights().count) раз")
        XCTAssertEqual(work.constraints.filter { $0.isActive && $0.firstAttribute == .height }.count,
                       ownHeightsBefore + 1, "лишние ограничения высоты после повторной установки")
        shell.setWorkCapsule(nil)
        XCTAssertNil(work.superview)
        XCTAssertEqual(shellHeights().count, 0, "высота от каркаса осталась после снятия капсулы")
    }

    func test_focus_leavesDisabledThemeButton() {
        let shell = GlassFocusShellView(tab: .dictation)
        let window = host(shell)
        layout(window, width: 860, dark: false)
        XCTAssertTrue(window.makeFirstResponder(shell.themeButton))
        shell.themeButton.isEnabled = false
        XCTAssertFalse(window.firstResponder === shell.themeButton, "фокус остался на отключённой кнопке темы")
        window.close()
    }

    func test_focus_leavesHiddenThemeButton() {
        let shell = GlassFocusShellView(tab: .dictation)
        let window = host(shell)
        layout(window, width: 860, dark: false)
        XCTAssertTrue(window.makeFirstResponder(shell.themeButton))
        shell.setWorkCapsule(GlassFocusStatusView(status: GlassFocusStatus(.recording, "01:12")))
        layout(window, width: 640, dark: false)
        XCTAssertTrue(shell.themeButton.isHidden)
        XCTAssertFalse(window.firstResponder === shell.themeButton, "фокус остался на скрытой кнопке темы")
        window.close()
    }
}
