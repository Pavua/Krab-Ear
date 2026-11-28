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

    /// Раскладывает вкладку «Диктовка» на заданной ширине; при `KRAB_EAR_SNAPSHOT_DIR`
    /// сохраняет PNG стека настроек (офлайн, без запуска приложения).
    private func layoutDictation(_ controller: HistoryPanelController, width: CGFloat,
                                 dark: Bool, snapshotName: String) throws -> NSWindow {
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        controller.selectPanelTab(.dictation)
        window.setContentSize(NSSize(width: width, height: 820))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        if let dir = ProcessInfo.processInfo.environment["KRAB_EAR_SNAPSHOT_DIR"], !dir.isEmpty {
            let stack = controller.activeSettingsStack
            if let rep = stack.bitmapImageRepForCachingDisplay(in: stack.bounds) {
                // Стек прозрачный, а cacheDisplay подкладывает белый: сначала заливаем
                // фон окна в оформлении стека, потом рисуем стек поверх без своей подложки.
                // Иначе в тёмной теме белый текст на белом PNG не виден.
                let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                stack.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    NSRect(origin: .zero, size: rep.size).fill()
                }
                NSGraphicsContext.restoreGraphicsState()
                stack.displayIgnoringOpacity(stack.bounds, in: ctx)
                let canvas = rep
                let data = try XCTUnwrap(canvas.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(snapshotName).png"))
            }
        }
        return window
    }

    private func assertWidths(claudeDesign: Bool) throws {
        for width: CGFloat in [640, 860, 1280] {
            for dark in [false, true] {
                let controller = makeController(claudeDesign: claudeDesign)
                let name = "settings_\(claudeDesign ? "cd" : "gemini")_\(Int(width))_\(dark ? "dark" : "light")"
                let window = try layoutDictation(controller, width: width, dark: dark, snapshotName: name)
                let stack = controller.activeSettingsStack
                XCTAssertEqual(window.contentView?.frame.width ?? 0, width, accuracy: 1,
                               "\(name): окно распёрло по ширине")
                XCTAssertGreaterThan(stack.frame.width, 300, "\(name): стек настроек схлопнулся")
                XCTAssertLessThanOrEqual(stack.frame.width, width, "\(name): стек шире окна")
                for child in stack.arrangedSubviews {
                    XCTAssertEqual(child.frame.width, stack.frame.width, accuracy: 1,
                                   "\(name): \(child) не тянется на ширину стека")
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
