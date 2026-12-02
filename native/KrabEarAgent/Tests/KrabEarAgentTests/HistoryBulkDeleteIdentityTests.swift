import AppKit
import XCTest
@testable import KrabEarAgent

/// Массовое удаление истории: подтверждение относится к записям (ID), выбранным ДО диалога,
/// а не к позициям строк. Пока открыт диалог, список может перестроиться (перечитывание,
/// новая страница, фильтр) — под старыми индексами окажутся другие записи.
///
/// Реальный контроллер, окно не показывается (borderless, не выводится на экран), диалог
/// перехватывает скриптуемый показчик sheet, IPC — шов `historyIPCCall`. Реальных удалений нет.
@MainActor
// XCTest вызывает синхронные lifecycle hooks вне actor-аннотации;
// всё изменяемое состояние этого финального класса защищено MainActor.
final class HistoryBulkDeleteIdentityTests: XCTestCase, @unchecked Sendable {

    private var presenter: ScriptedSheetPresenter!

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
            let scripted = ScriptedSheetPresenter()
            AlertSheetPresentation.presenter = scripted
            presenter = scripted
        }
    }

    // MARK: - Инфраструктура

    private func makeController(_ ipc: DeleteRecordingIPC) -> HistoryPanelController {
        let client = IPCClient(socketPath: "/unused", socketProvider: BulkDeleteNoopProvider())
        let controller = HistoryPanelController(
            ipcClient: client, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: client),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {},
            // Окно нужно уже в init: без contentView setupUI() выходит раньше и не подключает
            // dataSource таблицы. Тогда выделение молча не срабатывает, и onBulkDelete уходит
            // в ветку «ничего не выбрано» — сценарий не проверяет удаление. На экран не выводится.
            windowFactory: {
                NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 860, height: 820),
                    styleMask: [.borderless], backing: .buffered, defer: true
                )
            }
        )
        controller.historyIPCCall = { method, params in try ipc.perform(method, params) }
        XCTAssertTrue((controller.tableView.dataSource as AnyObject?) === controller, "стенд: таблица без dataSource")
        return controller
    }

    private func show(_ ids: [String], in controller: HistoryPanelController) {
        controller.items = BulkDeleteTestItems.make(ids)
        controller.tableView.reloadData()
        XCTAssertEqual(controller.tableView.numberOfRows, ids.count, "стенд: таблица не показывает строки")
    }

    private func select(_ rows: [Int], in controller: HistoryPanelController) {
        controller.tableView.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        XCTAssertEqual(controller.tableView.selectedRowIndexes, IndexSet(rows), "стенд: строки не выделены")
    }

    private func ids(_ controller: HistoryPanelController) -> [String] {
        controller.items.map { $0.id }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static let confirmTitle = "Удалить выбранные записи?"
    private static let outcomeTitle = "Удаление записей"

    // MARK: - 1. Перестановка A,B → B,A под открытым диалогом

    func test_reorderWhileConfirming_deletesOnlyOriginallySelectedRecord() {
        let ipc = DeleteRecordingIPC { _ in ["ok": true, "result": ["deleted": true]] }
        let controller = makeController(ipc)
        show(["A", "B"], in: controller)
        select([0], in: controller)

        controller.onBulkDelete()
        XCTAssertTrue(presenter.isPending(Self.confirmTitle))

        // Пока открыт диалог, список перечитался в другом порядке; строка 0 теперь B.
        show(["B", "A"], in: controller)
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))

        XCTAssertEqual(ids(controller), ["B"], "оптимистично скрыта не та запись")
        XCTAssertTrue(waitUntil { ipc.deletedIDs.count == 1 })
        settle()
        XCTAssertEqual(ipc.deletedIDs, ["A"], "удаление ушло не за подтверждённой записью")
    }

    // MARK: - 2. Запись исчезла из текущего снимка; отмена; контроль

    func test_selectedRecordVanishedWhileConfirming_neverSubstitutesNeighbour() {
        let ipc = DeleteRecordingIPC { _ in ["ok": true, "result": ["deleted": true]] }
        let controller = makeController(ipc)
        show(["A", "B"], in: controller)
        select([0], in: controller)

        controller.onBulkDelete()
        show(["B"], in: controller)
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))
        XCTAssertTrue(waitUntil { ipc.deletedIDs.count == 1 })
        settle()

        XCTAssertFalse(ipc.deletedIDs.contains("B"), "удалена соседняя запись: \(ipc.deletedIDs)")
        XCTAssertEqual(ids(controller), ["B"], "соседняя строка скрыта")
        // Пустой журнал тоже «все равны A»: требуем само удаление подтверждённой записи.
        XCTAssertEqual(ipc.deletedIDs, ["A"], "подтверждённая A должна уйти на удаление ровно один раз")
    }

    func test_cancelledConfirmation_sendsNoRequests() {
        let ipc = DeleteRecordingIPC { _ in ["ok": true, "result": ["deleted": true]] }
        let controller = makeController(ipc)
        show(["A", "B"], in: controller)
        select([0], in: controller)

        controller.onBulkDelete()
        show(["B", "A"], in: controller)
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertSecondButtonReturn))
        settle()

        XCTAssertEqual(ipc.deletedIDs, [])
        XCTAssertEqual(ids(controller), ["B", "A"])
    }

    func test_controlWithoutReorder_deletesSelectedRecordExactlyOnce() {
        let ipc = DeleteRecordingIPC { _ in ["ok": true, "result": ["deleted": true]] }
        let controller = makeController(ipc)
        show(["A", "B"], in: controller)
        select([0], in: controller)

        controller.onBulkDelete()
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))

        XCTAssertEqual(ids(controller), ["B"])
        XCTAssertTrue(waitUntil { ipc.deletedIDs.count == 1 })
        settle()
        XCTAssertEqual(ipc.deletedIDs, ["A"])
        XCTAssertFalse(presenter.titles.contains(Self.outcomeTitle), "успех без оговорок не требует алерта")
    }

    // MARK: - 3. Отказ и частичный итог в одном пакете; неизвестный исход

    func test_refusedAndIncompleteInOneBatch_reportsBothAndDoesNotClaimReloadFinished() {
        let ipc = DeleteRecordingIPC { id in
            switch id {
            case "A": return ["ok": true, "result": ["deleted": false]]
            default: return ["ok": true, "result": ["deleted": true, "complete": false, "reason": "semantic"]]
            }
        }
        let controller = makeController(ipc)
        show(["A", "B"], in: controller)
        select([0, 1], in: controller)

        controller.onBulkDelete()
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))
        XCTAssertTrue(waitUntil { presenter.body(of: Self.outcomeTitle) != nil })

        let body = presenter.body(of: Self.outcomeTitle) ?? ""
        XCTAssertTrue(body.contains("не удалил: 1"), body)
        XCTAssertTrue(body.contains("очищены не полностью: 1"), body)
        XCTAssertTrue(body.contains("перечитывается"), body)
        XCTAssertFalse(body.contains("Список обновлён"), "перечитывание ещё не завершилось: \(body)")
        XCTAssertTrue(waitUntil { ipc.count("get_history_page") >= 1 }, "отказ должен перечитать список")
        XCTAssertEqual(ipc.deletedIDs.sorted(), ["A", "B"])
    }

    func test_unknownOutcome_isNeitherSuccessNorRefusal_andIsNotRetried() {
        let ipc = DeleteRecordingIPC { _ in throw IPCError.timeout }
        let controller = makeController(ipc)
        show(["A", "B"], in: controller)
        select([0], in: controller)

        controller.onBulkDelete()
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))
        XCTAssertTrue(waitUntil { presenter.body(of: Self.outcomeTitle) != nil })
        settle()

        let body = presenter.body(of: Self.outcomeTitle) ?? ""
        XCTAssertTrue(body.contains("неизвестен"), body)
        XCTAssertFalse(body.contains("Не удалось удалить"), "неизвестный исход назван отказом: \(body)")
        XCTAssertFalse(body.contains("Записей удалено"), "неизвестный исход назван успехом: \(body)")
        XCTAssertEqual(ipc.deletedIDs, ["A"], "мутацию с неизвестным итогом повторять нельзя")
    }

    // MARK: - 4. Выбраны A и C, порядок меняется

    func test_twoSelectedRecordsReordered_sendsExactlyOriginalIDsOnce() {
        let ipc = DeleteRecordingIPC { _ in ["ok": true, "result": ["deleted": true]] }
        let controller = makeController(ipc)
        show(["A", "B", "C"], in: controller)
        select([0, 2], in: controller)

        controller.onBulkDelete()
        // Строки 0 и 2 теперь B и A.
        show(["B", "C", "A"], in: controller)
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))

        XCTAssertEqual(ids(controller), ["B"], "соседняя B должна остаться")
        XCTAssertTrue(waitUntil { ipc.deletedIDs.count >= 2 })
        settle()
        XCTAssertEqual(ipc.deletedIDs.sorted(), ["A", "C"])
    }

    func test_twoSelectedRecordsControl_sendsSameIDs() {
        let ipc = DeleteRecordingIPC { _ in ["ok": true, "result": ["deleted": true]] }
        let controller = makeController(ipc)
        show(["A", "B", "C"], in: controller)
        select([0, 2], in: controller)

        controller.onBulkDelete()
        XCTAssertTrue(presenter.respond(to: Self.confirmTitle, with: .alertFirstButtonReturn))

        XCTAssertEqual(ids(controller), ["B"])
        XCTAssertTrue(waitUntil { ipc.deletedIDs.count >= 2 })
        settle()
        XCTAssertEqual(ipc.deletedIDs.sorted(), ["A", "C"])
    }

    // MARK: - Классификация исхода и текст итога (чистая логика)

    func test_deleteErrorClassification_afterSendIsUnknown_beforeDeliveryIsRefusal() {
        for error in [IPCError.writeFailed, .readFailed, .timeout, .invalidResponse] {
            XCTAssertTrue(HistoryPanelController.historyDeleteErrorIsUnknown(error), "\(error)")
        }
        for error in [IPCError.socketCreateFailed(errno: 2), .socketConnectFailed("x"), .backendError("x")] {
            XCTAssertFalse(HistoryPanelController.historyDeleteErrorIsUnknown(error), "\(error)")
        }
        XCTAssertFalse(HistoryPanelController.historyDeleteErrorIsUnknown(BulkDeleteTestError.other))
    }

    func test_answerWithoutDeletedFlag_isUnknown_okFalseIsRefusal() {
        let ipc = DeleteRecordingIPC { id in
            if id == "A" {
                let empty: [String: Any] = [:]
                return ["ok": true, "result": empty]
            }
            return ["ok": false, "error": "x"]
        }
        let controller = makeController(ipc)
        let box = BulkDeleteOutcomeBox()
        controller.deleteHistoryItemsAsync(ids: ["A", "B"]) { box.value = $0 }
        XCTAssertTrue(waitUntil { box.value != nil })
        XCTAssertEqual(box.value?.unknownIDs, ["A"])
        XCTAssertEqual(box.value?.failedIDs, ["B"])
    }

    func test_outcomeMessage_allCleanDeletes_needsNoAlert() {
        XCTAssertNil(HistoryPanelController.historyDeleteOutcomeMessage(HistoryDeleteOutcome(), requested: 3))
    }

    func test_outcomeMessage_incompleteOnly_doesNotMentionReload() {
        let text = HistoryPanelController.historyDeleteOutcomeMessage(
            HistoryDeleteOutcome(incompleteIDs: ["B"]), requested: 2) ?? ""
        XCTAssertTrue(text.contains("очищены не полностью: 1"), text)
        XCTAssertFalse(text.contains("перечитывается"), text)
        XCTAssertFalse(text.contains("Подтверждено удаление"), text)
    }

    func test_outcomeMessage_mixedBatch_listsEachCategorySeparately() {
        let outcome = HistoryDeleteOutcome(failedIDs: ["A"], incompleteIDs: ["B"], unknownIDs: ["C"])
        let text = HistoryPanelController.historyDeleteOutcomeMessage(outcome, requested: 4) ?? ""
        XCTAssertTrue(text.contains("Подтверждено удаление: 2 из 4"), text)
        XCTAssertTrue(text.contains("не удалил: 1"), text)
        XCTAssertTrue(text.contains("очищены не полностью: 1"), text)
        XCTAssertTrue(text.contains("результат неизвестен"), text)
        XCTAssertTrue(text.contains("перечитывается"), text)
    }
}

