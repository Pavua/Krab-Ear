import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 6f «Разговор с AI», второй проход: пустой транскрипт объяснён словами (а не
/// подсказкой внутри самого текста диалога), содержимое прижато к верху высокого окна,
/// высота поля диалога считается от числа строк, раскладка 640 / 860 / 1280 в двух темах.
/// Состояния проверяются с `.isolatedTests`; геометрия — в настоящем HistoryPanelController
/// на мёртвом IPC-сокете. Разговор и проверку шлюза не запускаем, окна не показываем
/// (без makeKey / orderFront), микрофон и живую сеть не используем.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class ConversationTabLayoutSourceContractTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        _ = QuietTestUI.install(in: self)
        suiteName = "ConversationTabLayoutSourceContractTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    // MARK: - Хозяйство

    private final class Host {
        let window: NSWindow
        let vc: ConversationViewController
        let panel: HistoryPanelController?
        init(window: NSWindow, vc: ConversationViewController, panel: HistoryPanelController? = nil) {
            self.window = window
            self.vc = vc
            self.panel = panel
        }
    }

    private func makeHost(width: CGFloat = 860, height: CGFloat = 760, dark: Bool = false) -> Host {
        let vc = ConversationViewController(config: .default, runtimeOptions: .isolatedTests, userDefaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        window.contentView = container
        let view = vc.view  // loadView + viewDidLoad
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window.setContentSize(NSSize(width: width, height: height))
        layout(window)
        return Host(window: window, vc: vc)
    }

    /// Не подменяем оболочку: sidebar и карточка шлюза уменьшают место для разговора.
    private func makePanelHost(width: CGFloat = 860, height: CGFloat = 760, dark: Bool = false) throws -> Host {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        let panel = HistoryPanelController(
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
        let window = try XCTUnwrap(panel.window, "нет окна настоящей панели")
        addTeardownBlock { MainActor.assumeIsolated { panel.close() } }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.selectPanelTab(.conversation)
        window.setContentSize(NSSize(width: width, height: height))
        layout(window)
        XCTAssertFalse(window.isVisible, "тест не должен показывать окно")
        XCTAssertEqual(panel.mainTabView.selectedTabViewItem?.identifier as? String,
                       HistoryPanelController.PanelTab.conversation.rawValue)
        let vc = try XCTUnwrap(panel.conversationVC, "нет встроенного разговора")
        return Host(window: window, vc: vc, panel: panel)
    }

    /// Перехватываем предупреждения AppKit; читатель работает параллельно с body,
    /// чтобы большой дамп констрейнтов не заблокировал AppKit на заполненном pipe.
    private final class StderrCaptureBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func store(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            self.data = data
        }

        func string() -> String {
            lock.lock()
            defer { lock.unlock() }
            return String(data: data, encoding: .utf8) ?? ""
        }
    }

    private func captureStderr(_ body: () throws -> Void) rethrows -> String {
        let pipe = Pipe()
        let saved = dup(STDERR_FILENO)
        let buffer = StderrCaptureBuffer()
        let readerFinished = DispatchGroup()
        readerFinished.enter()
        DispatchQueue(label: "ConversationTabLayout.stderr").async {
            buffer.store(pipe.fileHandleForReading.readDataToEndOfFile())
            readerFinished.leave()
        }
        fflush(stderr)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        do {
            defer {
                fflush(stderr)
                dup2(saved, STDERR_FILENO)
                close(saved)
                pipe.fileHandleForWriting.closeFile()
                // После закрытия обоих пишущих fd читатель получает EOF.
                readerFinished.wait()
                pipe.fileHandleForReading.closeFile()
            }
            try body()
        }
        return buffer.string()
    }

    func test_captureStderr_drainsOutputLargerThanPipeBuffer() {
        let expected = String(repeating: "constraint diagnostic\n", count: 50_000)
        let log = captureStderr {
            FileHandle.standardError.write(Data(expected.utf8))
        }
        XCTAssertEqual(log, expected, "большой дамп должен читаться целиком без блокировки писателя")
    }

    func test_captureStderr_restoresStderrWhenBodyThrows() throws {
        enum ProbeError: Error { case expected }
        let marker = "stderr восстановлен\n"
        let log = try captureStderr {
            XCTAssertThrowsError(try captureStderr {
                FileHandle.standardError.write(Data("внутренний дамп\n".utf8))
                throw ProbeError.expected
            })
            FileHandle.standardError.write(Data(marker.utf8))
        }
        XCTAssertEqual(log, marker, "после исключения stderr должен снова вести во внешний перехват")
    }

    private func layout(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func visibleTexts(in view: NSView) -> [String] {
        descendants(of: view).compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.stringValue }
    }

    private func outerScroll(of vc: ConversationViewController) throws -> NSScrollView {
        try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSScrollView }
            .first { $0.documentView is NSStackView }, "нет внешнего скролла вкладки")
    }

    private func transcriptScroll(of vc: ConversationViewController) throws -> NSScrollView {
        try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSScrollView }
            .first { $0.documentView === vc.transcriptView }, "нет скролла диалога")
    }

    private static let emptyTitle = "Диалога пока нет"

    // MARK: - Пустой транскрипт

    func test_emptyTranscript_isExplainedInWords_notWrittenIntoDialogText() throws {
        let host = makeHost()
        let vc = host.vc

        XCTAssertEqual(vc.transcriptView.string, "",
                       "подсказка не должна жить в тексте диалога: её копируют и читают как реплику")
        let texts = visibleTexts(in: vc.view)
        XCTAssertTrue(texts.contains(Self.emptyTitle), "пустой диалог без объяснения: \(texts)")
        XCTAssertTrue(texts.contains { $0.contains("Начать разговор") }, "что делать — нажать «Начать разговор»")

        // Иконка декоративна: VoiceOver читает слова, а не «изображение».
        let title = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }
            .first { $0.stringValue == Self.emptyTitle })
        let stack = try XCTUnwrap(title.superview)
        let exposed = NSAccessibility.unignoredChildren(from: stack.accessibilityChildren() ?? [])
        XCTAssertFalse(exposed.contains { $0 is NSImageCell }, "иконка пустого состояния скрыта от VoiceOver")
        XCTAssertTrue(exposed.contains { ($0 as? NSTextFieldCell)?.stringValue == Self.emptyTitle })
    }

    func test_emptyState_hidesWhenDialogHasLines_andDuringActiveSession() throws {
        let host = makeHost()
        let vc = host.vc

        vc.appendTranscriptLine("Вы: привет")
        XCTAssertFalse(visibleTexts(in: vc.view).contains(Self.emptyTitle), "реплики есть — пустое состояние прячется")

        vc.transcriptBuffer = ""
        vc.updateTranscript("")
        XCTAssertTrue(visibleTexts(in: vc.view).contains(Self.emptyTitle), "диалог снова пуст — объяснение возвращается")

        // Сессия идёт, реплик ещё нет: статус «Подключение/Слушает» уже говорит, что делать;
        // «Нажмите „Начать разговор“» во время разговора было бы неправдой.
        vc.conversationState = .listening
        XCTAssertFalse(visibleTexts(in: vc.view).contains(Self.emptyTitle))
        vc.conversationState = .idle
        XCTAssertTrue(visibleTexts(in: vc.view).contains(Self.emptyTitle))
    }

    /// Дизайн-система §3: иконка пустого состояния 28, текст не шире 360 даже в широком окне.
    func test_emptyState_followsDesignSystemSizes_inWideWindow() throws {
        let host = try makePanelHost(width: 1280)
        let vc = host.vc
        let detail = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }
            .first { $0.stringValue.contains("Начать разговор") && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertLessThanOrEqual(detail.frame.width, PanelStateView.maxTextWidth + 1, "пояснение растянуто на всё поле")
        XCTAssertGreaterThan(detail.frame.width, 100, "пояснение схлопнулось")
        let icon = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSImageView }
            .first { !$0.isHiddenOrHasHiddenAncestor && $0.superview === detail.superview })
        XCTAssertEqual(icon.symbolConfiguration, NSImage.SymbolConfiguration(pointSize: 28, weight: .regular), "иконка не 28")
        XCTAssertEqual(PanelStateView.iconPointSize, 28)
        XCTAssertEqual(PanelStateView.maxTextWidth, 360)
    }

    // MARK: - Раскладка

    /// Высокое окно: первая карточка у верхнего края (документ скролла был не flipped —
    /// короткое содержимое уезжало вниз).
    func test_content_isPinnedToTop_inTallWindow() throws {
        let host = try makePanelHost(width: 860, height: 1600)
        let scroll = try outerScroll(of: host.vc)
        let stack = try XCTUnwrap(scroll.documentView as? NSStackView)
        let first = try XCTUnwrap(stack.arrangedSubviews.first { !$0.isHidden })
        let firstInScroll = first.convert(first.bounds, to: scroll)
        let gap = scroll.isFlipped ? firstInScroll.minY : scroll.bounds.maxY - firstInScroll.maxY
        XCTAssertLessThanOrEqual(stack.fittingSize.height, scroll.bounds.height, "содержимое должно быть ниже окна")
        XCTAssertEqual(gap, stack.edgeInsets.top, accuracy: 2, "первая карточка должна стоять у верха, зазор \(gap)")
    }

    /// Высота поля диалога — от числа строк тела, а не пиксели: растёт вместе с размером шрифта.
    func test_transcriptHeight_followsVisibleLineCount() throws {
        let host = try makePanelHost()
        let vc = host.vc
        let scroll = try transcriptScroll(of: vc)
        let font = try XCTUnwrap(vc.transcriptView.font)
        let line = NSLayoutManager().defaultLineHeight(for: font)
        let expected = (CGFloat(ConversationViewController.transcriptVisibleLines) * line
                        + 2 * vc.transcriptView.textContainerInset.height).rounded(.up)
        XCTAssertGreaterThanOrEqual(ConversationViewController.transcriptVisibleLines, 6)
        XCTAssertEqual(scroll.frame.height, expected, accuracy: 1, "высота диалога не от строк")
    }

    func test_layout_cardsSpanContentWidth_640_860_1280_lightAndDark() throws {
        for width: CGFloat in [640, 860, 1280] {
            for dark in [false, true] {
                let name = "conversation_\(Int(width))_\(dark ? "dark" : "light")"
                let log = try captureStderr {
                    let host = try makePanelHost(width: width, dark: dark)
                    let stack = try XCTUnwrap(try outerScroll(of: host.vc).documentView as? NSStackView)
                    let content = stack.frame.width - stack.edgeInsets.left - stack.edgeInsets.right
                    XCTAssertEqual(host.window.contentView?.frame.width ?? 0, width, accuracy: 1, "\(name): окно распёрло")
                    XCTAssertLessThan(host.vc.view.frame.width, width, "\(name): разговор должен учитывать оболочку панели")
                    XCTAssertGreaterThan(content, 300, "\(name): контент схлопнулся")
                    let cards = stack.arrangedSubviews.filter { !$0.isHidden }
                    XCTAssertFalse(cards.isEmpty, "\(name): нет карточек для проверки")
                    for child in cards {
                        let rect = child.alignmentRect(forFrame: child.frame)
                        XCTAssertGreaterThan(rect.height, 0, "\(name): \(type(of: child)) схлопнут по высоте")
                        XCTAssertEqual(rect.width, content, accuracy: 1, "\(name): \(type(of: child)) не на ширину контента")
                        XCTAssertGreaterThanOrEqual(rect.minX, stack.edgeInsets.left - 1, "\(name): \(type(of: child)) за левым полем")
                    }
                }
                XCTAssertFalse(log.contains("Unable to simultaneously satisfy"), "\(name): конфликт констрейнтов:\n\(log)")
            }
        }
    }
}
