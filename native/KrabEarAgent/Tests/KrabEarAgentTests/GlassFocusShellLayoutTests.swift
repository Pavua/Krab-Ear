/*
 GlassFocusShellLayoutTests — каркас «Стекло + Фокус», шаг G2a (спека экранов §0 «Проверки,
 обязательные в каждом PR экрана», §1).

 Каркас собирается в окне без показа на экране (нет makeKeyAndOrderFront, нет активации),
 без IPC, микрофона и сети. Проверяется:
   - 640 / 860 / 1280 × светлая / тёмная × scale 1.0 / 1.15: ничего не шире каркаса, видимые
     контролы не схлопнуты, подписи не обрезаны, высоты 44 / 58 / 46; повтор после отрисовки;
   - узкий вид: «⌘K» без слова, два действия, кнопка темы уходит при капсуле работы;
   - без действий капсулы управления нет, сцена до нижнего поля;
   - нет конфликтов констрейнтов (stderr AppKit и issue XCTest);
   - доступность: подписи контролов, слово статуса, объявление один раз;
   - правило цвета 1 в меню разделов, галочка у текущего, закреплённые цифры ⌘N;
   - кольцо фокуса: сплошное accentText(mood), 2 pt, отступ 2 pt;
   - связи: меню, тема, «Все действия», действия капсулы зовут свои замыкания.
 KRAB_EAR_SNAPSHOT_DIR — офлайн-PNG состояний × 640 / 860 × две темы.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

@MainActor
final class GlassFocusShellLayoutTests: XCTestCase {

    private typealias GF = KrabEarTheme.GlassFocus
    private typealias Tab = HistoryPanelController.PanelTab

    private var savedContrast: (() -> Bool)!
    private var savedTransparency: (() -> Bool)!
    private var savedMotion: (() -> Bool)!

    override func setUp() {
        super.setUp()
        savedContrast = KrabEarAccessibility.increaseContrast
        savedTransparency = KrabEarAccessibility.reduceTransparency
        savedMotion = KrabEarAccessibility.reduceMotion
        KrabEarAccessibility.increaseContrast = { false }
        KrabEarAccessibility.reduceTransparency = { false }
        KrabEarAccessibility.reduceMotion = { true }
    }

    /// XCTest сообщает о программной активации конфликтующих констрейнтов отдельным issue,
    /// а не строкой в stderr (урок PanelLiveResizeTests) — собираем и проверяем явно.
    private var conflictIssues: [String] = []

    override func record(_ issue: XCTIssue) {
        if issue.compactDescription.contains("Conflicting constraints") {
            conflictIssues.append(issue.compactDescription)
        }
        super.record(issue)
    }

    override func tearDown() {
        let found = conflictIssues
        conflictIssues = []
        XCTAssertTrue(found.isEmpty, "конфликты констрейнтов (issue XCTest): \(found.prefix(3))")
        KrabEarAccessibility.increaseContrast = savedContrast
        KrabEarAccessibility.reduceTransparency = savedTransparency
        KrabEarAccessibility.reduceMotion = savedMotion
        KrabEarTheme.Typography.scale = 1.0
        super.tearDown()
    }

    // MARK: - Помощники

    private func captureStderr(_ body: () -> Void) -> String {
        let pipe = Pipe()
        let saved = dup(STDERR_FILENO)
        fflush(stderr)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        body()
        fflush(stderr)
        dup2(saved, STDERR_FILENO)
        close(saved)
        pipe.fileHandleForWriting.closeFile()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private struct Variant {
        var workCapsule = false
        var controls = true
        var name: String { (controls ? "controls" : "nocontrols") + (workCapsule ? "_work" : "") }
    }

    /// Каркас с самым длинным названием раздела, статусом «в работе» и полной капсулой.
    private func makeShell(_ variant: Variant = Variant(), mood: GlassFocusMood = .standard)
        -> (GlassFocusShellView, NSWindow) {
        let shell = GlassFocusShellView(tab: .conversation, status: GlassFocusStatus(.working, "Подключаюсь…"),
                                        mood: mood)
        if variant.controls {
            shell.setControls(
                primary: GlassFocusControlItem(title: "Остановить", handler: {}),
                actions: [
                    GlassFocusControlItem(title: "Языки", handler: {}),
                    GlassFocusControlItem(title: "Копировать", handler: {}),
                    GlassFocusControlItem(title: "Очистить", handler: {}),
                ])
        }
        if variant.workCapsule {
            let work = GlassFocusStatusView(status: GlassFocusStatus(.recording, "01:12"), mood: mood)
            shell.setWorkCapsule(work)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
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
        return (shell, window)
    }

    private func layout(_ window: NSWindow, width: CGFloat, dark: Bool) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(NSSize(width: width, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants($0) }
    }

    private func isVisible(_ view: NSView, under root: NSView) -> Bool {
        var current: NSView? = view
        while let c = current, c !== root {
            if c.isHidden || c.alphaValue == 0 { return false }
            current = c.superview
        }
        return current === root
    }

    private func frameInShell(_ view: NSView, _ shell: NSView) -> NSRect {
        view.convert(view.bounds, to: shell)
    }

    private func rgb(_ color: NSColor?, _ appearance: NSAppearance) -> [Double] {
        var out: [Double] = []
        appearance.performAsCurrentDrawingAppearance {
            if let c = color?.usingColorSpace(.sRGB) {
                out = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent),
                       Double(c.alphaComponent)]
            }
        }
        return out
    }

    private func rgb(_ cg: CGColor?, _ appearance: NSAppearance) -> [Double] {
        rgb(cg.flatMap { NSColor(cgColor: $0) }, appearance)
    }

    private func assertSameColor(_ a: [Double], _ b: [Double], _ message: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, 4, "цвет не разрешился: \(message)", file: file, line: line)
        XCTAssertEqual(b.count, 4, "цвет не разрешился: \(message)", file: file, line: line)
        guard a.count == 4, b.count == 4 else { return }
        for i in 0..<4 { XCTAssertEqual(a[i], b[i], accuracy: 0.01, message, file: file, line: line) }
    }

    /// Нарушения раскладки на текущей ширине.
    private func inspect(_ shell: GlassFocusShellView, label: String) -> [String] {
        var issues: [String] = []
        let bounds = shell.bounds
        for view in descendants(shell) where isVisible(view, under: shell) {
            let frame = frameInShell(view, shell)
            let name = String(describing: type(of: view))
            if frame.minX < bounds.minX - 0.5 || frame.maxX > bounds.maxX + 0.5
                || frame.minY < bounds.minY - 0.5 || frame.maxY > bounds.maxY + 0.5 {
                issues.append("\(label): \(name) за краем каркаса \(frame) при \(bounds)")
            }
            if view is GlassFocusCapsuleControl || view is GlassFocusStatusView {
                if frame.width < 30 || frame.height < 30 { issues.append("\(label): \(name) схлопнут \(frame)") }
            }
            if let field = view as? NSTextField, !field.stringValue.isEmpty {
                if field.intrinsicContentSize.width > field.frame.width + 1 {
                    issues.append("\(label): обрезано «\(field.stringValue)» \(field.frame.width) < "
                                  + "\(field.intrinsicContentSize.width)")
                }
            }
        }
        return issues
    }

    // MARK: - Раскладка 640 / 860 / 1280 × темы × scale

    func test_layout_widths_themes_scales_noOverflow_noConflicts() {
        var issues: [String] = []
        var conflictLog = ""
        for scale: CGFloat in [1.0, 1.15] {
            KrabEarTheme.Typography.scale = scale
            for variant in [Variant(), Variant(workCapsule: true), Variant(controls: false)] {
                let (shell, window) = makeShell(variant)
                for dark in [false, true] {
                    conflictLog += captureStderr {
                        for width: CGFloat in [640, 860, 1280, 860, 640] {
                            layout(window, width: width, dark: dark)
                            let label = "\(variant.name) @\(Int(width)) \(dark ? "тёмная" : "светлая") x\(scale)"
                            issues += inspect(shell, label: label)
                            issues += checkZones(shell, width: width, variant: variant, label: label)
                            // Отрисовка — часть проверки: после неё раскладка не должна поехать.
                            if let content = window.contentView,
                               let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                                content.cacheDisplay(in: content.bounds, to: rep)
                                content.layoutSubtreeIfNeeded()
                                issues += inspect(shell, label: label + ", после отрисовки")
                            }
                        }
                    }
                }
                window.close()
            }
        }
        let conflicts = conflictLog.components(separatedBy: "Unable to simultaneously satisfy").count - 1
        XCTAssertEqual(conflicts, 0, "конфликты констрейнтов: \(conflictLog.prefix(2000))")
        var seen = Set<String>()
        let unique = issues.filter { seen.insert($0).inserted }
        XCTAssertTrue(unique.isEmpty, "нарушения раскладки (\(unique.count)):\n"
                      + unique.prefix(30).joined(separator: "\n"))
    }

    /// Зоны каркаса по спеке §1.
    private func checkZones(_ shell: GlassFocusShellView, width: CGFloat, variant: Variant, label: String) -> [String] {
        var issues: [String] = []
        let margin = GlassFocusShellView.margin
        let stage = frameInShell(shell.stage, shell)
        if abs(stage.minX - margin) > 0.5 || abs(stage.width - (width - 2 * margin)) > 0.5 {
            issues.append("\(label): сцена не во всю ширину \(stage)")
        }
        let header = frameInShell(shell.sectionButton, shell)
        if abs(header.height - GF.Layout.titleCapsuleHeight) > 0.5 { issues.append("\(label): заголовок \(header.height)") }
        if abs(stage.maxY - (header.minY - GlassFocusShellView.zoneGap)) > 0.5 {
            issues.append("\(label): зазор заголовок—сцена \(header.minY - stage.maxY)")
        }
        for capsule in [shell.statusView, shell.actionsButton] as [NSView] where !capsule.isHidden {
            let frame = frameInShell(capsule, shell)
            if abs(frame.height - GF.Layout.titleCapsuleHeight) > 0.5 { issues.append("\(label): капсула \(frame.height)") }
            if abs(frame.midY - header.midY) > 0.5 { issues.append("\(label): капсулы не на одной линии") }
        }
        let compact = width < GlassFocusShellView.compactWidthThreshold
        if shell.isCompact != compact { issues.append("\(label): узкий вид \(shell.isCompact)") }
        if variant.controls {
            let capsule = frameInShell(shell.controlCapsule, shell)
            if shell.controlCapsule.isHidden { issues.append("\(label): нет капсулы управления") }
            if abs(capsule.height - GF.Layout.controlCapsuleHeight) > 0.5 { issues.append("\(label): капсула \(capsule.height)") }
            if abs(capsule.minY - margin) > 0.5 { issues.append("\(label): капсула не у нижнего поля") }
            if abs(capsule.midX - width / 2) > 0.5 { issues.append("\(label): капсула не по центру") }
            if abs(stage.minY - (capsule.maxY + GlassFocusShellView.zoneGap)) > 0.5 {
                issues.append("\(label): зазор сцена—капсула")
            }
            let buttons = ([shell.primaryControl].compactMap { $0 } + shell.visibleActionControls)
            for button in buttons where abs(button.frame.height - GF.Layout.controlButtonHeight) > 0.5 {
                issues.append("\(label): кнопка капсулы \(button.frame.height)")
            }
            let expected = compact ? GlassFocusShellView.compactControlActions : GlassFocusShellView.maxControlActions
            if shell.visibleActionControls.count != expected {
                issues.append("\(label): действий \(shell.visibleActionControls.count), ждали \(expected)")
            }
        } else {
            if !shell.controlCapsule.isHidden { issues.append("\(label): лишняя капсула управления") }
            if abs(stage.minY - margin) > 0.5 { issues.append("\(label): сцена не до нижнего поля \(stage.minY)") }
        }
        // «Все действия»: на узком окне только «⌘K», подпись для VoiceOver остаётся.
        if shell.actionsButton.titleLabel.isHidden != compact { issues.append("\(label): слово «Все действия»") }
        if shell.actionsButton.captionLabel.isHidden { issues.append("\(label): нет «⌘K»") }
        if shell.actionsButton.accessibilityLabel() != "Все действия" { issues.append("\(label): подпись «Все действия»") }
        // Кнопка темы уходит из заголовка только на узком окне с капсулой работы.
        if shell.themeButton.isHidden != (compact && variant.workCapsule) {
            issues.append("\(label): кнопка темы \(shell.themeButton.isHidden ? "скрыта" : "видна")")
        }
        return issues
    }

    // MARK: - Офлайн-PNG

    func test_snapshots_whenSnapshotDirSet() throws {
        guard let dir = ProcessInfo.processInfo.environment["KRAB_EAR_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("KRAB_EAR_SNAPSHOT_DIR не задан — PNG не пишутся")
        }
        for variant in [Variant(), Variant(workCapsule: true), Variant(controls: false)] {
            let (shell, window) = makeShell(variant)
            for dark in [false, true] {
                for width: CGFloat in [640, 860] {
                    layout(window, width: width, dark: dark)
                    shell.displayIfNeeded()
                    let size = shell.bounds.size
                    let rep = try XCTUnwrap(NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
                    let layer = try XCTUnwrap(shell.layer)
                    layer.render(in: ctx.cgContext)
                    let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    let name = "glassfocus_shell_\(variant.name)_\(Int(width))_\(dark ? "dark" : "light").png"
                    try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
                }
            }
            window.close()
        }
    }

    // MARK: - Доступность

    func test_accessibility_everyControlHasLabel_statusHasWord() {
        let (shell, window) = makeShell(Variant(workCapsule: true))
        layout(window, width: 860, dark: false)
        let controls = descendants(shell).compactMap { $0 as? GlassFocusCapsuleControl }
        XCTAssertGreaterThanOrEqual(controls.count, 7, "меню, тема, «Все действия», главная и три действия")
        for control in controls {
            XCTAssertFalse((control.accessibilityLabel() ?? "").isEmpty, "контрол без подписи: \(control)")
            XCTAssertTrue(control.isAccessibilityElement())
        }
        XCTAssertEqual(shell.sectionButton.accessibilityLabel(), "Раздел: Разговор с AI, открыть меню разделов")
        shell.select(.history)
        XCTAssertEqual(shell.sectionButton.accessibilityLabel(), "Раздел: История, открыть меню разделов")
        XCTAssertEqual(shell.statusView.accessibilityLabel(), "Подключаюсь…")
        XCTAssertEqual(shell.statusView.accessibilityRole(), .staticText)
        window.close()
    }

    func test_themeButton_labelFollowsAppearance() {
        let (shell, window) = makeShell()
        layout(window, width: 860, dark: false)
        XCTAssertEqual(shell.themeButton.accessibilityLabel(), "Включить тёмную тему")
        XCTAssertEqual(shell.themeButton.symbolName, "moon")
        layout(window, width: 860, dark: true)
        XCTAssertEqual(shell.themeButton.accessibilityLabel(), "Включить светлую тему")
        XCTAssertEqual(shell.themeButton.symbolName, "sun.max")
        window.close()
    }

    func test_status_announcesOnlyOnWordChange() {
        let status = GlassFocusStatusView()
        var announced: [String] = []
        status.announcer = { announced.append($0) }
        status.setStatus(GlassFocusStatus(.working, "Распознаю…"))
        status.setStatus(GlassFocusStatus(.working, "Распознаю…"))
        status.setStatus(GlassFocusStatus(.success, "Распознаю…"))
        status.setStatus(GlassFocusStatus(.error, "Ошибка"))
        XCTAssertEqual(announced, ["Распознаю…", "Ошибка"])
        XCTAssertEqual(status.accessibilityLabel(), "Ошибка")
    }

    // MARK: - Статус: знак и цвет

    func test_status_marksAndColors() {
        let cases: [(GlassFocusStatus.Kind, GlassFocusStatusMark)] = [
            (.neutral, .dot), (.working, .dot), (.recording, .bars),
            (.warning, .symbol("exclamationmark.triangle")), (.error, .symbol("xmark.octagon")),
            (.success, .symbol("checkmark")),
        ]
        for (kind, mark) in cases { XCTAssertEqual(kind.mark, mark) }
        for name in ["circle.fill", "exclamationmark.triangle", "xmark.octagon", "checkmark", "chevron.down",
                     "sun.max", "moon"] {
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), "нет SF Symbol \(name)")
        }

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: appearanceName)!
            for mood in GlassFocusMood.allCases {
                let view = GlassFocusStatusView(mood: mood)
                view.appearance = appearance
                let expected: [(GlassFocusStatus.Kind, NSColor, NSColor)] = [
                    (.neutral, GF.textSecondary, GF.textPrimary),
                    (.working, GF.accentText(mood), GF.accentText(mood)),
                    (.recording, GF.accentText(mood), GF.accentText(mood)),
                    (.warning, GF.warning, GF.textPrimary),
                    (.error, GF.danger, GF.textPrimary),
                    (.success, GF.success, GF.textPrimary),
                ]
                for (kind, markColor, textColor) in expected {
                    view.setStatus(GlassFocusStatus(kind, "Слово"))
                    let name = "\(kind) · \(mood.rawValue) · \(appearanceName.rawValue)"
                    assertSameColor(rgb(view.label.textColor, appearance), rgb(textColor, appearance), "слово, \(name)")
                    if kind == .recording {
                        XCTAssertTrue(view.symbolView.isHidden, name)
                        XCTAssertEqual(view.barViews.filter { !$0.isHidden }.count, 3, name)
                        view.viewDidChangeEffectiveAppearance()
                        for bar in view.barViews {
                            assertSameColor(rgb(bar.layer?.backgroundColor, appearance), rgb(markColor, appearance),
                                            "столбики, \(name)")
                        }
                    } else {
                        XCTAssertFalse(view.symbolView.isHidden, name)
                        XCTAssertNotNil(view.symbolView.image, name)
                        XCTAssertTrue(view.barViews.allSatisfy(\.isHidden), name)
                        assertSameColor(rgb(view.symbolView.contentTintColor, appearance), rgb(markColor, appearance),
                                        "знак, \(name)")
                    }
                }
            }
        }
    }

    // MARK: - Меню разделов

    func test_sectionMenu_rows_currentCheckmark_shortcuts() {
        let shell = GlassFocusShellView(tab: .history)
        let menu = shell.makeSectionMenu()
        XCTAssertEqual(menu.nsMenu.items.count, Tab.ordered.count)
        XCTAssertEqual(menu.rows.map(\.tab), Tab.ordered)
        XCTAssertEqual(menu.rows.map { $0.shortcutLabel.stringValue },
                       ["⌘1", "⌘2", "⌘3", "⌘4", "⌘5", "⌘6", "⌘7", "⌘8"])
        let semibold = NSFont.systemFont(ofSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .semibold)
        for row in menu.rows {
            XCTAssertEqual(row.frame.size, NSSize(width: 250, height: 38))
            XCTAssertEqual(row.isCurrent, row.tab == .history)
            XCTAssertEqual(row.checkView.alphaValue, row.isCurrent ? 1 : 0)
            XCTAssertEqual(row.titleLabel.font, row.isCurrent ? semibold : KrabEarTheme.Typography.bodyLarge)
            XCTAssertEqual(row.isAccessibilitySelected(), row.isCurrent)
            XCTAssertFalse((row.accessibilityLabel() ?? "").isEmpty)
        }
        XCTAssertGreaterThanOrEqual(menu.nsMenu.minimumWidth, 250)
    }

    /// Спека G6 §3: цифра закреплена за разделом и в неполном наборе (⌘1, ⌘3, ⌘8).
    func test_sectionMenu_subset_keepsFixedDigits() {
        let shell = GlassFocusShellView(tab: .dictation)
        shell.visibleTabs = [.dictation, .history, .settings]
        let menu = shell.makeSectionMenu()
        XCTAssertEqual(menu.rows.map { $0.shortcutLabel.stringValue }, ["⌘1", "⌘3", "⌘8"])
    }

    /// Правило цвета 1: в строке под курсором и в текущей текст не акцентный; выбор — подсветка
    /// `hoverHighlight` и галочка.
    func test_sectionMenu_rule1_highlightedAndCurrentRowsKeepPlainText() {
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: appearanceName)!
            for mood in GlassFocusMood.allCases {
                let menu = GlassFocusSectionMenu(tabs: Tab.ordered, current: .history, mood: mood)
                let current = menu.rows[2]
                let other = menu.rows[0]
                for row in menu.rows { row.appearance = appearance; row.viewDidChangeEffectiveAppearance() }
                menu.menu(menu.nsMenu, willHighlight: menu.nsMenu.items[0])
                XCTAssertTrue(other.isHighlighted)
                XCTAssertFalse(other.highlightView.isHidden)
                XCTAssertFalse(current.isHighlighted)
                for row in [current, other] {
                    let name = "\(row.tab.rawValue) · \(mood.rawValue) · \(appearanceName.rawValue)"
                    let text = rgb(row.titleLabel.textColor, appearance)
                    assertSameColor(text, rgb(GF.textPrimary, appearance), "текст строки, \(name)")
                    XCTAssertNotEqual(text, rgb(GF.accentText(mood), appearance), "акцентный текст, \(name)")
                }
                assertSameColor(rgb(other.highlightView.layer?.backgroundColor, appearance),
                                rgb(GF.hoverHighlight, appearance), "подсветка")
                assertSameColor(rgb(current.checkView.contentTintColor, appearance),
                                rgb(GF.accentText(mood), appearance), "галочка")
                menu.menuDidClose(menu.nsMenu)
                XCTAssertTrue(menu.rows.allSatisfy { !$0.isHighlighted })
            }
        }
    }

    // MARK: - Связи

    func test_bindings_menuThemeActionsControls() {
        let shell = GlassFocusShellView(tab: .dictation)
        var selected: [Tab] = []
        var themeToggles = 0
        var allActions = 0
        var pressed: [String] = []
        shell.onSelectTab = { selected.append($0) }
        shell.onToggleTheme = { themeToggles += 1 }
        shell.onShowAllActions = { allActions += 1 }
        shell.setControls(primary: GlassFocusControlItem(title: "Записать", handler: { pressed.append("Записать") }),
                          actions: [GlassFocusControlItem(title: "Вставить", handler: { pressed.append("Вставить") })])

        // Программный выбор замыкание не зовёт.
        shell.select(.archive)
        XCTAssertEqual(selected, [])
        XCTAssertEqual(shell.currentTab, .archive)

        let menu = shell.makeSectionMenu()
        let item = menu.nsMenu.items[2]
        menu.selectItem(item)
        XCTAssertEqual(selected, [.history])
        XCTAssertEqual(shell.currentTab, .history)
        XCTAssertEqual(shell.sectionButton.titleLabel.stringValue, "История")

        XCTAssertTrue(shell.themeButton.accessibilityPerformPress())
        XCTAssertTrue(shell.actionsButton.accessibilityPerformPress())
        XCTAssertTrue(shell.primaryControl?.accessibilityPerformPress() ?? false)
        XCTAssertTrue(shell.actionControls.first?.accessibilityPerformPress() ?? false)
        XCTAssertEqual(themeToggles, 1)
        XCTAssertEqual(allActions, 1)
        XCTAssertEqual(pressed, ["Записать", "Вставить"])

        // Больше трёх действий капсула не показывает.
        shell.setControls(primary: nil, actions: (1...5).map { n in GlassFocusControlItem(title: "Д\(n)", handler: {}) })
        XCTAssertEqual(shell.actionControls.count, GlassFocusShellView.maxControlActions)
        shell.setControls(primary: nil, actions: [])
        XCTAssertFalse(shell.hasControls)
        XCTAssertTrue(shell.controlCapsule.isHidden)
    }

    func test_disabledControl_doesNotPress() {
        var pressed = 0
        let button = GlassFocusCapsuleButton(title: "Записать", style: .primary, mood: .standard,
                                             height: GF.Layout.controlButtonHeight)
        button.onPress = { pressed += 1 }
        button.isEnabled = false
        XCTAssertFalse(button.accessibilityPerformPress())
        XCTAssertFalse(button.acceptsFirstResponder)
        XCTAssertEqual(pressed, 0)
    }

    // MARK: - Кольцо фокуса и главная кнопка

    func test_focusRing_solidAccent_2pt_offset2() {
        for mood in GlassFocusMood.allCases {
            let (shell, window) = makeShell(mood: mood)
            for dark in [false, true] {
                layout(window, width: 860, dark: dark)
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
                let controls: [GlassFocusCapsuleControl] = [shell.sectionButton, shell.themeButton, shell.actionsButton]
                    + [shell.primaryControl].compactMap { $0 } + shell.actionControls
                for control in controls {
                    XCTAssertTrue(control.ringLayer.isHidden, "кольцо до фокуса")
                    XCTAssertTrue(window.makeFirstResponder(control), "\(control) не принял фокус")
                    XCTAssertTrue(control.isFocusRingVisible)
                    XCTAssertFalse(control.ringLayer.isHidden)
                    XCTAssertEqual(control.ringLayer.borderWidth, 2, accuracy: 0.001)
                    let expected = control.bounds.insetBy(dx: -4, dy: -4)
                    XCTAssertEqual(control.ringLayer.frame.width, expected.width, accuracy: 0.5)
                    XCTAssertEqual(control.ringLayer.frame.height, expected.height, accuracy: 0.5)
                    XCTAssertEqual(control.ringLayer.frame.minX, -4, accuracy: 0.5)
                    assertSameColor(rgb(control.ringLayer.borderColor, appearance),
                                    rgb(GF.accentText(mood), appearance), "кольцо, \(mood.rawValue)")
                    XCTAssertTrue(window.makeFirstResponder(nil))
                    XCTAssertTrue(control.ringLayer.isHidden, "кольцо после ухода фокуса")
                }
            }
            window.close()
        }
    }

    func test_primaryButton_usesMoodButtonTokens() {
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: appearanceName)!
            for mood in GlassFocusMood.allCases {
                let button = GlassFocusCapsuleButton(title: "Записать", style: .primary, mood: mood,
                                                     height: GF.Layout.controlButtonHeight)
                button.appearance = appearance
                button.viewDidChangeEffectiveAppearance()
                assertSameColor(rgb(button.titleLabel.textColor, appearance),
                                rgb(GF.primaryButtonText(mood), appearance), "подпись главной кнопки")
                let fill = button.subviews.compactMap { $0.layer?.backgroundColor }
                    .map { rgb($0, appearance) }
                    .contains { $0.count == 4 && $0[3] > 0.99 }
                XCTAssertTrue(fill, "у главной кнопки нет сплошной заливки, \(mood.rawValue)")
            }
        }
    }
}
