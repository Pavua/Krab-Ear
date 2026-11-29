import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 6e: настоящий экран на мёртвом IPC, без показа окна и запуска capture.
@MainActor
final class LiveScreenSourceContractTests: XCTestCase {
    private let defaultsKeys = [UserDefaults.krabUseClaudeDesignKey, UserDefaults.krabTextSizeKey,
                                "GlossarySearch_LastQuery", "CollapsibleSection_live_stream_translation",
                                "CollapsibleSection_live_translation_settings", "CollapsibleSection_live_glossary_list",
                                "CollapsibleSection_live_gateway", "CollapsibleSection_live_call_assist"]
    private var savedDefaults: [String: Any] = [:]
    private var savedScale: CGFloat = 1

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        QuietTestUI.install(in: self)
        for key in defaultsKeys { savedDefaults[key] = UserDefaults.standard.object(forKey: key) }
        UserDefaults.standard.textSizeLevel = .normal
        savedScale = KrabEarTheme.Typography.scale
        UserDefaults.standard.useClaudeDesignVariant = false
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for key in defaultsKeys {
            if let value = savedDefaults[key] { defaults.set(value, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        KrabEarTheme.Typography.scale = savedScale
        super.tearDown()
    }

    private func makeController(settings: AgentSettings = .default) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-6e.sock")
        let controller = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { settings }, settingsUpdater: { _ in settings },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {})
        // Вставка Live в окно запускает SSE отдельно от IPC. Задача без resume — без сети.
        controller.translationStreamView.sseTaskFactory = { request in
            URLSession(configuration: .ephemeral).dataTask(with: request)
        }
        return controller
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants($0) }
    }

    private func captureStderr(_ body: () throws -> Void) rethrows -> String {
        // Файл вместо Pipe: длинный лог конфликтов не заблокирует main при заполнении pipe.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try! FileHandle(forUpdating: url)
        let saved = dup(STDERR_FILENO)
        defer {
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
            try? file.close()
            try? FileManager.default.removeItem(at: url)
        }
        fflush(stderr)
        dup2(file.fileDescriptor, STDERR_FILENO)
        try body()
        fflush(stderr)
        file.seek(toFileOffset: 0)
        return String(data: file.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    func test_panelCreatesWithLiveOutputViews_withoutShowingWindow() throws {
        let controller = makeController()
        let window = try XCTUnwrap(controller.window)
        XCTAssertNotNil(window.contentView)
        XCTAssertFalse(window.isVisible)
        for text in [controller.realtimeTextView, controller.callAssistOutputView] {
            XCTAssertTrue(text.string.isEmpty)
            let placeholder = try XCTUnwrap(text.subviews.compactMap { $0 as? NSTextField }.first)
            XCTAssertFalse(placeholder.isHidden)
            XCTAssertFalse(placeholder.stringValue.isEmpty)
        }
    }

    func test_liveOutputTextView_bothInitializers_togglePlaceholderWithString() throws {
        let frame = NSRect(x: 0, y: 0, width: 320, height: 120)
        let framed = LiveOutputTextView(frame: frame, textContainer: nil)
        let labelled = LiveOutputTextView(placeholder: "Здесь появится результат")
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: frame.size)
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let supplied = LiveOutputTextView(frame: frame, textContainer: container)
        XCTAssertTrue(supplied.textContainer === container)
        XCTAssertTrue(supplied.textStorage === storage)
        XCTAssertEqual(framed.frame, frame)
        for text in [framed, labelled, supplied] {
            let placeholders = text.subviews.compactMap { $0 as? NSTextField }
            XCTAssertEqual(placeholders.count, 1, "setup не должен дублировать подпись")
            let placeholder = try XCTUnwrap(placeholders.first)
            XCTAssertTrue(text.string.isEmpty)
            XCTAssertFalse(placeholder.isHidden)
            XCTAssertFalse(text.isHorizontallyResizable)
            XCTAssertTrue(text.isVerticallyResizable)
            XCTAssertEqual(text.textContainer?.widthTracksTextView, true)
            XCTAssertNotNil(text.textStorage)
            XCTAssertNotNil(text.layoutManager)
            text.string = "Результат"
            XCTAssertTrue(placeholder.isHidden)
            XCTAssertEqual(text.string, "Результат")
            text.string = ""
            XCTAssertFalse(placeholder.isHidden)
        }
        let placeholder = try XCTUnwrap(labelled.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(placeholder.stringValue, "Здесь появится результат")
    }

    func test_layoutAt640_860_1280_lightAndDark_afterRepeatedRebuild() throws {
        let log = try captureStderr {
            let controller = makeController()
            let window = try XCTUnwrap(controller.window)
            controller.selectPanelTab(.liveTranslation)
            for rebuild in 0..<2 {
                if rebuild > 0 { controller.applyVisualTheme() }
                for section in descendants(controller.liveStack).compactMap({ $0 as? CollapsibleSectionView }) {
                    section.setExpanded(true, animated: false)
                }
                for populated in [false, true] {
                    controller.realtimeTextView.string = populated ? String(repeating: "Промежуточный текст перевода. ", count: 80) : ""
                    controller.callAssistOutputView.string = populated ? String(repeating: "Результат звонка и диагностика. ", count: 80) : ""
                    for width: CGFloat in [640, 860, 1280] {
                        for dark in [false, true] {
                            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                            window.setContentSize(NSSize(width: width, height: 820))
                            window.contentView?.layoutSubtreeIfNeeded()
                            window.contentView?.layoutSubtreeIfNeeded()
                            let stack = controller.liveStack
                            XCTAssertEqual(window.contentView!.frame.width, width, accuracy: 1)
                            XCTAssertGreaterThan(stack.frame.width, 300)
                            XCTAssertLessThanOrEqual(stack.frame.width, min(width, 760) + 1)
                            XCTAssertEqual(stack.frame.minY, 12, accuracy: 1)
                            for child in stack.arrangedSubviews where !child.isHidden {
                                XCTAssertEqual(child.alignmentRect(forFrame: child.frame).width, stack.frame.width, accuracy: 6)
                                XCTAssertGreaterThan(child.frame.height, 0)
                            }
                            let stream = controller.translationStreamView
                            let streamStack = try XCTUnwrap(stream.superview as? NSStackView)
                            XCTAssertEqual(stream.frame.width, streamStack.bounds.width, accuracy: 1)
                            // Повторное оформление не должно дублировать связь с текущей карточкой.
                            controller.refreshLivePresentation()
                            XCTAssertEqual(controller.themeWidthConstraints.filter {
                                $0.isActive && $0.firstItem === stream && $0.secondItem === streamStack
                            }.count, 1)
                            let panes = descendants(stream).compactMap { $0 as? ThemeCardView }
                            XCTAssertEqual(panes.count, 2)
                            let paneWidth = (stream.bounds.width - 3 * KrabEarTheme.Metrics.standard) / 2
                            for pane in panes {
                                // На 640 pt рейка 56 pt оставляет примерно 230–240 pt на панель
                                // после вложенных отступов. 200 pt — запас, но уже ловит прежние 183 pt.
                                XCTAssertGreaterThanOrEqual(pane.frame.width, 200, "окно \(width), \(pane.title)")
                                XCTAssertEqual(pane.frame.width, paneWidth, accuracy: 1)
                                let paneRect = pane.convert(pane.bounds, to: stream)
                                XCTAssertGreaterThanOrEqual(paneRect.minX, stream.bounds.minX)
                                XCTAssertLessThanOrEqual(paneRect.maxX, stream.bounds.maxX)
                                let scrolls = descendants(pane).compactMap { $0 as? NSScrollView }
                                XCTAssertEqual(scrolls.count, 1)
                                let scroll = try XCTUnwrap(scrolls.first)
                                XCTAssertEqual(scroll.frame.width, pane.contentStackView.bounds.width, accuracy: 1)
                                // Учитываем padding карточки и до 20 pt для системной полосы прокрутки.
                                XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.width,
                                    pane.frame.width - 2 * KrabEarTheme.Metrics.cardPadding - 20)
                            }
                            for card in descendants(stack).compactMap({ $0 as? ThemeCardView }) {
                                XCTAssertGreaterThanOrEqual(card.frame.width, 200)
                                for row in card.contentStackView.arrangedSubviews where !row.isHidden {
                                    XCTAssertGreaterThanOrEqual(row.alignmentRect(forFrame: row.frame).minX,
                                                                card.contentStackView.bounds.minX - 1)
                                    XCTAssertLessThanOrEqual(row.alignmentRect(forFrame: row.frame).maxX,
                                                             card.contentStackView.bounds.maxX + 1)
                                }
                            }
                            if rebuild == 1 {
                                try snapshot(stack, name: "live_\(Int(width))_\(dark ? "dark" : "light")_\(populated ? "filled" : "empty")")
                            }
                        }
                    }
                }
            }
        }
        // XCTest пишет сообщения о провалах в stderr — вернём перехваченное, чтобы CI показал причину.
        if !log.isEmpty { FileHandle.standardError.write(Data(("LIVE-LAYOUT-LOG>>\n" + log + "\n<<LIVE-LAYOUT-LOG\n").utf8)) }
        XCTAssertFalse(log.contains("Unable to simultaneously satisfy"), log)
        XCTAssertFalse(log.contains("Conflicting constraints detected"), log)
    }

    func test_liveInteractiveControls_haveLabels_andPreserveWiring() throws {
        let controller = makeController()
        for _ in 0..<2 {
            controller.applyVisualTheme()
            let controls = descendants(controller.liveStack).compactMap { $0 as? NSControl }.filter {
                // Полосы прокрутки NSScrollView — системные, VoiceOver озвучивает их сам.
                !($0 is NSScroller)
                    && ($0.action != nil || $0 is NSPopUpButton || ($0 as? NSTextField)?.isEditable == true)
            }
            XCTAssertGreaterThan(controls.count, 20)
            for control in controls {
                XCTAssertFalse((control.accessibilityLabel() ?? "").isEmpty,
                               "Нет метки у \(type(of: control)), action=\(String(describing: control.action))")
            }
            XCTAssertTrue(controller.callAssistStartButton.target === controller)
            XCTAssertEqual(controller.callAssistStartButton.action, #selector(HistoryPanelController.onStartCallAssist))
            XCTAssertEqual(controller.callPhraseDirectionSelector.action, #selector(HistoryPanelController.onCallPhraseDirectionChanged))
            XCTAssertEqual(controller.translationSelector.action, #selector(HistoryPanelController.onTranslationModeChanged))
        }
    }

    func test_emptyOutput_isSeparateFromTranscript_andSurvivesThemeRebuild() throws {
        let controller = makeController()
        XCTAssertTrue(controller.callAssistOutputView.string.isEmpty)
        XCTAssertTrue(controller.realtimeTextView.string.isEmpty)
        for text in [controller.callAssistOutputView, controller.realtimeTextView] {
            let placeholder = try XCTUnwrap(text.subviews.compactMap { $0 as? NSTextField }.first)
            XCTAssertFalse(placeholder.isHidden)
            text.string = "Синтетический результат"
            XCTAssertTrue(placeholder.isHidden)
            controller.applyVisualTheme()
            XCTAssertEqual(text.string, "Синтетический результат")
            text.string = ""
            XCTAssertFalse(placeholder.isHidden)
        }
        controller.appendCallAssistOutput(title: "Проверка", body: "Только результат")
        XCTAssertFalse(controller.callAssistOutputView.string.contains("Здесь появятся"))
    }

    func test_fontsAndOutputHeights_followTextScale() throws {
        let controller = makeController()
        for scale: CGFloat in [1, 1.15] {
            KrabEarTheme.Typography.scale = scale
            // Общий помощник, вызываемый обоими проходами, без applyStoredTextSize.
            controller.refreshLivePresentation()
            XCTAssertEqual(controller.callAssistOutputView.font!.pointSize, (15 * scale).rounded())
            for (scroll, text, lines) in [(controller.callAssistOutputScroll, controller.callAssistOutputView, 6),
                                          (controller.realtimeScroll, controller.realtimeTextView, 7)] {
                let lineHeight = text.layoutManager!.defaultLineHeight(for: text.font!)
                let height = try XCTUnwrap(scroll.constraints.first { $0.firstAttribute == .height })
                XCTAssertEqual(height.constant, ceil(lineHeight * CGFloat(lines) + 2 * text.textContainerInset.height), accuracy: 1)
            }
            for control in descendants(controller.liveStack).compactMap({ $0 as? NSControl }) {
                if let font = control.font {
                    // Заголовки карточек «Оригинал»/«Перевод» ведёт сам ThemeCardView — для них важен
                    // только нижний порог размера; роли таймера и пары языков держит refreshTypography().
                    // Заголовки карточек потока ведёт ThemeCardView: у них фиксированные 13 pt.
                    let isCardTitle = (control as? NSTextField).map { ["Оригинал", "Перевод"].contains($0.stringValue) } ?? false
                    XCTAssertGreaterThanOrEqual(font.pointSize, isCardTitle ? 13 : (13 * scale).rounded(),
                                                "\(type(of: control)) '\((control as? NSTextField)?.stringValue ?? (control as? NSButton)?.title ?? "")' scale=\(scale)")
                }
            }
            let titles = controller.liveStack.arrangedSubviews.compactMap { $0 as? NSTextField }
            XCTAssertEqual(titles.filter { $0.font == KrabEarTheme.Typography.pageTitle }.count, 1)
        }
    }

    func test_translationStream_updatesTextSizeAndPreservesRoles_onSameViewAfterThemeRebuild() throws {
        let controller = makeController()
        let stream = controller.translationStreamView
        // Заполненный поток проверяет шрифт уже накопленного текста, а не только будущего ввода.
        stream._testHandleSSELine(#"data: {"text":"Исходная фраза","translation":"Переведённая фраза"}"#)
        for level: TextSizeLevel in [.normal, .large, .extraLarge, .normal] {
            UserDefaults.standard.textSizeLevel = level
            controller.applyVisualTheme()
            XCTAssertEqual(KrabEarTheme.Typography.scale, level.scale)
            XCTAssertTrue(controller.translationStreamView === stream, "Поток должен переиспользоваться")
            let fields = descendants(stream).compactMap { $0 as? NSTextField }
            let pair = try XCTUnwrap(fields.first { $0.stringValue.hasPrefix("Пара:") })
            XCTAssertEqual(pair.font, KrabEarTheme.Typography.bodyLarge)
            let status = try XCTUnwrap(fields.first { $0.stringValue == "Не активно" })
            XCTAssertEqual(status.font, KrabEarTheme.Typography.captionLarge)
            let timer = try XCTUnwrap(fields.first { $0.accessibilityLabel() == "Длительность захвата" })
            XCTAssertEqual(timer.font, NSFont.monospacedDigitSystemFont(
                ofSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .medium))
            let capture = try XCTUnwrap(descendants(stream).compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(capture.font, KrabEarTheme.Typography.bodyLarge)
            for title in ["Оригинал", "Перевод"] {
                let label = try XCTUnwrap(fields.first { $0.stringValue == title })
                XCTAssertEqual(label.font, KrabEarTheme.Typography.sectionTitle)
                let text = try XCTUnwrap(descendants(stream).compactMap { $0 as? NSTextView }.first {
                    $0.accessibilityLabel() == title
                })
                XCTAssertEqual(text.font, KrabEarTheme.Typography.bodyLarge)
                XCTAssertEqual(text.string, title == "Оригинал" ? "Исходная фраза" : "Переведённая фраза")
                let storage = try XCTUnwrap(text.textStorage)
                storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { font, _, _ in
                    XCTAssertEqual(font as? NSFont, KrabEarTheme.Typography.bodyLarge)
                }
            }
        }
    }

    func test_glossaryRebuild_doesNotAccumulateEmptyRows_orLoseTerms() {
        let empty = makeController()
        for _ in 0..<3 {
            empty.applyVisualTheme()
            XCTAssertEqual(empty.glossaryListStack.arrangedSubviews.count, 1)
        }
        var settings = AgentSettings.default
        settings.translationGlossary = ["термин": "перевод"]
        UserDefaults.standard.set("", forKey: "GlossarySearch_LastQuery")
        let populated = makeController(settings: settings)
        for _ in 0..<3 {
            populated.applyVisualTheme()
            XCTAssertEqual(populated.glossaryListStack.arrangedSubviews.count, 1)
            let labels = descendants(populated.glossaryListStack).compactMap { $0 as? NSTextField }.map(\.stringValue)
            XCTAssertTrue(labels.contains("термин"))
            XCTAssertTrue(labels.contains("перевод"))
        }
    }

    private func snapshot(_ view: NSView, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["KRAB_EAR_SNAPSHOT_DIR"], !dir.isEmpty else { return }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: rep.size).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        view.displayIgnoringOpacity(view.bounds, in: context)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
}
