/*
 GlassFocusWiringTests — шаг G2b: настройка `KrabEar_UseGlassFocus` и подключение каркаса
 «Стекло + Фокус» к окну панели (карточка `docs/superpowers/plans/2026-12-03-glass-focus-g2b-wiring.md`,
 спека экранов §1).

   - ключ по умолчанию выключен, мусорное значение = выключен;
   - выключен: прежний каркас (`PanelShellView`) как раньше, нового нет;
   - включён: `GlassFocusShellView` во всё окно, `mainTabView` в его сцене;
   - переключение на ходу в обе стороны, без перезапуска;
   - выбор раздела зеркалится в заголовок нового каркаса; программный выбор не зовёт onSelectTab;
     выбор из меню разделов идёт через `selectPanelTab`;
   - кнопка темы: явная светлая/тёмная тема окна, выбор сохраняется; выключение ключа снимает её;
   - статус каркаса — проекция свежей фазы записи (`DictationPhase`), до первого ответа — нейтральный;
   - переключатель лежит в «Системе» обоих вариантов настроек.

 Контроллер поднимается без показа окна (IPC на несуществующий сокет), UserDefaults
 восстанавливаются в tearDown.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

@MainActor
final class GlassFocusWiringTests: XCTestCase {

    private typealias Tab = HistoryPanelController.PanelTab

    private var savedUse: Any?
    private var savedAppearance: Any?

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        let defaults = UserDefaults.standard
        savedUse = defaults.object(forKey: GlassFocusPreferences.enabledKey)
        savedAppearance = defaults.object(forKey: GlassFocusPreferences.appearanceKey)
        defaults.removeObject(forKey: GlassFocusPreferences.enabledKey)
        defaults.removeObject(forKey: GlassFocusPreferences.appearanceKey)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for (key, value) in [(GlassFocusPreferences.enabledKey, savedUse),
                             (GlassFocusPreferences.appearanceKey, savedAppearance)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    private func makeController() -> HistoryPanelController {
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

    // MARK: - Настройка

    func test_preference_defaultOff_garbageOff() {
        let suite = "krab-ear-glass-focus-tests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("нет suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(GlassFocusPreferences.enabledKey, "KrabEar_UseGlassFocus")
        XCTAssertFalse(GlassFocusPreferences.isEnabled(defaults), "по умолчанию выключен")
        defaults.set("yes", forKey: GlassFocusPreferences.enabledKey)
        XCTAssertFalse(GlassFocusPreferences.isEnabled(defaults), "мусорное значение = выключен")
        defaults.set(1, forKey: GlassFocusPreferences.enabledKey)
        XCTAssertFalse(GlassFocusPreferences.isEnabled(defaults), "число — не булево, выключен")
        GlassFocusPreferences.setEnabled(true, defaults)
        XCTAssertTrue(GlassFocusPreferences.isEnabled(defaults))
        GlassFocusPreferences.setEnabled(false, defaults)
        XCTAssertFalse(GlassFocusPreferences.isEnabled(defaults))
    }

    func test_preference_appearance_roundTrip_garbageIsSystem() {
        let suite = "krab-ear-glass-focus-tests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("нет suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(GlassFocusPreferences.appearance(defaults), "по умолчанию — системная тема")
        GlassFocusPreferences.setAppearance(.dark, defaults)
        XCTAssertEqual(GlassFocusPreferences.appearance(defaults), .dark)
        GlassFocusPreferences.setAppearance(.light, defaults)
        XCTAssertEqual(GlassFocusPreferences.appearance(defaults), .light)
        defaults.set("purple", forKey: GlassFocusPreferences.appearanceKey)
        XCTAssertNil(GlassFocusPreferences.appearance(defaults), "мусор = системная тема")
        GlassFocusPreferences.setAppearance(nil, defaults)
        XCTAssertNil(defaults.object(forKey: GlassFocusPreferences.appearanceKey))
    }

    // MARK: - Статус из фазы записи

    func test_statusProjection_fromDictationPhase() {
        XCTAssertEqual(GlassFocusStatus.projection(phase: .idle), .ready)
        XCTAssertEqual(GlassFocusStatus.projection(phase: .recording(durationSec: 7)),
                       GlassFocusStatus(.recording, "Запись · 00:07"))
        XCTAssertEqual(GlassFocusStatus.projection(phase: .recording(durationSec: 754)),
                       GlassFocusStatus(.recording, "Запись · 12:34"))
        XCTAssertEqual(GlassFocusStatus.projection(phase: .finalizing), GlassFocusStatus(.working, "Распознаю…"))
        XCTAssertEqual(GlassFocusStatus.projection(phase: .offline), GlassFocusStatus(.error, "Нет связи"))
    }

    // MARK: - Подключение к окну

    func test_keyOff_legacyShellInstalled_noGlassShell() {
        let controller = makeController()
        guard let content = controller.window?.contentView else { return XCTFail("нет окна") }
        XCTAssertTrue(controller.panelShell.superview === content, "прежний каркас в окне")
        XCTAssertTrue(controller.mainTabView.superview === controller.panelShell.contentHost)
        XCTAssertNil(controller.glassFocusShell?.superview, "новый каркас не в окне")
        XCTAssertNil(controller.window?.appearance, "тему окна прежний вид не трогает")
    }

    func test_keyOn_glassShellHostsMainTabView() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        guard let content = controller.window?.contentView else { return XCTFail("нет окна") }
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        XCTAssertTrue(shell.superview === content, "новый каркас во всё окно")
        XCTAssertTrue(controller.mainTabView.superview === shell.stageContentHost, "разделы в сцене")
        XCTAssertNil(controller.panelShell.superview, "прежний каркас не в окне")
        XCTAssertTrue(shell.actionsButton.isHidden, "списка действий ещё нет (G6) — кнопка не нажимается впустую")
        controller.window?.setContentSize(NSSize(width: 860, height: 700))
        content.layoutSubtreeIfNeeded()
        let tabFrame = controller.mainTabView.convert(controller.mainTabView.bounds, to: shell.stageContentHost)
        XCTAssertEqual(tabFrame.width, shell.stageContentHost.bounds.width, accuracy: 0.5)
        XCTAssertEqual(tabFrame.height, shell.stageContentHost.bounds.height, accuracy: 0.5)
    }

    func test_liveToggle_switchesShellBothWays() {
        let controller = makeController()
        guard let content = controller.window?.contentView else { return XCTFail("нет окна") }
        GlassFocusPreferences.setEnabled(true)
        controller.applyPanelShellMode()
        XCTAssertTrue(controller.glassFocusShell?.superview === content)
        XCTAssertNil(controller.panelShell.superview)
        XCTAssertTrue(controller.mainTabView.superview === controller.glassFocusShell?.stageContentHost)

        GlassFocusPreferences.setEnabled(false)
        controller.applyPanelShellMode()
        XCTAssertTrue(controller.panelShell.superview === content)
        XCTAssertNil(controller.glassFocusShell?.superview)
        XCTAssertTrue(controller.mainTabView.superview === controller.panelShell.contentHost)
        XCTAssertNil(controller.window?.appearance, "выключение снимает явную тему нового вида")

        // Повтор того же режима не плодит копий.
        controller.applyPanelShellMode()
        XCTAssertEqual(content.subviews.filter { $0 === controller.panelShell }.count, 1)
    }

    func test_keyOn_tabSelection_mirrorsToGlassTitle_noDoubleCall() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        var humanSelections = 0
        let original = shell.onSelectTab
        shell.onSelectTab = { tab in humanSelections += 1; original?(tab) }

        controller.selectPanelTab(.history)
        XCTAssertEqual(shell.currentTab, .history, "заголовок зеркалит выбор")
        XCTAssertEqual(humanSelections, 0, "программный выбор не зовёт onSelectTab")

        let menu = shell.makeSectionMenu()
        menu.onSelect?(.archive)
        XCTAssertEqual(humanSelections, 1)
        XCTAssertEqual(controller.mainTabView.selectedTabViewItem?.identifier as? String, Tab.archive.rawValue,
                       "выбор из меню разделов меняет раздел")
        XCTAssertEqual(shell.currentTab, .archive)
    }

    func test_themeButton_setsExplicitAppearance_andPersists() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        guard let shell = controller.glassFocusShell, let window = controller.window else {
            return XCTFail("нового каркаса нет")
        }
        window.appearance = NSAppearance(named: .aqua)
        shell.onToggleTheme?()
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(GlassFocusPreferences.appearance(), .dark)
        shell.onToggleTheme?()
        XCTAssertEqual(window.appearance?.name, .aqua)
        XCTAssertEqual(GlassFocusPreferences.appearance(), .light)

        // Сохранённая тема применяется при сборке нового каркаса.
        let second = makeController()
        XCTAssertEqual(second.window?.appearance?.name, .aqua)
    }

    func test_glassStatus_followsDictationPhase() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        guard let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        // До первого ответа опроса — не «Готов» (гейт G2b P2-1), а нейтральное «Проверяю…».
        XCTAssertEqual(shell.statusView.status, .unknown)
        controller.applyDictationPhase(.recording(durationSec: 7))
        XCTAssertEqual(shell.statusView.status, GlassFocusStatus(.recording, "Запись · 00:07"))
        controller.applyDictationPhase(.idle)
        XCTAssertEqual(shell.statusView.status, .ready)
    }

    /// Новый каркас с разделами внутри: все разделы на 640 / 860 / 1280 в обеих темах — окно
    /// сужается до запрошенной ширины, сцена во всю ширину за вычетом полей, AppKit не пишет
    /// о конфликтах констрейнтов.
    func test_keyOn_allTabs_widths_windowShrinks_noConflicts() {
        GlassFocusPreferences.setEnabled(true)
        let controller = makeController()
        guard let window = controller.window, let content = window.contentView,
              let shell = controller.glassFocusShell else { return XCTFail("нового каркаса нет") }
        var issues: [String] = []
        let log = captureStderr {
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                for tab in Tab.ordered {
                    controller.selectPanelTab(tab)
                    for width in [640.0, 860.0, 1280.0] as [CGFloat] {
                        window.setContentSize(NSSize(width: width, height: 760))
                        content.layoutSubtreeIfNeeded()
                        content.layoutSubtreeIfNeeded()
                        let tag = "\(tab.title) @\(Int(width)) \(dark ? "тёмная" : "светлая")"
                        if content.bounds.width > width + 1 {
                            issues.append("\(tag): окно не сжалось (\(Int(content.bounds.width)))")
                        }
                        let stage = shell.stage.convert(shell.stage.bounds, to: content)
                        if abs(stage.width - (width - 2 * GlassFocusShellView.margin)) > 1 {
                            issues.append("\(tag): сцена \(Int(stage.width)) вместо \(Int(width - 2 * GlassFocusShellView.margin))")
                        }
                        if shell.currentTab != tab { issues.append("\(tag): заголовок не зеркалит раздел") }
                    }
                }
            }
        }
        if log.contains("Unable to simultaneously satisfy") {
            issues.append("конфликт констрейнтов: \(log.prefix(400))")
        }
        XCTAssertTrue(issues.isEmpty, issues.prefix(20).joined(separator: "\n"))
    }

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

    /// Ход таймера записи раз в 0,9 с не должен заново объявляться VoiceOver.
    func test_statusTimerTick_doesNotReannounce() {
        let status = GlassFocusStatusView()
        var announced: [String] = []
        status.announcer = { announced.append($0) }
        status.setStatus(GlassFocusStatus.projection(phase: .recording(durationSec: 7)))
        status.setStatus(GlassFocusStatus.projection(phase: .recording(durationSec: 8)))
        status.setStatus(GlassFocusStatus.projection(phase: .recording(durationSec: 9)))
        status.setStatus(GlassFocusStatus.projection(phase: .finalizing))
        XCTAssertEqual(announced, ["Запись · 00:07", "Распознаю…"])
        XCTAssertEqual(status.label.stringValue, "Распознаю…")
    }

    // MARK: - Переключатель в «Системе»

    func test_systemSections_haveGlassFocusToggle_bothVariants() {
        let controller = makeController()
        for (variant, section) in [("Gemini", controller.buildSystemSection()),
                                   ("Claude Design", controller.cdBuildSystemSection())] {
            let toggles = allSubviews(section).compactMap { $0 as? NSButton }
                .filter { $0.identifier == HistoryPanelController.glassFocusToggleIdentifier }
            XCTAssertEqual(toggles.count, 1, "\(variant): переключатель нового вида")
            guard let toggle = toggles.first else { continue }
            XCTAssertEqual(toggle.state, .off, "\(variant): по умолчанию выключен")
            XCTAssertEqual(toggle.accessibilityLabel(), "Новый вид «Стекло + Фокус»")
            XCTAssertNotNil(toggle.action, "\(variant): переключатель без действия")
        }
    }

    private func allSubviews(_ view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews($0) }
    }
}
