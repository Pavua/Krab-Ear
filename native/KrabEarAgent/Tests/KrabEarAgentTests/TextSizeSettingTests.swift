import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 5c: «Размер текста» — валидация на чтении, присваивание `Typography.scale`
/// только на главном потоке, контрол с честной подписью в обоих вариантах дизайна,
/// выбор сохраняется и пересобирает панель без перезапуска окна.
@MainActor
final class TextSizeSettingTests: XCTestCase {

    private let systemSectionIds = ["dictation_system_settings", "cd_settings_system"]
    private var saved: [String: Any] = [:]

    private var touchedKeys: [String] {
        [UserDefaults.krabTextSizeKey, UserDefaults.krabUseClaudeDesignKey, SettingsTabView.selectedGroupDefaultsKey]
            + systemSectionIds.map { "CollapsibleSection_\($0)" }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        QuietTestUI.install(in: self)
        for key in touchedKeys {
            if let value = UserDefaults.standard.object(forKey: key) { saved[key] = value }
        }
        UserDefaults.standard.removeObject(forKey: UserDefaults.krabTextSizeKey)
        MainActor.assumeIsolated { KrabEarTheme.Typography.applyTextSize(.normal) }
    }

    override func tearDown() {
        for key in touchedKeys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        MainActor.assumeIsolated { KrabEarTheme.Typography.applyTextSize(.normal) }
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

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    /// Освобождаем main actor для отложенной пересборки, пока UI не применит размер.
    private func waitUntil(_ message: String, timeout: TimeInterval = 5,
                           file: StaticString = #filePath, line: UInt = #line,
                           condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    // MARK: - Навигатор «Настроек» при крупном тексте

    /// Ревью 2: при «Очень крупном» каждая строка бокового списка вмещает свой
    /// заголовок жирным (выбранное состояние) без многоточия — в обоих вариантах.
    func test_extraLarge_sideListRows_fitBoldTitles_bothVariants() throws {
        UserDefaults.standard.set(TextSizeLevel.extraLarge.rawValue, forKey: UserDefaults.krabTextSizeKey)
        for cd in [false, true] {
            let controller = makeController(claudeDesign: cd)
            let window = try XCTUnwrap(controller.window)
            controller.selectPanelTab(.settings)
            window.setContentSize(NSSize(width: 1280, height: 820))
            let view = controller.settingsTabView
            XCTAssertEqual(view.mode, .side)
            for row in view.rows {
                view.select(row.group)
                window.contentView?.layoutSubtreeIfNeeded()
                XCTAssertTrue(row.isTitleBold, "cd=\(cd) «\(row.group.title)»")
                // bodyLarge 15 × 1.15 → 17 pt (округление токена).
                XCTAssertEqual(row.titleFontSize, 17, accuracy: 0.01, "cd=\(cd): шрифт строки не вырос до extra_large")
                XCTAssertFalse(row.isTitleCompressed, "cd=\(cd): «\(row.group.title)» обрезан в боковом списке")
                XCTAssertLessThanOrEqual(row.frame.maxX, view.sideList.frame.width + 0.5, "cd=\(cd)")
            }
        }
    }

    // MARK: - Панель Voice Gateway

    /// Ревью 2: карточка VG — хранимое свойство контроллера; после смены уровня её
    /// поля, подписи и итог проверки берут новый множитель без перезапуска.
    func test_voiceGatewayCard_followsTextSize_withoutRelaunch() {
        let controller = makeController(claudeDesign: false)
        let card = controller.voiceGatewayConnectionView
        let check = VoiceGatewayCheck.evaluate(healthStatus: 200, healthError: nil, authStatus: 200,
                                               keyProvided: true, authStatusWithoutKey: 200)
        card.apply(check: check, hasDetails: false)
        XCTAssertEqual(card.bodyFontSize, 15)
        XCTAssertEqual(card.captionFontSize, 13)
        XCTAssertEqual(card.captionTitleFontSizes, [13, 13])
        XCTAssertEqual(card.resultFontSize, 15)

        UserDefaults.standard.set(TextSizeLevel.extraLarge.rawValue, forKey: UserDefaults.krabTextSizeKey)
        controller.applyVisualTheme()
        XCTAssertEqual(card.bodyFontSize, 17, "поля VG не выросли")
        XCTAssertEqual(card.captionFontSize, 15, "статус ключа VG не вырос")
        XCTAssertEqual(card.captionTitleFontSizes, [15, 15], "подписи VG не выросли")
        XCTAssertEqual(card.resultFontSize, 17, "итог проверки VG не вырос")
    }

    // MARK: - «История» при пересборке темы

    /// Ревью 2: пересборка темы/варианта (applyVisualTheme) не сбрасывает выделение
    /// и прокрутку «Истории» — ни без смены размера текста, ни со сменой.
    func test_applyVisualTheme_keepsHistorySelectionAndScroll() throws {
        let controller = makeController(claudeDesign: false)
        let window = try XCTUnwrap(controller.window)
        controller.selectPanelTab(.history)
        window.setContentSize(NSSize(width: 860, height: 820))
        controller.items = (0..<300).map { HistoryRowsLayoutTests.item($0, text: "Запись номер \($0) для проверки прокрутки.") }
        controller.tableView.reloadData()
        window.contentView?.layoutSubtreeIfNeeded()

        let table = controller.tableView
        table.selectRowIndexes(IndexSet([120, 121]), byExtendingSelection: false)
        table.scrollRowToVisible(150)
        window.contentView?.layoutSubtreeIfNeeded()
        let clip = controller.scrollView.contentView
        let firstVisible = table.rows(in: clip.bounds).location
        XCTAssertGreaterThan(firstVisible, 50, "предусловие: таблица прокручена")

        controller.applyVisualTheme()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.selectedRowIndexes, IndexSet([120, 121]), "выделение сброшено той же темой")
        XCTAssertEqual(table.rows(in: clip.bounds).location, firstVisible, "прокрутка сброшена той же темой")

        let heightBefore = table.rect(ofRow: 120).height
        UserDefaults.standard.set(TextSizeLevel.extraLarge.rawValue, forKey: UserDefaults.krabTextSizeKey)
        controller.applyVisualTheme()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(table.rect(ofRow: 120).height, heightBefore, "высота строки взята из старого кэша")
        XCTAssertEqual(table.selectedRowIndexes, IndexSet([120, 121]), "выделение сброшено сменой размера")
        XCTAssertEqual(table.rows(in: clip.bounds).location, firstVisible, "первая видимая запись сменилась после смены размера")
    }

    // MARK: - Хранение и валидация

    func test_level_fromStoredValue_unknownOrCorruptFallsBackToNormal() {
        XCTAssertEqual(TextSizeLevel.from(storedValue: nil), .normal)
        XCTAssertEqual(TextSizeLevel.from(storedValue: ""), .normal)
        XCTAssertEqual(TextSizeLevel.from(storedValue: "huge"), .normal)
        XCTAssertEqual(TextSizeLevel.from(storedValue: 1.15), .normal)
        XCTAssertEqual(TextSizeLevel.from(storedValue: "large"), .large)
        XCTAssertEqual(TextSizeLevel.from(storedValue: "extra_large"), .extraLarge)
        XCTAssertEqual(TextSizeLevel.allCases.map(\.scale), [1.0, 1.07, 1.15])
        XCTAssertEqual(TextSizeLevel.allCases.map(\.title), ["Обычный", "Крупный", "Очень крупный"])
    }

    func test_applyTextSize_scalesNewTokensOnly() {
        KrabEarTheme.Typography.applyTextSize(.extraLarge)
        XCTAssertEqual(KrabEarTheme.Typography.bodyLarge.pointSize, 17)   // 15 × 1.15
        XCTAssertEqual(KrabEarTheme.Typography.groupTitle.pointSize, 20)  // 17 × 1.15
        XCTAssertEqual(KrabEarTheme.Typography.body.pointSize, 13, "старые токены не масштабируются")
        KrabEarTheme.Typography.applyTextSize(.normal)
        XCTAssertEqual(KrabEarTheme.Typography.bodyLarge.pointSize, 15)
    }

    /// `Typography.scale` присваивается ровно в одном месте — в @MainActor-хелпере.
    func test_scale_isAssignedOnlyInMainActorHelper() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "не нашли исходники агента")
        let assignment = try NSRegularExpression(pattern: #"(Typography\.)?\bscale\s*=(?!=)"#)
        var hits: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                guard !code.contains("var scale"), !code.contains("let scale") else { continue }
                let range = NSRange(code.startIndex..., in: code)
                guard assignment.firstMatch(in: code, range: range) != nil else { continue }
                // Только присваивания самого токена, а не чужих переменных `scale`.
                let isTypography = code.contains("Typography.scale") || file.lastPathComponent == "TextSizeSetting.swift"
                if isTypography { hits.append("\(file.lastPathComponent):\(number + 1)") }
            }
        }
        XCTAssertEqual(hits.count, 1, "Typography.scale присваивается не в одном месте: \(hits)")
        XCTAssertTrue(hits.first?.hasPrefix("TextSizeSetting.swift") ?? false, "\(hits)")
        let helper = try String(contentsOf: sources.appendingPathComponent("TextSizeSetting.swift"), encoding: .utf8)
        XCTAssertTrue(helper.contains("@MainActor\n    static func applyTextSize"), "хелпер должен быть @MainActor")
    }

    // MARK: - Контрол в панели

    private func assertControlInSystemGroup(claudeDesign: Bool,
                                            file: StaticString = #filePath, line: UInt = #line) throws {
        let controller = makeController(claudeDesign: claudeDesign)
        let window = try XCTUnwrap(controller.window, file: file, line: line)
        window.setContentSize(NSSize(width: 1280, height: 820))
        controller.selectPanelTab(.settings)
        controller.settingsTabView.select(.system)
        let stack = controller.activeSettingsStack
        let section = try XCTUnwrap(
            allSubviews(of: stack).compactMap { $0 as? CollapsibleSectionView }
                .first { systemSectionIds.contains($0.sectionId) },
            "нет секции «Система»", file: file, line: line)
        section.setExpanded(true, animated: false)
        window.contentView?.layoutSubtreeIfNeeded()

        let selector = controller.textSizeSelector
        XCTAssertTrue(selector.isDescendant(of: section), "переключатель не в «Системе»", file: file, line: line)
        XCTAssertFalse(selector.isHiddenOrHasHiddenAncestor, "переключатель скрыт", file: file, line: line)
        XCTAssertEqual(selector.segmentCount, 3, file: file, line: line)
        XCTAssertEqual((0..<selector.segmentCount).map { selector.label(forSegment: $0) },
                       ["Обычный", "Крупный", "Очень крупный"], file: file, line: line)
        XCTAssertEqual(selector.selectedSegment, 0, file: file, line: line)
        XCTAssertTrue(selector.target === controller, file: file, line: line)
        XCTAssertGreaterThanOrEqual(selector.font?.pointSize ?? 0, KrabEarTheme.Typography.minimumPointSize,
                                    file: file, line: line)

        let note = try XCTUnwrap(
            allSubviews(of: section).compactMap { $0 as? NSTextField }
                .first { $0.accessibilityIdentifier() == "text_size_note" },
            "нет честной подписи", file: file, line: line)
        // Честно: растут только места на новых токенах, подписи и переключатели настроек — нет.
        XCTAssertEqual(note.stringValue, TextSizeLevel.honestNote, file: file, line: line)
        for phrase in ["заголовки экранов", "названия вкладок", "«Диктовки»", "«Истории»",
                       "Подписи и переключатели настроек", "пока не меняются"] {
            XCTAssertTrue(note.stringValue.contains(phrase), "нет «\(phrase)»", file: file, line: line)
        }
        XCTAssertFalse(note.isHiddenOrHasHiddenAncestor, file: file, line: line)
        XCTAssertGreaterThanOrEqual(note.font?.pointSize ?? 0, KrabEarTheme.Typography.minimumPointSize,
                                    file: file, line: line)
        // Подпись переносится по словам внутри карточки, а не распирает её и не обрезается.
        XCTAssertLessThanOrEqual(note.frame.width, section.frame.width, file: file, line: line)
        XCTAssertGreaterThan(note.frame.height, (note.font?.pointSize ?? 13) * 1.8,
                             "подпись в одну строку — обрезана", file: file, line: line)
        XCTAssertLessThanOrEqual(window.frame.width, 1280 + 1, "окно распёрло", file: file, line: line)
    }

    func test_gemini_textSizeControl_inSystemGroup_withHonestNote() throws {
        try assertControlInSystemGroup(claudeDesign: false)
    }

    func test_claudeDesign_textSizeControl_inSystemGroup_withHonestNote() throws {
        try assertControlInSystemGroup(claudeDesign: true)
    }

    // MARK: - Выбор применяется

    func test_choosingLevel_persists_appliesScale_andRebuildsPanel() async throws {
        let controller = makeController(claudeDesign: false)
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 1280, height: 820))
        // Невыбранная вкладка NSTabView снята с окна — открываем «Настройки», как владелец.
        controller.selectPanelTab(.settings)
        let selector = controller.textSizeSelector
        XCTAssertTrue(selector.window === window, "переключатель не в окне до выбора")

        selector.selectedSegment = 2
        XCTAssertTrue(selector.sendAction(selector.action, to: selector.target), "action не доставлен")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaults.krabTextSizeKey), "extra_large")
        XCTAssertEqual(KrabEarTheme.Typography.scale, 1.15)
        try await waitUntil("панель не применила очень крупный размер") {
            self.allSubviews(of: controller.activeSettingsStack).contains {
                ($0 as? NSTextField)?.font?.pointSize == 20
            } && controller.panelShell.header.titleFont?.pointSize == 28
                && controller.dictationHero.statusFont?.pointSize == 15
        }

        let groupTitles = allSubviews(of: controller.activeSettingsStack).compactMap { $0 as? NSTextField }
            .filter { $0.font?.pointSize == KrabEarTheme.Typography.groupTitle.pointSize }
        XCTAssertEqual(KrabEarTheme.Typography.groupTitle.pointSize, 20)
        XCTAssertFalse(groupTitles.isEmpty, "панель не пересобрана с новым размером")
        XCTAssertTrue(selector.window === window, "переключатель выпал из окна после пересборки")
        XCTAssertEqual(selector.selectedSegment, 2)
        // Шапка и карточка «Диктовки» не пересобираются — их шрифты обновлены явно.
        XCTAssertEqual(controller.panelShell.header.titleFont?.pointSize, 28)  // 24 × 1.15
        XCTAssertEqual(controller.dictationHero.statusFont?.pointSize, 15)     // 13 × 1.15

        selector.selectedSegment = 0
        XCTAssertTrue(selector.sendAction(selector.action, to: selector.target))
        try await waitUntil("панель не вернулась к обычному размеру") {
            !self.allSubviews(of: controller.activeSettingsStack).contains {
                ($0 as? NSTextField)?.font?.pointSize == 20
            } && controller.panelShell.header.titleFont?.pointSize == 24
                && controller.dictationHero.statusFont?.pointSize == 13
        }
        XCTAssertEqual(KrabEarTheme.Typography.scale, 1.0)
        let bigTitles = allSubviews(of: controller.activeSettingsStack).compactMap { $0 as? NSTextField }
            .filter { $0.font?.pointSize == 20 }
        XCTAssertTrue(bigTitles.isEmpty, "после возврата остались крупные заголовки")
        XCTAssertEqual(controller.panelShell.header.titleFont?.pointSize, 24)
        XCTAssertEqual(controller.dictationHero.statusFont?.pointSize, 13)
    }

    // MARK: - Холодный старт

    /// Сохранён «Очень крупный»: первое же окно строится с 1.15 без нажатия на контрол.
    /// Шапка и карточка «Диктовки» — хранимые свойства контроллера, они строятся ДО его
    /// applyVisualTheme(), поэтому запуск применяет уровень раньше (как main.swift).
    func test_coldStart_storedExtraLarge_firstWindowUsesScale() throws {
        UserDefaults.standard.set("extra_large", forKey: UserDefaults.krabTextSizeKey)
        XCTAssertEqual(KrabEarTheme.Typography.scale, 1.0)
        KrabEarTheme.Typography.applyStoredTextSize()
        let controller = makeController(claudeDesign: false)
        XCTAssertEqual(KrabEarTheme.Typography.scale, 1.15)
        XCTAssertEqual(controller.panelShell.header.titleFont?.pointSize, 28)
        XCTAssertEqual(controller.dictationHero.statusFont?.pointSize, 15)
        XCTAssertEqual(controller.textSizeSelector.selectedSegment, 2)
    }

    /// main.swift применяет сохранённый уровень ДО создания панели.
    func test_main_appliesStoredTextSize_beforeCreatingPanel() throws {
        let main = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent/main.swift")
        let text = try String(contentsOf: main, encoding: .utf8)
        let apply = try XCTUnwrap(text.range(of: "KrabEarTheme.Typography.applyStoredTextSize()"),
                                  "main.swift не применяет сохранённый размер")
        let create = try XCTUnwrap(text.range(of: "historyPanel = HistoryPanelController("))
        XCTAssertLessThan(apply.lowerBound, create.lowerBound, "размер применяется после создания панели")
    }

    func test_rebuild_readsStoredLevel_andCorruptValueGivesNormal() throws {
        let controller = makeController(claudeDesign: false)
        UserDefaults.standard.set("large", forKey: UserDefaults.krabTextSizeKey)
        controller.applyVisualTheme()
        XCTAssertEqual(KrabEarTheme.Typography.scale, 1.07)
        XCTAssertEqual(controller.textSizeSelector.selectedSegment, 1)

        UserDefaults.standard.set("gigantic", forKey: UserDefaults.krabTextSizeKey)
        controller.applyVisualTheme()
        XCTAssertEqual(KrabEarTheme.Typography.scale, 1.0)
        XCTAssertEqual(controller.textSizeSelector.selectedSegment, 0)
    }
}
