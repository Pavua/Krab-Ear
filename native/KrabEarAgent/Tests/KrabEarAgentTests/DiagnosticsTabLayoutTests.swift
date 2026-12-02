import XCTest
import AppKit
import Darwin
@testable import KrabEarAgent

@MainActor
final class DiagnosticsTabLayoutTests: XCTestCase {
    /// Без окна и viewDidLoad: нет показа панели, IPC-задач и таймера контроллера.
    func testSourceContract_cardsTableAndFiltersFitAtSupportedWidths() throws {
        let stderrText = try captureStderr {
            for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
                for width: CGFloat in [650, 860, 1280] {
                    let vc = DiagnosticsTabViewController(ipcClient: IPCClient(socketPath: "/nonexistent.sock"))
                    vc.loadView()
                    let root = vc.view
                    root.appearance = NSAppearance(named: appearanceName)
                    let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
                    host.addSubview(root)
                    NSLayoutConstraint.activate([
                        root.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                        root.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                        root.topAnchor.constraint(equalTo: host.topAnchor),
                        root.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                    ])
                    let severities = ["info", "warn", "error", "critical"]
                    vc.filteredErrors = severities.map {
                        KrabErrorPayload(severity: $0, component: "stt", code: "TEST_\($0)",
                                         message_user: "Тест", message_debug: "", timestamp: "2026-11-30T00:00:00Z")
                    }
                    let table = try XCTUnwrap(Self.descendants(of: root).compactMap { $0 as? NSTableView }.first)
                    table.reloadData()
                    host.layoutSubtreeIfNeeded()
                    table.sizeToFit()
                    host.layoutSubtreeIfNeeded()
                    let context = "\(width) pt / \(appearanceName.rawValue)"
                    XCTAssertEqual(root.bounds.width, width, accuracy: 1, context)
                    let cards = Self.descendants(of: root).compactMap { $0 as? ThemeCardView }
                    XCTAssertFalse(cards.isEmpty, context)
                    for card in cards {
                        assertFits(card, inside: root, context: context)
                        XCTAssertEqual(card.frame.width, width - 40, accuracy: 1, context)
                    }
                    let filters = try XCTUnwrap(Self.descendants(of: root).first {
                        $0.identifier?.rawValue == "diagnostics_filters"
                    })
                    assertFits(filters, inside: root, context: context)
                    for control in filters.subviews where control is NSControl {
                        assertFits(control, inside: filters, context: context)
                        XCTAssertGreaterThanOrEqual(control.frame.width, control.fittingSize.width - 1, context)
                    }
                    let scroll = try XCTUnwrap(table.enclosingScrollView)
                    assertFits(scroll, inside: root, context: context)
                    XCTAssertLessThanOrEqual(table.bounds.width, scroll.contentSize.width + 1, context)
                    let lastColumn = table.rect(ofColumn: table.numberOfColumns - 1)
                    XCTAssertLessThanOrEqual(lastColumn.maxX, scroll.contentSize.width + 1, context)
                    let columnIndex = table.column(withIdentifier: NSUserInterfaceItemIdentifier("severity"))
                    for (row, severity) in severities.enumerated() {
                        let word = KrabEarTheme.severityLabel(for: severity)
                        let chip = try XCTUnwrap(Self.descendants(of: filters).compactMap { $0 as? NSButton }.first {
                            $0.identifier?.rawValue == "chip_\(severity)"
                        })
                        XCTAssertEqual(chip.title, word)
                        XCTAssertEqual(chip.accessibilityLabel(), word)
                        let cell = try XCTUnwrap(table.view(atColumn: columnIndex, row: row,
                                                            makeIfNecessary: true) as? NSTableCellView)
                        cell.layoutSubtreeIfNeeded()
                        let label = try XCTUnwrap(cell.textField)
                        XCTAssertEqual(label.stringValue, word)
                        XCTAssertEqual(label.accessibilityLabel(), word)
                        XCTAssertEqual(cell.accessibilityLabel(), word)
                        XCTAssertNotNil(cell.imageView?.image)
                        XCTAssertGreaterThanOrEqual(label.font!.pointSize, KrabEarTheme.Typography.minimumPointSize)
                        XCTAssertGreaterThanOrEqual(label.bounds.width, label.intrinsicContentSize.width - 1, context)
                        assertFits(label, inside: cell, context: context)
                        cell.updateLayer()
                        XCTAssertEqual(cell.layer?.borderWidth, severity == "critical" ? 1 : 0)
                        let bold = NSFontManager.shared.traits(of: label.font!).contains(.boldFontMask)
                        XCTAssertEqual(bold, severity == "critical")
                    }
                    XCTAssertNil(root.window)
                }
            }
        }
        XCTAssertFalse(stderrText.contains("Unable to simultaneously satisfy"), stderrText)
        XCTAssertFalse(stderrText.contains("Conflicting constraints detected"), stderrText)
    }

    /// Окно 640 pt: со свёрнутой боковой панелью таблице остаётся ~496 pt, с полной — ~368 pt.
    /// Обычные ширины колонок (510 pt с зазорами) туда не помещались: «Действие» уезжала за край.
    func testJournalColumnPlan_fitsNarrowWidthsInOrder() {
        typealias Columns = DiagnosticsJournalColumns
        XCTAssertEqual(Columns.requiredWidth(Columns.candidates[0]), 510, "обычные ширины — замер Codex")
        XCTAssertEqual(Columns.plan(availableWidth: 586), Columns.Plan(hidden: [], compact: false))
        XCTAssertEqual(Columns.plan(availableWidth: 496), Columns.Plan(hidden: [], compact: true))
        XCTAssertEqual(Columns.plan(availableWidth: 368), Columns.Plan(hidden: ["component", "time"], compact: true))
        for width: CGFloat in [300, 368, 400, 462, 496, 509, 510, 716, 1008] {
            let plan = Columns.plan(availableWidth: width)
            XCTAssertFalse(plan.hidden.contains("action"), "\(width)")
            XCTAssertFalse(plan.hidden.contains("message"), "\(width)")
            XCTAssertFalse(plan.hidden.contains("severity"), "\(width)")
            if width >= 306 { XCTAssertLessThanOrEqual(Columns.requiredWidth(plan), width, "\(width)") }
        }
        XCTAssertEqual(Columns.messageDescription(message: "m", time: "12:00:00", component: "STT", hidden: []), "m")
        XCTAssertEqual(Columns.messageDescription(message: "m", time: "12:00:00", component: "STT",
                                                  hidden: ["component", "time"]), "12:00:00, STT: m")
    }

    /// Клип журнала в окне 640 pt по замеру Codex на реальной панели: свёрнутая боковая
    /// панель — 496 pt, полная — 368 pt. Тест задаёт именно ширину клипа: отступы вкладки
    /// на тестовом хосте и в приложении могут отличаться, а план выбирается по клипу.
    static let journalClipRail: CGFloat = 496
    static let journalClipFullSidebar: CGFloat = 368

    /// Ширина хоста, при которой клип журнала равен `clip`: отступы вкладки постоянны,
    /// их меряем на пробной ширине.
    private static func hostWidth(forClip clip: CGFloat, measure: (CGFloat) -> CGFloat) -> CGFloat {
        let probe: CGFloat = 800
        return clip + (probe - measure(probe))
    }

    /// Журнал отдельно от остальной вкладки: план колонок выбирается только по клипу.
    /// Вся вкладка на раннере CI не сжимается до клипа 368 pt (хост 432 → клип 448: держат
    /// прочие секции), поэтому такой тест падал и без дефекта журнала. Вёрстка вкладки
    /// целиком — в testSourceContract_cardsTableAndFiltersFitAtSupportedWidths.
    private static func hostJournal(_ scroll: NSScrollView, in host: NSView) {
        scroll.removeFromSuperview()
        host.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: host.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    /// Реальная таблица в окне 640 pt: последняя колонка в видимой области, спрятанные
    /// поля — в VoiceOver-метке сообщения. Проверяется только журнал (замер PR4), в клипе
    /// заданной ширины — см. hostJournal.
    func testJournalTable_fitsTabWidthOf640Window_railAndFullSidebar() throws {
        for (clipTarget, hiddenExpected) in [(Self.journalClipRail, Set<String>()),
                                             (Self.journalClipFullSidebar, Set(["component", "time"]))] {
            let vc = DiagnosticsTabViewController(ipcClient: IPCClient(socketPath: "/nonexistent.sock"))
            vc.loadView()
            vc.filteredErrors = [KrabErrorPayload(severity: "warn", component: "stt", code: "TEST_warn",
                                                  message_user: "Тест", message_debug: "",
                                                  timestamp: "2026-11-30T00:00:00Z")]
            let table = try XCTUnwrap(Self.descendants(of: vc.view).compactMap { $0 as? NSTableView }.first)
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            Self.hostJournal(scroll, in: host)
            let width = Self.hostWidth(forClip: clipTarget) { probe in
                host.setFrameSize(NSSize(width: probe, height: 600))
                host.layoutSubtreeIfNeeded()
                return scroll.contentView.bounds.width
            }
            host.setFrameSize(NSSize(width: width, height: 600))
            table.reloadData()
            host.layoutSubtreeIfNeeded()
            vc.fitJournalColumns()  // идемпотентно: путь через уведомление клипа уже мог применить план
            host.layoutSubtreeIfNeeded()

            let clip = scroll.contentView.bounds.width
            let context = "клип \(clip) pt (цель \(clipTarget), хост \(width))"
            XCTAssertEqual(clip, clipTarget, accuracy: 1, context)
            XCTAssertEqual(vc.journalColumnPlan?.hidden, hiddenExpected, context)
            let lastColumn = table.rect(ofColumn: table.numberOfColumns - 1)
            XCTAssertEqual(table.tableColumns.last?.identifier.rawValue, "action", context)
            XCTAssertLessThanOrEqual(lastColumn.maxX, scroll.contentSize.width + 1, context)
            XCTAssertLessThanOrEqual(table.bounds.width, scroll.contentSize.width + 1, context)
            let message = try XCTUnwrap(table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")))
            XCTAssertGreaterThanOrEqual(message.width, message.minWidth, context)

            let messageIndex = table.column(withIdentifier: NSUserInterfaceItemIdentifier("message"))
            let cell = try XCTUnwrap(table.view(atColumn: messageIndex, row: 0, makeIfNecessary: true)
                as? NSTableCellView, context)
            let label = cell.textField?.accessibilityLabel() ?? ""
            if hiddenExpected.isEmpty {
                XCTAssertFalse(label.contains("STT"), context)
            } else {
                XCTAssertTrue(label.contains("STT") && label.hasSuffix(": Тест"), "\(context): \(label)")
                // Время без дробных секунд читается как время, а не хвост строки «0:00:00Z».
                XCTAssertFalse(label.contains("Z,"), "\(context): \(label)")
            }
        }
    }

    /// Смена набора колонок (окно 640 pt: свёрнутая ↔ полная боковая панель) не сбрасывает
    /// выбранную строку и фокус таблицы; перерисовывается только «Сообщение». Замер Codex:
    /// полный reloadData() снимал выделение на каждом переходе.
    func testJournalColumnPlanChange_keepsSelectionAndFocus() throws {
        let vc = DiagnosticsTabViewController(ipcClient: IPCClient(socketPath: "/nonexistent.sock"))
        vc.loadView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = host
        let table = try XCTUnwrap(Self.descendants(of: vc.view).compactMap { $0 as? NSTableView }.first)
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        Self.hostJournal(scroll, in: host)
        func resize(_ width: CGFloat) -> CGFloat {
            window.setContentSize(NSSize(width: width, height: 600))
            host.layoutSubtreeIfNeeded()
            return scroll.contentView.bounds.width
        }
        let rail = Self.hostWidth(forClip: Self.journalClipRail, measure: resize)
        let full = Self.hostWidth(forClip: Self.journalClipFullSidebar, measure: resize)

        // 0 строк: смена плана не падает и прячет колонки.
        _ = resize(rail)
        vc.fitJournalColumns()
        XCTAssertEqual(vc.journalColumnPlan?.hidden, [], "клип \(scroll.contentView.bounds.width) pt")
        _ = resize(full)
        vc.fitJournalColumns()
        XCTAssertEqual(vc.journalColumnPlan?.hidden, ["component", "time"], "клип \(scroll.contentView.bounds.width) pt")
        _ = resize(rail)
        vc.fitJournalColumns()
        XCTAssertEqual(vc.journalColumnPlan?.hidden, [], "клип \(scroll.contentView.bounds.width) pt")

        vc.filteredErrors = ["info", "warn", "error"].map {
            KrabErrorPayload(severity: $0, component: "stt", code: "TEST_\($0)",
                             message_user: "Тест", message_debug: "", timestamp: "2026-11-30T00:00:00Z")
        }
        table.reloadData()
        host.layoutSubtreeIfNeeded()
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(window.makeFirstResponder(table))

        let messageIndex = table.column(withIdentifier: NSUserInterfaceItemIdentifier("message"))
        for (width, hidden) in [(full, Set(["component", "time"])), (rail, Set<String>()),
                                (full, Set(["component", "time"]))] {
            let clip = resize(width)
            vc.fitJournalColumns()
            let context = "клип \(clip) pt"
            XCTAssertEqual(vc.journalColumnPlan?.hidden, hidden, context)
            XCTAssertEqual(table.selectedRow, 1, "смена набора колонок сбросила выделение: \(context)")
            XCTAssertTrue(window.firstResponder === table, "смена набора колонок увела фокус: \(context)")
            let cell = try XCTUnwrap(table.view(atColumn: messageIndex, row: 1, makeIfNecessary: true)
                as? NSTableCellView, context)
            let label = cell.textField?.accessibilityLabel() ?? ""
            XCTAssertEqual(label.contains("STT"), !hidden.isEmpty, "\(context): \(label)")
        }
    }

    private func assertFits(_ view: NSView, inside root: NSView, context: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let rect = view.convert(view.bounds, to: root)
        XCTAssertGreaterThan(rect.width, 0, context, file: file, line: line)
        XCTAssertGreaterThan(rect.height, 0, context, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minX, -1, context, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxX, root.bounds.width + 1, context, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minY, -1, context, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxY, root.bounds.height + 1, context, file: file, line: line)
    }

    /// Файл вместо Pipe: большой лог Auto Layout не блокирует тест заполненным буфером.
    /// После восстановления stderr повторяем весь захват для диагностики CI даже при throw.
    private func captureStderr(_ body: () throws -> Void) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let output = try FileHandle(forWritingTo: url)
        let saved = dup(STDERR_FILENO)
        guard saved >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer {
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
            try? output.close()
            if let data = try? Data(contentsOf: url) { FileHandle.standardError.write(data) }
            try? FileManager.default.removeItem(at: url)
        }
        fflush(stderr)
        guard dup2(output.fileDescriptor, STDERR_FILENO) >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try body()
        fflush(stderr)
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }
}
