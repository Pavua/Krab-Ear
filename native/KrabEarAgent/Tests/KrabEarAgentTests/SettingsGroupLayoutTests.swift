import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 5a: настройки «Диктовки» разложены по группам владельца в обоих вариантах дизайна.
/// Инвариант — ни одна секция не потеряна: 31 sectionId Gemini; в Claude Design все
/// они достижимы (своей CD-версией или переносом Gemini-view) плюс три CD-only.
@MainActor
final class SettingsGroupLayoutTests: XCTestCase {

    /// Эталонный инвентарь Gemini-варианта (до PR 5a секции шли одним списком).
    static let geminiInventory: Set<String> = [
        "dictation_recording", "dictation_hotkeys", "dictation_system_settings",
        "dictation_audio_pipeline", "dictation_profile_audio", "dictation_stt_engines",
        "stt_model_memory", "all_settings_table", "dictation_calibration", "recommended_setup",
        "dictation_stt_vocabulary", "dictation_config_presets", "dictation_summary_profiles",
        "recording_scheduler", "webhook_manager", "dictation_voice_commands",
        "call_observer_settings", "dictation_text_snippets", "dictation_phonetic_vocab",
        "output_templates", "history_retention_settings", "history_security_settings",
        "privacy_dashboard", "dictation_llm", "cloud_rewriter", "settings_voice_assistant",
        "settings_selection_translate", "settings_quick_presets", "settings_quick_capture",
        "dictation_diagnostics", "dictation_clipboard",
    ]

    /// Секции, которые есть только в Claude Design (своих Gemini-пар нет).
    static let claudeDesignOnly: Set<String> = ["cd_translation", "cd_call_automation", "cd_interface"]