// MARK: - Тестовые заглушки

private enum BulkDeleteTestError: Error { case other }

/// Коробка для результата из @Sendable-замыкания (все обращения — на main).
private final class BulkDeleteOutcomeBox: @unchecked Sendable {
    var value: HistoryDeleteOutcome?
}

/// Показчик sheet, который не показывает окна: запоминает алерты и держит их ответ,
/// пока тест не «нажмёт» кнопку через `respond`.
@MainActor
private final class ScriptedSheetPresenter: AlertSheetPresenting {
    private var shown: [(title: String, body: String)] = []
    private var pending: [(title: String, completion: (NSApplication.ModalResponse?) -> Void)] = []

    var titles: [String] { shown.map { $0.title } }

    func body(of title: String) -> String? {
        shown.last { $0.title == title }?.body
    }

    func isPending(_ title: String) -> Bool {
        pending.contains { $0.title == title }
    }

    /// Отвечает на первый ожидающий диалог с этим заголовком.
    func respond(to title: String, with response: NSApplication.ModalResponse) -> Bool {
        guard let index = pending.firstIndex(where: { $0.title == title }) else { return false }
        let entry = pending.remove(at: index)
        entry.completion(response)
        return true
    }

    func presentAlert(_ alert: NSAlert, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        shown.append((alert.messageText, alert.informativeText))
        pending.append((alert.messageText, completion))
    }

