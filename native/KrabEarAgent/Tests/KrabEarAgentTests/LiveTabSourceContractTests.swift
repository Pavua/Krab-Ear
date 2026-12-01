import AppKit
import XCTest
@testable import KrabEarAgent

/// Редизайн «Live перевод» (PR 6a): поток перевода читается крупным текстом (15/13 pt),
/// рамка карточки — токен темы, верхняя строка не выходит
/// за ширину на 480/640/860/1280. Окон нет: вид лежит в обычном контейнере.
/// Имя класса содержит `SourceContract` — гоняется в PR-CI (swift test --filter).
@MainActor
final class LiveTabSourceContractTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        QuietTestUI.install(in: self)
    }

    private func makeStream(width: CGFloat) -> (container: NSView, stream: TranslationStreamView) {
        let stream = TranslationStreamView(frame: .zero)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 720))
        container.addSubview(stream)
        NSLayoutConstraint.activate([
            stream.topAnchor.constraint(equalTo: container.topAnchor),
            stream.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stream.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stream.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        container.layoutSubtreeIfNeeded()
        return (container, stream)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    func test_fonts_useRedesignTokens() {
        let (_, stream) = makeStream(width: 860)
        let all = descendants(of: stream)
        let textViews = all.compactMap { $0 as? NSTextView }
        XCTAssertEqual(textViews.count, 2, "два текстовых потока: оригинал и перевод")
        for tv in textViews {
            XCTAssertGreaterThanOrEqual(tv.font?.pointSize ?? 0, KrabEarTheme.Typography.bodyLarge.pointSize,
                                        "текст потока мельче 15 pt")
        }
        for label in all.compactMap({ $0 as? NSTextField }) where !label.stringValue.isEmpty {
            XCTAssertGreaterThanOrEqual(label.font?.pointSize ?? 0, KrabEarTheme.Typography.captionLarge.pointSize,
                                        "подпись «\(label.stringValue)» мельче 13 pt")
        }
    }

    func test_cardBorder_isThemeToken_notWhiteHairline() {
        let (_, stream) = makeStream(width: 860)
        let cards = descendants(of: stream).compactMap { $0 as? ThemeCardView }
        XCTAssertEqual(cards.count, 2)
        for card in cards {
            XCTAssertEqual(card.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001,
                           "рамка карточки перебита оверрайдом (0,5 pt белая невидима на светлой теме)")
        }
    }

    func test_topBar_staysInsideWidth() {
        for width in [480.0, 640.0, 860.0, 1280.0] {
            let (container, stream) = makeStream(width: width)
            guard let bar = descendants(of: stream).compactMap({ $0 as? NSStackView })
                .first(where: { $0.orientation == .horizontal && $0.arrangedSubviews.contains { $0 is NSButton } })
            else { return XCTFail("нет верхней строки управления") }
            let barFrame = bar.convert(bar.bounds, to: container)
            XCTAssertGreaterThanOrEqual(barFrame.minX, -1, "ширина \(width)")
            XCTAssertLessThanOrEqual(barFrame.maxX, width + 1, "верхняя строка выходит за ширину \(width)")
            for item in bar.arrangedSubviews where !item.isHidden && item.frame.width > 1 {
                // Стек раскладывает по alignmentRect: у NSTextField рамка шире него на 2 pt с краёв.
                XCTAssertLessThanOrEqual(item.alignmentRect(forFrame: item.frame).maxX, bar.bounds.width + 1,
                                         "\(type(of: item)) выходит за строку на \(width)")
            }
            let button = bar.arrangedSubviews.first { $0 is NSButton }
            XCTAssertGreaterThan(button?.frame.width ?? 0, 30, "кнопка захвата схлопнулась на \(width)")
        }
    }

    func test_accessibility_labelsPresent() {
        let (_, stream) = makeStream(width: 860)
        let labels = descendants(of: stream).compactMap { $0.accessibilityLabel() }
        for expected in ["Оригинал", "Перевод", "Захват системного звука", "Длительность захвата"] {
            XCTAssertTrue(labels.contains(expected), "нет accessibilityLabel «\(expected)»")
        }
    }

    // MARK: - SSE стартует по окну, не в init (хвост #2352)

    func test_sse_notStartedWithoutWindow() {
        let (_, stream) = makeStream(width: 860)
        XCTAssertFalse(stream.sseStartedForTest, "вид без окна не должен открывать SSE на 127.0.0.1:5005")
        stream.viewDidMoveToWindow()
        XCTAssertFalse(stream.sseStartedForTest, "window == nil: старт по viewDidMoveToWindow не нужен")
    }

    func test_sse_wiring_startsOnlyFromViewDidMoveToWindow() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent/TranslationStreamView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        // startSSE(): определение, viewDidMoveToWindow, реконнект после обрыва, DEBUG-хук теста.
        let calls = code.components(separatedBy: "startSSE()").count - 1
        XCTAssertEqual(calls, 4, "новый вызов startSSE() — осознанное решение, не случайность")
        for marker in ["override init(frame frameRect: NSRect)", "required init?(coder: NSCoder)"] {
            let initBody = try XCTUnwrap(code.range(of: marker)).upperBound
            let end = try XCTUnwrap(code.range(of: "\n    }\n", range: initBody..<code.endIndex)).lowerBound
            XCTAssertFalse(code[initBody..<end].contains("startSSE()"), "\(marker): SSE в init не стартуем")
        }
        let hook = try XCTUnwrap(code.range(of: "override func viewDidMoveToWindow()"))
        let tail = String(code[hook.upperBound...]).prefix(200)
        XCTAssertTrue(tail.contains("if window != nil { startSSE() }"), "старт только при window != nil")
    }

    // MARK: - Реконнект SSE после обрыва (follow-up #2371)

    /// Вид с подменённой сетью: задача создаётся, но не запускается; планировщик пишет паузы.
    private func makeReconnectingStream() -> (stream: TranslationStreamView, delays: Box<[TimeInterval]>,
                                              blocks: Box<[() -> Void]>, started: Box<Int>) {
        let stream = TranslationStreamView(frame: .zero)
        let delays = Box<[TimeInterval]>([]), blocks = Box<[() -> Void]>([]), started = Box(0)
        stream.sseTaskFactory = { request in
            started.value += 1
            return URLSession(configuration: .ephemeral).dataTask(with: request)  // не resume → сети нет
        }
        stream.sseReconnectScheduler = { delay, block in
            delays.value.append(delay)
            blocks.value.append { MainActor.assumeIsolated { block() } }
        }
        return (stream, delays, blocks, started)
    }

    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    func test_sseReconnect_afterDrop_restartsWithBackoff() {
        let (stream, delays, blocks, started) = makeReconnectingStream()
        stream._testStartSSE()
        XCTAssertEqual(started.value, 1)

        stream._testSSEDidComplete()          // обрыв
        XCTAssertFalse(stream.sseStartedForTest, "после обрыва задача сброшена: startSSE() не считает поток живым")
        XCTAssertEqual(delays.value, [0.5])
        blocks.value[0]()                      // пауза истекла
        XCTAssertEqual(started.value, 2, "поток переоткрыт")
        XCTAssertTrue(stream.sseStartedForTest)

        stream._testSSEDidComplete()          // снова оборвался, данных не было
        XCTAssertEqual(delays.value, [0.5, 1.0], "пауза растёт")
    }

    func test_sseReconnect_delayIsCapped() {
        XCTAssertEqual(TranslationStreamView.sseReconnectDelay(attempt: 0), 0.5)
        XCTAssertEqual(TranslationStreamView.sseReconnectDelay(attempt: 3), 4.0)
        XCTAssertEqual(TranslationStreamView.sseReconnectDelay(attempt: 50), 30.0)
    }

    func test_sseReconnect_receivedLine_resetsBackoff() {
        let (stream, delays, blocks, _) = makeReconnectingStream()
        stream._testStartSSE()
        stream._testSSEDidComplete(); blocks.value[0]()
        stream._testSSEDidComplete(); blocks.value[1]()
        XCTAssertEqual(delays.value, [0.5, 1.0])
        stream._testHandleSSELine(": keepalive")   // поток жив
        XCTAssertEqual(stream.sseReconnectAttemptsForTest, 0)
        stream._testSSEDidComplete()
        XCTAssertEqual(delays.value.last, 0.5, "после живого потока обрыв снова начинает с короткой паузы")
    }

    func test_sseReconnect_neverStarted_doesNothing() {
        let (stream, delays, _, started) = makeReconnectingStream()
        stream._testSSEDidComplete()           // вид без окна не стартовал SSE
        XCTAssertTrue(delays.value.isEmpty)
        XCTAssertEqual(started.value, 0)
    }

    func test_sseReconnect_pendingBlockAfterViewReleased_doesNotReconnect() {
        var stream: TranslationStreamView? = nil
        var started: Box<Int>!
        var blocks: Box<[() -> Void]>!
        autoreleasepool {
            let made = makeReconnectingStream()
            stream = made.stream; started = made.started; blocks = made.blocks
            made.stream._testStartSSE()
            made.stream._testSSEDidComplete()
        }
        XCTAssertEqual(blocks.value.count, 1)
        stream = nil                            // вид освобождён до конца паузы
        blocks.value[0]()
        XCTAssertEqual(started.value, 1, "отложенный реконнект не оживляет освобождённый вид")
    }
}
