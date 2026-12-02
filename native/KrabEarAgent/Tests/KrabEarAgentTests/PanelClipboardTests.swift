import AppKit
import XCTest
@testable import KrabEarAgent

/// Копирование из панелей: «скопировано» только после подтверждённой записи, сбой виден.
/// Общий буфер обмена не трогается: оба шва `PanelClipboard` заменены.
@MainActor
final class PanelClipboardTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = QuietTestUI.install(in: self)
    }

    @MainActor
    private final class Spy {
        var accepts: Bool
        var writes: [String] = []
        var messages: [String] = []

        init(accepts: Bool) { self.accepts = accepts }

        var clipboard: PanelClipboard {
            PanelClipboard(write: { text in
                self.writes.append(text)
                return self.accepts
            }, notify: { message in
                self.messages.append(message)
            })
        }
    }

    func test_failedWrite_reportsFailureInsteadOfSuccess() {
        let spy = Spy(accepts: false)
        XCTAssertFalse(spy.clipboard.copy("текст", success: "Скопировано"))
        XCTAssertEqual(spy.messages, [PanelClipboard.failureText])
    }

    func test_confirmedWrite_showsSuccessOnlyWhenAsked() {
        let spy = Spy(accepts: true)
        XCTAssertTrue(spy.clipboard.copy("один"))
        XCTAssertTrue(spy.messages.isEmpty)
        XCTAssertTrue(spy.clipboard.copy("два", success: "Скопировано"))
        XCTAssertEqual(spy.messages, ["Скопировано"])
        XCTAssertEqual(spy.writes, ["один", "два"])
    }

    func test_summaryBody_matchesWriteResult() {
        XCTAssertTrue(PanelClipboard.summaryAlertBody(text: "итог", copied: true).contains("Скопировано в буфер"))
        let failed = PanelClipboard.summaryAlertBody(text: "итог", copied: false)
        XCTAssertFalse(failed.contains("Скопировано"))
        XCTAssertTrue(failed.contains("Не удалось записать"))
    }

    func test_historyCopyActions_reportFailedWrite() throws {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        let controller = HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
        let spy = Spy(accepts: false)
        controller.panelClipboard = spy.clipboard
        let item = try XCTUnwrap(HistoryItem(payload: [
            "id": "c1", "ts": "2026-12-02 10:00", "text": "текст",
            "source_text": "оригинал", "translated_text": "перевод",
        ]))
        controller.items = [item]
        controller.tableView.reloadData()
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        controller.onCopy()
        controller.onCopyOriginal()
        controller.onCopyTranslation()

        XCTAssertEqual(spy.writes, ["текст", "оригинал", "перевод"])
        XCTAssertEqual(spy.messages, Array(repeating: PanelClipboard.failureText, count: 3))
    }

    func test_quickCaptureCopy_doesNotSayCopiedWhenWriteFails() {
        let panel = QuickCapturePanelController()
        let spy = Spy(accepts: false)
        panel.clipboard = spy.clipboard
        panel.copyToClipboard("заметка")
        XCTAssertEqual(spy.messages, [PanelClipboard.failureText])
    }

    /// Новые прямые записи в общий буфер из этих файлов вернули бы ложное «скопировано».
    func test_sourceContract_panelCopySitesUseSharedHelper() throws {
        for name in ["HistoryPanelController+History.swift", "HistoryPanelController+HistoryEnhancements.swift",
                     "HistoryPanelController.swift", "QuickCapturePanelController.swift"] {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/KrabEarAgent/\(name)")
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(source.contains("NSPasteboard.general.setString"), "\(name): запись мимо PanelClipboard")
        }
    }
}