    func presentPanel(_ panel: NSSavePanel, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        completion(nil)
    }

    func presentWindowSheet(_ sheet: NSWindow, for parent: NSWindow,
                            completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        completion(nil)
    }
}

/// IPC удаления: журналирует ID запросов `delete_history_item`, ответ задаёт тест.
/// Перечитывание (`get_history_page`) отдаёт пустую страницу.
private final class DeleteRecordingIPC: @unchecked Sendable {
    typealias DeleteHandler = @Sendable (String) throws -> [String: Any]

    private let lock = NSLock()
    private let onDelete: DeleteHandler
    private var deleted: [String] = []
    private var methods: [String] = []

    init(_ onDelete: @escaping DeleteHandler) { self.onDelete = onDelete }

    var deletedIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return deleted
    }

    func count(_ method: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return methods.filter { $0 == method }.count
    }

    func perform(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        lock.lock()
        methods.append(method)
        lock.unlock()
        switch method {
        case "delete_history_item":
            let id = (params["id"] as? String) ?? ""
            lock.lock()
            deleted.append(id)
            lock.unlock()
            return try onDelete(id)
        case "get_history_page":
            return ["ok": true, "result": ["items": [[String: Any]]()]]
        default:
            throw IPCError.socketConnectFailed("test")
        }
    }
}

private enum BulkDeleteTestItems {
    static func make(_ ids: [String]) -> [HistoryItem] {
        ids.compactMap { HistoryItem(payload: ["id": $0, "ts": "2026-12-01T10:00:00Z", "text": "t-\($0)"]) }
    }
}

/// Провайдер для async-пути IPCClient: контроллеру нужен только валидный клиент.
private struct BulkDeleteNoopProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(
            request: Array(payload), into: #"{"ok":true,"result":{}}"#)
        return Data((response + "\n").utf8)
    }
}
