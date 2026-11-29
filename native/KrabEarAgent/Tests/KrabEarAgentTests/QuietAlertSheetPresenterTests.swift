import AppKit
import XCTest
@testable import KrabEarAgent

/// Шов показа sheet: прод по умолчанию — AppKit, тесты — тихий показчик,
/// и панель на тестовом IPC больше не выводит окно на экран.
@MainActor
final class QuietAlertSheetPresenterTests: XCTestCase {

    private var quiet: QuietAlertSheetPresenter!

    override func setUp() {
        super.setUp()
        quiet = QuietTestUI.install(in: self)
    }

    /// Глобальный показчик в тесте подменён; прод по умолчанию — AppKit (сверка исходника,
    /// чтобы не показывать настоящий sheet ради проверки).
    func test_defaultPresenter_isAppKit_andTestInstallsQuiet() {
        XCTAssertTrue(AlertSheetPresentation.presenter === quiet)
        let source = try? String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent/AlertHelpers.swift"), encoding: .utf8)
        XCTAssertTrue(source?.contains("static var presenter: AlertSheetPresenting = AppKitAlertSheetPresenter()") == true,
                      "прод по умолчанию обязан показывать sheet через AppKit")
    }

    func test_helpers_routeThroughPresenter_windowStaysHidden() async {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let alert = NSAlert()
        alert.messageText = "Проверка шва"
        var response: NSApplication.ModalResponse?? = .none
        presentAlertSheet(alert, for: window) { response = .some($0) }
        XCTAssertEqual(response, .some(nil), "тихий показчик отвечает nil, как ветка «нет окна»")

        showInfoSheet(window: window, title: "Инфо", body: "текст")
        let typed = await showInputSheet(window: window, title: "Ввод", message: "м")
        XCTAssertNil(typed)

        var panelResponse: NSApplication.ModalResponse?? = .none
        let panel = NSSavePanel()
        panel.title = "Сохранить"
        presentPanelSheet(panel, for: window) { panelResponse = .some($0) }
        XCTAssertEqual(panelResponse, .some(nil))

        // Поздние алерты словаря от панелей прошлых тестов тоже приходят сюда — отсеиваем.
        let mine: Set = ["Проверка шва", "Инфо", "Ввод"]
        XCTAssertEqual(quiet.alertTitles.filter(mine.contains), ["Проверка шва", "Инфо", "Ввод"])
        XCTAssertEqual(quiet.panelTitles, ["Сохранить"])
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(window.isVisible, "sheet вывел окно на экран")
    }

    /// Своё окно-sheet (отчёт встречи, шаги мастера) тоже идёт через шов.
    func test_windowSheet_routesThroughPresenter_parentStaysHidden() {
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 60),
                             styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.title = "Окно-sheet"
        var response: NSApplication.ModalResponse?? = .none
        AlertSheetPresentation.presenter.presentWindowSheet(sheet, for: parent) { response = .some($0) }
        XCTAssertEqual(response, .some(nil))
        XCTAssertEqual(quiet.windowSheetTitles, ["Окно-sheet"])
        XCTAssertNil(parent.attachedSheet)
        XCTAssertFalse(parent.isVisible, "sheet вывел окно на экран")
        XCTAssertFalse(sheet.isVisible)
    }

    /// Главный источник окон в прогоне: панель на несуществующем сокете показывает
    /// алерт словаря. С тихим показчиком окно панели остаётся скрытым.
    func test_panelOnDeadSocket_doesNotPutWindowOnScreen() throws {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        let controller = HistoryPanelController(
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
        let window = try XCTUnwrap(controller.window)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !quiet.alertTitles.contains("Пользовательский словарь") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(quiet.alertTitles.contains("Пользовательский словарь"),
                      "предусловие: алерт словаря дошёл до показчика (иначе тест ничего не доказывает)")
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(window.isVisible, "окно панели вышло на экран")
    }
}
