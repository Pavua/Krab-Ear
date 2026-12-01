import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 6h «Архив», второй проход: раскладка на 640 / 860 / 1280 в двух темах, состояния
/// «загрузка / пусто / ошибка» и подписи VoiceOver.
/// Без окон на экране: невидимое окно контроллера (как SettingsGroupLayoutTests), IPC — мёртвый сокет.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class ArchiveTabLayoutSourceContractTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = QuietTestUI.install(in: self)
    }

    private func makeController() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
    }

    private let entries = [
        ArchivedEntry(id: "a1", text: "Первая запись архива для проверки раскладки",
                      date: Date(timeIntervalSince1970: 1_790_000_000), sizeBytes: 1_048_576),
        ArchivedEntry(id: "a2", text: "Вторая", date: Date(timeIntervalSince1970: 1_790_100_000), sizeBytes: 2048),
    ]

    // MARK: - Поиск в иерархии без тестовых крючков

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func visibleTexts(in view: NSView) -> [String] {
        descendants(of: view).compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.stringValue }
    }

    private func visibleButton(_ title: String, in view: NSView) -> NSButton? {
        descendants(of: view).compactMap { $0 as? NSButton }
            .first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor }
    }

    private func visibleSpinner(in view: NSView) -> NSProgressIndicator? {
        descendants(of: view).compactMap { $0 as? NSProgressIndicator }
            .first { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func render(_ view: NSView) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
    }

    // MARK: - Раскладка

    /// Строка статистики, строка уведомления и таблица тянутся на ширину контента
    /// (раньше стек выравнивал по центру, и строки с собственной шириной висели посередине).
    func test_layout_childrenSpanContentWidth_640_860_1280_lightAndDark() throws {
        for width: CGFloat in [640, 860, 1280] {
            for dark in [false, true] {
                let name = "archive_\(Int(width))_\(dark ? "dark" : "light")"
                let controller = makeController()
                let window = try XCTUnwrap(controller.window)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                controller.selectPanelTab(.archive)
                let vc = try XCTUnwrap(controller.archiveVC)
                vc.apply(listOutcome: .items(entries))
                vc.apply(restoreOutcome: .complete(restored: ["a0"]))
                window.setContentSize(NSSize(width: width, height: 760))
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.layoutSubtreeIfNeeded()

                for pass in ["до отрисовки", "после отрисовки"] {
                    if pass == "после отрисовки" {
                        render(vc.view)
                        window.contentView?.layoutSubtreeIfNeeded()
                    }
                    let scroll = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSScrollView }
                        .first { $0.documentView is NSTableView }, "\(name): нет таблицы")
                    let stack = try XCTUnwrap(scroll.superview as? NSStackView, "\(name): таблица вне стека")
                    let content = stack.frame.width - stack.edgeInsets.left - stack.edgeInsets.right
                    XCTAssertEqual(window.contentView?.frame.width ?? 0, width, accuracy: 1, "\(name): окно распёрло")
                    XCTAssertGreaterThan(content, 300, "\(name) \(pass): контент схлопнулся")
                    XCTAssertLessThanOrEqual(vc.view.frame.maxX, width + 1, "\(name) \(pass): вкладка шире окна")
                    let visible = stack.arrangedSubviews.filter { !$0.isHidden }
                    XCTAssertGreaterThanOrEqual(visible.count, 3, "\(name): ждём статистику, уведомление и таблицу")
                    for child in visible {
                        // Выравнивающий прямоугольник (его задают констрейнты): у NSTextField рамка шире на 2+2 pt.
                        let rect = child.alignmentRect(forFrame: child.frame)
                        XCTAssertEqual(rect.width, content, accuracy: 1,
                                       "\(name) \(pass): \(type(of: child)) не тянется на ширину контента")
                        XCTAssertEqual(rect.minX, stack.edgeInsets.left, accuracy: 1,
                                       "\(name) \(pass): \(type(of: child)) не прижат к левому краю")
                    }
                }
            }
        }
    }

    /// Блок состояния (ошибка) центрирован во вкладке и не выходит за её края на 640.
    func test_stateBlock_staysInsideNarrowWindow() throws {
        let controller = makeController()
        let window = try XCTUnwrap(controller.window)
        controller.selectPanelTab(.archive)
        let vc = try XCTUnwrap(controller.archiveVC)
        vc.apply(listOutcome: .unavailable)
        window.setContentSize(NSSize(width: 640, height: 760))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        let retry = try XCTUnwrap(visibleButton("Повторить", in: vc.view), "ошибка первой загрузки без «Повторить»")
        let frame = retry.convert(retry.bounds, to: vc.view)
        XCTAssertGreaterThanOrEqual(frame.minX, 0)
        XCTAssertLessThanOrEqual(frame.maxX, vc.view.bounds.width)
        XCTAssertEqual(frame.midX, vc.view.bounds.midX, accuracy: 2, "блок состояния не по центру вкладки")
    }

    // MARK: - Состояния

    func test_beforeFirstLoad_showsLoadingNotEmpty_andSpinnerOnlyAfterDelay() {
        let vc = ArchiveTabViewController()
        _ = vc.view
        XCTAssertFalse(visibleTexts(in: vc.view).contains("Архив пуст"),
                       "до первого ответа архив не «пуст» — он ещё грузится")
        XCTAssertNil(visibleSpinner(in: vc.view), "быстрый ответ не должен мигать индикатором")
        // Значение задержки — детерминированно (таймерная проверка «ещё скрыт через 50 мс» флакает под нагрузкой CI).
        XCTAssertGreaterThanOrEqual(PanelStateView.loadingRevealDelay, 0.1, "без задержки быстрый ответ мигает")
        XCTAssertLessThanOrEqual(PanelStateView.loadingRevealDelay, 0.3, "долгая загрузка не должна выглядеть зависанием")
        settle(0.35)
        XCTAssertNotNil(visibleSpinner(in: vc.view), "долгая загрузка показывает индикатор")
        XCTAssertTrue(visibleTexts(in: vc.view).contains("Загружаю архив…"))
    }

    func test_firstLoadFailure_showsErrorWithRetry_insteadOfEmpty() throws {
        let vc = ArchiveTabViewController()
        var reloads = 0
        vc.ipcProvider = { reloads += 1; return nil }
        _ = vc.view
        vc.apply(listOutcome: .unavailable)
        let texts = visibleTexts(in: vc.view)
        XCTAssertFalse(texts.contains("Архив пуст"), "сбой загрузки ≠ пустой архив")
        XCTAssertTrue(texts.contains("Не удалось загрузить архив"), "что случилось")
        XCTAssertTrue(texts.contains { $0.contains("повторите") }, "что делать")
        let retry = try XCTUnwrap(visibleButton("Повторить", in: vc.view))
        retry.performClick(nil)
        XCTAssertEqual(reloads, 1, "«Повторить» перечитывает архив")
        // Канала нет — запроса не было: ошибка остаётся, а не вечное «Загружаю архив…».
        XCTAssertNotNil(visibleButton("Повторить", in: vc.view), "без запроса нельзя уходить в «загружаю»")
        XCTAssertFalse(visibleTexts(in: vc.view).contains("Загружаю архив…"))
    }

    func test_retryWithChannel_showsLoadingAgain() throws {
        let vc = ArchiveTabViewController()
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        vc.ipcProvider = { ipc }
        _ = vc.view
        vc.apply(listOutcome: .unavailable)
        try XCTUnwrap(visibleButton("Повторить", in: vc.view)).performClick(nil)
        XCTAssertNil(visibleButton("Повторить", in: vc.view), "запрос ушёл — блок ошибки снят")
        settle(0.35)
        // Мёртвый сокет ответит сбоем, и ошибка вернётся; до этого — «загружаю» либо снова ошибка, но не «пусто».
        XCTAssertFalse(visibleTexts(in: vc.view).contains("Архив пуст"))
    }

    func test_failureAfterSuccessfulLoad_keepsListAndSaysSo() {
        let vc = ArchiveTabViewController()
        _ = vc.view
        vc.apply(listOutcome: .items(entries))
        vc.apply(listOutcome: .unavailable)
        XCTAssertNil(visibleButton("Повторить", in: vc.view), "прежний список остаётся, блока ошибки нет")
        XCTAssertEqual(vc.noticeTextForTesting, "Не удалось загрузить архив. Показан прежний список.")
        XCTAssertEqual(vc.archivedItems.count, 2)
    }

    func test_loadedEmpty_showsEmpty() {
        let vc = ArchiveTabViewController()
        _ = vc.view
        vc.apply(listOutcome: .items([]))
        XCTAssertTrue(visibleTexts(in: vc.view).contains("Архив пуст"))
        XCTAssertNil(visibleSpinner(in: vc.view))
    }

    func test_privacy_winsOverLoading() {
        let vc = ArchiveTabViewController()
        _ = vc.view
        vc.apply(listOutcome: .privacyBlocked)
        let texts = visibleTexts(in: vc.view)
        XCTAssertTrue(texts.contains("Недоступно в приватном режиме"))
        XCTAssertFalse(texts.contains("Загружаю архив…"))
        XCTAssertFalse(texts.contains("Архив пуст"))
    }

    // MARK: - VoiceOver

    func test_restoreButton_namesItsRecord_andStatsReadAsWords() throws {
        let vc = ArchiveTabViewController()
        _ = vc.view
        vc.apply(listOutcome: .items(entries))
        let table = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTableView }.first)
        let row = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let button = try XCTUnwrap(descendants(of: row).compactMap { $0 as? NSButton }.first)
        let label = button.accessibilityLabel() ?? ""
        XCTAssertTrue(label.hasPrefix("Восстановить запись"), "одинаковые «Восстановить» неразличимы на слух: \(label)")
        XCTAssertTrue(label.contains("Первая запись"), "подпись называет запись: \(label)")

        let stats = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }
            .first { $0.stringValue.contains("записей |") })
        let statsLabel = stats.accessibilityLabel() ?? ""
        XCTAssertFalse(statsLabel.contains("|"), "разделитель «|» VoiceOver читает как символ: \(statsLabel)")
        XCTAssertTrue(statsLabel.contains("2 записей") || statsLabel.contains("2 записи"), statsLabel)
    }
}