    private var savedVariant: Any?

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        savedVariant = UserDefaults.standard.object(forKey: UserDefaults.krabUseClaudeDesignKey)
    }

    override func tearDown() {
        if let savedVariant {
            UserDefaults.standard.set(savedVariant, forKey: UserDefaults.krabUseClaudeDesignKey)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaults.krabUseClaudeDesignKey)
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

    /// Содержимое активного стека: (заголовок группы | sectionId) по порядку.
    private enum Entry: Equatable { case header(String), section(String), other }

    private func entries(of stack: NSStackView) -> [Entry] {
        stack.arrangedSubviews.map { view in
            if let section = view as? CollapsibleSectionView { return .section(section.sectionId) }
            if let id = view.identifier?.rawValue, id.hasPrefix("settings_group_") { return .header(id) }
            return .other
        }
    }

    private func sectionIds(_ entries: [Entry]) -> [String] {
        entries.compactMap { if case .section(let id) = $0 { return id } else { return nil } }
    }

    // MARK: - Таблица групп (чистые данные)

    func test_geminiTable_coversExactly31Sections_eachOnce() {
        let ids = SettingsGroupLayout.gemini.flatMap { $0.sectionIds }
        XCTAssertEqual(ids.count, 31)
        XCTAssertEqual(Set(ids), Self.geminiInventory)
    }

    func test_claudeDesignTable_reachesAllGeminiSections_plusCDOnly() {
        let ids = SettingsGroupLayout.claudeDesign.flatMap { $0.sectionIds }
        XCTAssertEqual(ids.count, Set(ids).count, "дубликат sectionId в таблице CD")
        XCTAssertEqual(ids.count, 34)
        let mapped = Set(ids.compactMap { SettingsGroupLayout.claudeDesignToGemini[$0] })
        XCTAssertEqual(mapped, Self.geminiInventory, "в Claude Design недостижима часть настроек")
        let unmapped = Set(ids.filter { SettingsGroupLayout.claudeDesignToGemini[$0] == nil })
        XCTAssertEqual(unmapped, Self.claudeDesignOnly)
    }

    func test_bothTables_useAllSevenGroups_inSameOrder() {
        XCTAssertEqual(SettingsGroupLayout.gemini.map { $0.group }, SettingsGroup.allCases)
        XCTAssertEqual(SettingsGroupLayout.claudeDesign.map { $0.group }, SettingsGroup.allCases)
    }

    func test_plan_followsTableOrder_andKeepsUnknownSections() {
        let input: [String?] = ["dictation_clipboard", "mystery", nil, "dictation_recording", "dictation_llm"]
        let plan = SettingsGroupLayout.plan(sectionIds: input, variant: .gemini)
        XCTAssertEqual(plan.groups.map { $0.group }, [.dictation, .textAndAI, .developer])
        XCTAssertEqual(plan.groups.map { $0.indices }, [[3], [4], [0]])
        XCTAssertEqual(plan.unknown, [1, 2], "секции вне таблицы не должны теряться")
    }

    // MARK: - Живая раскладка в контроллере

    private func assertGroupedInventory(claudeDesign: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let controller = makeController(claudeDesign: claudeDesign)
        let list = entries(of: controller.activeSettingsStack)
        let ids = sectionIds(list)
        XCTAssertEqual(ids.count, Set(ids).count, "секция попала в стек дважды", file: file, line: line)
        XCTAssertFalse(list.contains(.other), "в стеке есть view вне групп: \(list)", file: file, line: line)

        let headers = list.compactMap { entry -> String? in
            if case .header(let id) = entry { return id } else { return nil }
        }
        XCTAssertEqual(headers, SettingsGroup.allCases.map { $0.headerIdentifier }, file: file, line: line)

        // Каждая секция стоит под заголовком своей группы.
        let table = SettingsGroupLayout.table(for: claudeDesign ? .claudeDesign : .gemini)
        var expectedGroup: [String: String] = [:]
        for entry in table { for id in entry.sectionIds { expectedGroup[id] = entry.group.headerIdentifier } }
        var current: String?
        for entry in list {
            switch entry {
            case .header(let id): current = id
            case .section(let id):
                XCTAssertEqual(current, expectedGroup[id], "\(id) не в своей группе", file: file, line: line)
            case .other: break
            }
        }

        if claudeDesign {
            XCTAssertEqual(ids.count, 34, file: file, line: line)
            let reached = Set(ids.compactMap { SettingsGroupLayout.claudeDesignToGemini[$0] })
            XCTAssertEqual(reached, Self.geminiInventory, "Claude Design: недостижимы \(Self.geminiInventory.subtracting(reached))",
                           file: file, line: line)
        } else {
            XCTAssertEqual(Set(ids), Self.geminiInventory, file: file, line: line)
            XCTAssertEqual(ids.count, 31, file: file, line: line)
        }
    }

    func test_gemini_all31Sections_groupedUnderOwnHeaders() {
        assertGroupedInventory(claudeDesign: false)
    }

    func test_claudeDesign_allSectionsReachable_includingDiagnostics() {
        assertGroupedInventory(claudeDesign: true)
    }

    // MARK: - Содержимое CD-секций после раскладки (ревью F01)

    private func section(_ id: String, in controller: HistoryPanelController) throws -> CollapsibleSectionView {
        try XCTUnwrap(
            controller.activeSettingsStack.arrangedSubviews
                .compactMap { $0 as? CollapsibleSectionView }
                .first { $0.sectionId == id },
            "секции \(id) нет в активном стеке"
        )
    }

    private func subtreeContains(_ root: NSView, _ target: NSView) -> Bool {
        if root === target { return true }
        return root.subviews.contains { subtreeContains($0, target) }
    }

    /// Пустая секция с верным sectionId проходила бы инвентарь: проверяем, что у
    /// каждой есть содержимое, а у карточек внутри — свои строки.
    func test_claudeDesign_everySectionHasContent() {
        let controller = makeController(claudeDesign: true)
        let sections = controller.activeSettingsStack.arrangedSubviews.compactMap { $0 as? CollapsibleSectionView }
        XCTAssertEqual(sections.count, 34)
        for section in sections {
            let content = section.contentStackView.arrangedSubviews
            XCTAssertFalse(content.isEmpty, "\(section.sectionId): секция пустая")
            for child in content {
                let rows: [NSView]?
                if let card = child as? CDSettingsCardView {
                    rows = card.contentStackView.arrangedSubviews
                } else if let card = child as? ThemeCardView {
                    rows = card.contentStackView.arrangedSubviews
                } else {
                    rows = nil
                }
                if let rows {
                    XCTAssertFalse(rows.isEmpty, "\(section.sectionId): пустая карточка")
                }
            }
        }
    }

    /// Перенесённые из общей части контролы — те же экземпляры, что строит
    /// Gemini-сборка (свойства контроллера), лежат в своей CD-секции и
    /// сохранили target/action.
    func test_claudeDesign_keyPortedControls_areSameInstancesAndWired() throws {
        let controller = makeController(claudeDesign: true)
        let cases: [(control: NSControl, sectionId: String, name: String)] = [
            (controller.hotkeySelector, "cd_hotkeys", "клавиша записи"),
            (controller.qualitySelector, "cd_dictation_audio_pipeline", "качество распознавания"),
            (controller.vaEngineSelector, "cd_settings_voice_assistant", "движок голосового ассистента"),
            (controller.diagnosticsButton, "dictation_diagnostics", "кнопка «Диагностика»"),
        ]
        for item in cases {
            let section = try section(item.sectionId, in: controller)
            XCTAssertTrue(subtreeContains(section, item.control), "\(item.name) не в секции \(item.sectionId)")
            XCTAssertTrue(item.control.target === controller, "\(item.name): target не контроллер")
            XCTAssertNotNil(item.control.action, "\(item.name): action nil")
        }
    }

    /// Тоггл шифрования истории — свой экземпляр CD-секции безопасности (не
    /// перенос), поэтому проверяем только проводку. Тоггл режима приватности
    /// строится асинхронно по ответу бэкенда и офлайн не появляется.
    func test_claudeDesign_securityEncryptionToggle_isWired() throws {
        let controller = makeController(claudeDesign: true)
        let section = try section("cd_history_security", in: controller)
        var buttons: [NSButton] = []
        func collect(_ view: NSView) {
            if let button = view as? NSButton, button.action != nil { buttons.append(button) }
            view.subviews.forEach(collect)
        }
        collect(section.contentStackView)
        let toggle = try XCTUnwrap(
            buttons.first { $0.action == #selector(HistoryPanelController.onEncryptionToggleChangedCD) },
            "в CD-секции безопасности нет тоггла шифрования"
        )
        XCTAssertTrue(toggle.target === controller)
    }

    func test_groupHeader_isLargeAndNotUppercased() throws {
        let controller = makeController(claudeDesign: false)
        let header = try XCTUnwrap(controller.activeSettingsStack.arrangedSubviews.first {
            $0.identifier?.rawValue == SettingsGroup.privacy.headerIdentifier
        })
        let label = try XCTUnwrap(header.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, "Безопасность и приватность")
        XCTAssertGreaterThanOrEqual(label.font?.pointSize ?? 0, 17)
    }

    // MARK: - Ширины 640 / 860 / 1280 и офлайн-PNG

    /// Раскладывает раздел «Настройки» (PR 5b) на заданной ширине и показывает группу;
    /// при `KRAB_EAR_SNAPSHOT_DIR` сохраняет PNG раздела (офлайн, без запуска приложения).
    private func layoutSettings(_ controller: HistoryPanelController, width: CGFloat, dark: Bool,
                                group: SettingsGroup, snapshotName: String) throws -> NSWindow {
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        controller.selectPanelTab(.settings)
        controller.settingsTabView.select(group)
        window.setContentSize(NSSize(width: width, height: 820))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        if let dir = ProcessInfo.processInfo.environment["KRAB_EAR_SNAPSHOT_DIR"], !dir.isEmpty {
            let view: NSView = controller.settingsTabView
            // nil здесь — тихий проход без PNG; падаем явно (ревью F04).
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds),
                                    "\(snapshotName): не удалось создать bitmap раздела")
            // Раздел прозрачный, а cacheDisplay подкладывает белый: сначала заливаем
            // фон окна в оформлении раздела, потом рисуем раздел поверх без своей подложки.
            // Иначе в тёмной теме белый текст на белом PNG не виден.
            let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                NSRect(origin: .zero, size: rep.size).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            view.displayIgnoringOpacity(view.bounds, in: ctx)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(snapshotName).png"))
        }
        return window
    }

    /// Каждая группа на каждой ширине: видимые секции тянутся на ширину стека,
    /// стек не схлопывается и не шире окна. Скрытые (чужие группы) не меряем.
    private func assertWidths(claudeDesign: Bool) throws {
        for width: CGFloat in [640, 860, 1280] {
            for dark in [false, true] {
                let controller = makeController(claudeDesign: claudeDesign)
                for group in SettingsGroup.allCases {
                    let name = "settings_\(claudeDesign ? "cd" : "gemini")_\(Int(width))_"
                        + "\(dark ? "dark" : "light")_\(group.rawValue)"
                    let window = try layoutSettings(controller, width: width, dark: dark,
                                                    group: group, snapshotName: name)
                    let stack = controller.activeSettingsStack
                    XCTAssertEqual(window.contentView?.frame.width ?? 0, width, accuracy: 1,
                                   "\(name): окно распёрло по ширине")
                    XCTAssertGreaterThan(stack.frame.width, 300, "\(name): стек настроек схлопнулся")
                    XCTAssertLessThanOrEqual(stack.frame.width, width, "\(name): стек шире окна")
                    let visible = stack.arrangedSubviews.filter { !$0.isHidden }
                    XCTAssertFalse(visible.isEmpty, "\(name): группа пустая")
                    for child in visible {
                        XCTAssertEqual(child.frame.width, stack.frame.width, accuracy: 1,
                                       "\(name): \(child) не тянется на ширину стека")
                    }
                }
            }
        }
    }

    func test_gemini_layoutAt640_860_1280_lightAndDark() throws {
        try assertWidths(claudeDesign: false)
    }

    func test_claudeDesign_layoutAt640_860_1280_lightAndDark() throws {
        try assertWidths(claudeDesign: true)
    }
}
