import AppKit
import XCTest
@testable import KrabEarAgent

/// K3: пагинация истории. Реальный контроллер без NSWindow и без живого backend:
/// IPC страницы/статистики/удаления подменяется швом `historyIPCCall` (sync `IPCClient.call`
/// провайдер сокета не использует), ответы можно задерживать семафором.
@MainActor
// XCTest вызывает синхронные lifecycle hooks вне actor-аннотации;
// всё изменяемое состояние этого финального класса защищено MainActor.
final class HistoryPagingK3Tests: XCTestCase, @unchecked Sendable {

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
        }
    }

    // MARK: - Инфраструктура

    private func makeController(_ ipc: ScriptedHistoryIPC) -> HistoryPanelController {
        let client = IPCClient(socketPath: "/unused", socketProvider: HistoryNoopProvider())
        let controller = HistoryPanelController(
            ipcClient: client, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: client),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        controller.historyIPCCall = { method, params in try ipc.perform(method, params) }
        return controller
    }

    /// Крутит main run loop, пока условие не выполнится или не истечёт таймаут.
    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// Даёт «лишним» запросам время появиться: проверки вида «запроса не было».
    private func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func loadFirstPage(_ controller: HistoryPanelController, expectedItems: Int) {
        controller.loadInitial()
        XCTAssertTrue(waitUntil { controller.items.count == expectedItems && !controller.historyPageInFlight })
    }

    private func emptyTitle(_ controller: HistoryPanelController) -> String? {
        if case .empty(let title, _)? = controller.recentDictations.state { return title }
        return nil
    }

    // MARK: - EAR-01: «Загрузить всё» не повторяет страницу при ошибке

    func test_loadAll_stopsOnPageError_withoutRepeatingCursorOrLimitAlert() {
        let ipc = ScriptedHistoryIPC { method, params in
            guard method == "get_history_page" else { throw HistoryTestError.refused }
            if params["cursor"] is NSNull { return historyPage(["a", "b"], next: "c1") }
            throw HistoryTestError.refused
        }
        let controller = makeController(ipc)
        loadFirstPage(controller, expectedItems: 2)

        controller.onLoadAll()
        XCTAssertTrue(waitUntil { controller.historyLoadFailed })
        settle()

        XCTAssertEqual(ipc.count("get_history_page", cursor: "c1"), 1, "та же страница запрошена повторно")
        XCTAssertEqual(controller.nextCursor, "c1", "при сбое курсор не должен меняться")
        XCTAssertEqual(controller.items.count, 2)
        XCTAssertFalse(controller.historyLoadAllActive, "цепочка должна завершиться")
        XCTAssertFalse(controller.historyPageInFlight)
        XCTAssertTrue(controller.loadMoreButton.isEnabled, "после сбоя можно повторить вручную")
        let status = controller.historyStatusLabel.stringValue
        XCTAssertTrue(status.contains("Не удалось"), "статус не называет ошибку: \(status)")
    }

    // MARK: - EAR-02: цепочка не переходит на курсор новой выборки

    func test_loadAll_doesNotContinueOnNewSelection_afterStaleResponse() {
        let gate = DispatchSemaphore(value: 0)
        let ipc = ScriptedHistoryIPC { method, params in
            guard method == "get_history_page" else { throw HistoryTestError.refused }
            if params["cursor"] is NSNull { return historyPage(["a"], next: "c1") }
            if (params["cursor"] as? String) == "c1" {
                _ = gate.wait(timeout: .now() + 5)
                return historyPage(["b"], next: "c2")
            }
            throw HistoryTestError.refused
        }
        let controller = makeController(ipc)
        loadFirstPage(controller, expectedItems: 1)

        controller.onLoadAll()
        XCTAssertTrue(waitUntil { ipc.count("get_history_page", cursor: "c1") == 1 })

        // Пользователь сменил выборку, пока ответ старой цепочки в пути.
        ipc.setHandler { method, params in
            guard method == "get_history_page" else { throw HistoryTestError.refused }
            if params["cursor"] is NSNull { return historyPage(["x"], next: "n1") }
            if (params["cursor"] as? String) == "n1" { return historyPage(["y"], next: nil) }
            throw HistoryTestError.refused
        }
        controller.loadInitial()
        XCTAssertTrue(waitUntil { controller.items.map { $0.id } == ["x"] && controller.nextCursor == "n1" })

        gate.signal() // запоздалый ответ старой выборки
        settle(0.4)

        XCTAssertEqual(ipc.count("get_history_page", cursor: "n1"), 0, "старая цепочка догружает чужую выборку")
        XCTAssertEqual(controller.items.map { $0.id }, ["x"])
        XCTAssertEqual(controller.nextCursor, "n1")
        XCTAssertFalse(controller.historyLoadAllActive)
    }

    // MARK: - EAR-03: параллельные запросы страницы

    func test_parallelLoadMoreAndLoadAll_issueSingleRequestAndNoDuplicates() {
        let gate = DispatchSemaphore(value: 0)
        let ipc = ScriptedHistoryIPC { method, params in
            guard method == "get_history_page" else { throw HistoryTestError.refused }
            if params["cursor"] is NSNull { return historyPage(["a", "b"], next: "c1") }
            if (params["cursor"] as? String) == "c1" {
                _ = gate.wait(timeout: .now() + 5)
                return historyPage(["c", "d"], next: nil)
            }
            throw HistoryTestError.refused
        }
        let controller = makeController(ipc)
        loadFirstPage(controller, expectedItems: 2)

        controller.onLoadMore()
        XCTAssertTrue(waitUntil { ipc.count("get_history_page", cursor: "c1") == 1 })
        XCTAssertFalse(controller.loadMoreButton.isEnabled, "кнопка должна быть недоступна, пока запрос в полёте")
        controller.onLoadMore()
        controller.onLoadAll()
        settle(0.2)
        XCTAssertEqual(ipc.count("get_history_page", cursor: "c1"), 1, "второй запрос с тем же курсором")

        gate.signal()
        XCTAssertTrue(waitUntil { controller.items.count == 4 && !controller.historyPageInFlight })
        settle()
        XCTAssertEqual(controller.items.map { $0.id }, ["a", "b", "c", "d"])
        XCTAssertNil(controller.nextCursor)
        XCTAssertFalse(controller.loadMoreButton.isEnabled)
    }

    func test_appendPage_skipsItemsAlreadyShown() {
        let ipc = ScriptedHistoryIPC { method, params in
            guard method == "get_history_page" else { throw HistoryTestError.refused }
            if params["cursor"] is NSNull { return historyPage(["a", "b"], next: "c1") }
            return historyPage(["b", "c"], next: nil)
        }
        let controller = makeController(ipc)
        loadFirstPage(controller, expectedItems: 2)

        controller.onLoadMore()
        XCTAssertTrue(waitUntil { controller.items.count == 3 && !controller.historyPageInFlight })
        XCTAssertEqual(controller.items.map { $0.id }, ["a", "b", "c"])
    }

    // MARK: - EAR-04/05: подсказка про фильтры

    func test_emptySearch_doesNotLoadUnfilteredFallbackPage() {
        let ipc = ScriptedHistoryIPC { method, _ in
            switch method {
            case "search_history": return historyPage([], next: nil)
            case "get_history_stats": return ["ok": true, "result": ["active_count": 5, "total_bytes": 10]]
            case "get_history_page": return historyPage(["p1", "p2", "p3", "p4", "p5"], next: nil)
            default: throw HistoryTestError.refused
            }
        }
        let controller = makeController(ipc)
        controller.currentQuery = "zzz"
        controller.loadInitial()

        XCTAssertTrue(waitUntil { controller.historyStatusLabel.stringValue.contains("Ничего не найдено") })
        settle()
        XCTAssertTrue(controller.items.isEmpty, "поиск без результатов подменён посторонними записями")
        XCTAssertEqual(ipc.count("get_history_page"), 0, "резервная загрузка без query")
        XCTAssertEqual(ipc.count("search_history"), 1)
        XCTAssertFalse(controller.isRecoveringHistoryFromFilters)
    }

    func test_lateStats_doesNotWipeNewlyLoadedSelection() {
        let gate = DispatchSemaphore(value: 0)
        let ipc = ScriptedHistoryIPC { method, _ in
            switch method {
            case "search_history": return historyPage([], next: nil)
            case "get_history_stats":
                _ = gate.wait(timeout: .now() + 5)
                return ["ok": true, "result": ["active_count": 5, "total_bytes": 10]]
            case "get_history_page": return historyPage(["n1", "n2"], next: nil)
            default: throw HistoryTestError.refused
            }
        }
        let controller = makeController(ipc)
        controller.currentQuery = "zzz"
        controller.loadInitial()
        // Статистика запрашивается и превью «Диктовки», и подсказкой про фильтры.
        XCTAssertTrue(waitUntil { ipc.count("get_history_stats") >= 2 })

        controller.currentQuery = ""
        controller.loadInitial()
        XCTAssertTrue(waitUntil { controller.items.count == 2 && !controller.historyPageInFlight })

        gate.signal()
        gate.signal()
        settle(0.4)

        XCTAssertEqual(controller.items.map { $0.id }, ["n1", "n2"], "запоздалая статистика очистила таблицу")
        XCTAssertEqual(ipc.count("get_history_page"), 1)
        let status = controller.historyStatusLabel.stringValue
        XCTAssertFalse(status.contains("Ничего не найдено"), status)
        XCTAssertFalse(status.contains("Фильтры ничего не нашли"), status)
    }

    // MARK: - EAR-06: удаление

    func test_deleteRefused_reloadsListAndKeepsRecord() {
        let ipc = ScriptedHistoryIPC { method, params in
            switch method {
            case "delete_history_item": throw HistoryTestError.refused
            case "get_history_page": return historyPage(["a", "b"], next: nil)
            default: throw HistoryTestError.refused
            }
        }
        let controller = makeController(ipc)
        // UI уже убрал строку «a» оптимистично.
        controller.items = HistoryPagingTestItems.make(["b"])

        controller.deleteHistoryItemsAsync(ids: ["a"]) { outcome in
            controller.reportHistoryDeleteOutcome(outcome, requested: 1)
        }
        XCTAssertTrue(waitUntil { controller.items.map { $0.id } == ["a", "b"] })
        XCTAssertEqual(ipc.count("delete_history_item"), 1)
    }

    func test_deleteOutcome_classifiesRefusedAndIncompleteAnswers() {
        let ipc = ScriptedHistoryIPC { method, params in
            guard method == "delete_history_item" else { throw HistoryTestError.refused }
            let id = (params["id"] as? String) ?? ""
            switch id {
            case "ok": return ["ok": true, "result": ["deleted": true]]
            case "partial": return ["ok": true, "result": ["deleted": true, "complete": false, "reason": "semantic"]]
            case "refused": return ["ok": true, "result": ["deleted": false]]
            default: throw HistoryTestError.refused
            }
        }
        let controller = makeController(ipc)
        let box = OutcomeBox()
        controller.deleteHistoryItemsAsync(ids: ["ok", "partial", "refused", "boom"]) { outcome in
            box.value = outcome
        }
        XCTAssertTrue(waitUntil { box.value != nil })
        XCTAssertEqual(box.value?.failedIDs, ["refused", "boom"])
        XCTAssertEqual(box.value?.incompleteIDs, ["partial"])
    }

    // MARK: - EAR-07: ошибка загрузки

    func test_initialLoadFailure_isNotShownAsEmptyHistory_andSkipsFilterHint() {
        let ipc = ScriptedHistoryIPC { _, _ in throw HistoryTestError.refused }
        let controller = makeController(ipc)
        controller.currentQuery = "zzz" // активный поиск: раньше запускал подсказку про фильтры
        controller.loadInitial()

        XCTAssertTrue(waitUntil { controller.historyLoadFailed })
        settle()
        let status = controller.historyStatusLabel.stringValue
        XCTAssertNotEqual(status, "История пуста")
        XCTAssertTrue(status.contains("Не удалось"), status)
        XCTAssertEqual(ipc.count("get_history_stats"), 0, "сбой принят за пустую выборку")
        XCTAssertFalse(controller.isRecoveringHistoryFromFilters)
    }

    func test_historyStatusText_loadFailed_isNeverEmptyOrComplete() {
        let empty = HistoryPanelController.historyStatusText(
            itemCount: 0, hasMore: false, restorePending: false, loadFailed: true)
        XCTAssertNotEqual(empty, "История пуста")
        XCTAssertTrue(empty.contains("Не удалось"))
        let partial = HistoryPanelController.historyStatusText(
            itemCount: 7, hasMore: true, restorePending: false, loadFailed: true)
        XCTAssertTrue(partial.contains("Не удалось"))
        XCTAssertTrue(partial.contains("7"))
        XCTAssertEqual(
            HistoryPanelController.historyStatusText(itemCount: 0, hasMore: false, restorePending: false),
            "История пуста", "без сбоя прежнее поведение")
    }

    // MARK: - EAR-08: запоздалый статус

    func test_shouldApplyStatusResponse_dropsStaleAndRestorePending() {
        XCTAssertTrue(HistoryPanelController.shouldApplyStatusResponse(
            responseGeneration: 3, currentGeneration: 3, restorePending: false))
        XCTAssertFalse(HistoryPanelController.shouldApplyStatusResponse(
            responseGeneration: 2, currentGeneration: 3, restorePending: false))
        XCTAssertFalse(HistoryPanelController.shouldApplyStatusResponse(
            responseGeneration: 3, currentGeneration: 3, restorePending: true))
    }

    // MARK: - EAR-09: превью «Диктовки»

    func test_dictationPreview_statsUnavailable_isNotShownAsNoDictations() {
        let ipc = ScriptedHistoryIPC { method, _ in
            if method == "get_history_page" { return historyPage([], next: nil) }
            throw HistoryTestError.refused // get_history_stats недоступен
        }
        let controller = makeController(ipc)
        controller.loadInitial()
        XCTAssertTrue(waitUntil { emptyTitle(controller) != nil })
        XCTAssertEqual(emptyTitle(controller), "Не удалось определить число записей")
    }

    func test_dictationPreview_realZeroStats_stillSaysNoDictations() {
        let ipc = ScriptedHistoryIPC { method, _ in
            switch method {
            case "get_history_page": return historyPage([], next: nil)
            case "get_history_stats": return ["ok": true, "result": ["active_count": 0, "total_bytes": 0]]
            default: throw HistoryTestError.refused
            }
        }
        let controller = makeController(ipc)
        controller.loadInitial()
        XCTAssertTrue(waitUntil { emptyTitle(controller) != nil })
        XCTAssertEqual(emptyTitle(controller), "Пока нет диктовок")
    }

    func test_dictationPreview_lateStatsDoNotOverrideNewerSelection() {
        let gate = DispatchSemaphore(value: 0)
        let ipc = ScriptedHistoryIPC { method, _ in
            guard method == "get_history_stats" else { throw HistoryTestError.refused }
            _ = gate.wait(timeout: .now() + 5)
            return ["ok": true, "result": ["active_count": 0, "total_bytes": 0]]
        }
        let controller = makeController(ipc)
        controller.updateDictationHistoryPreview()
        XCTAssertTrue(waitUntil { ipc.count("get_history_stats") == 1 })

        // Началась новая загрузка выборки: карточка в состоянии «загрузка», поколение выросло.
        controller.recentDictations.apply(.loading)
        controller.historyLoadGeneration += 1
        gate.signal()
        settle(0.3)

        XCTAssertEqual(controller.recentDictations.state, .loading, "устаревшая статистика затёрла загрузку")
    }

    // MARK: - EAR-10: строка перевода по id

    func test_rowIndexByItemID_followsShiftedAndMissingRows() {
        XCTAssertEqual(HistoryPanelController.rowIndex(forItemID: "B", inItemIDs: ["A", "B", "C"]), 1)
        XCTAssertEqual(HistoryPanelController.rowIndex(forItemID: "B", inItemIDs: ["C", "B"]), 1)
        XCTAssertEqual(HistoryPanelController.rowIndex(forItemID: "B", inItemIDs: ["X", "Y", "B"]), 2)
        XCTAssertNil(HistoryPanelController.rowIndex(forItemID: "B", inItemIDs: ["X", "Y"]))
    }
}

// MARK: - Тестовые заглушки

private enum HistoryTestError: Error { case refused }

private func historyPage(_ ids: [String], next: String?) -> [String: Any] {
    var result: [String: Any] = [
        "items": ids.map { id -> [String: Any] in
            ["id": id, "ts": "2026-12-01T10:00:00Z", "text": "t-\(id)"]
        },
    ]
    if let next { result["next_cursor"] = next }
    return ["ok": true, "result": result]
}

/// Коробка для результата, переданного из @Sendable-замыкания (все обращения — на main).
private final class OutcomeBox: @unchecked Sendable {
    var value: HistoryDeleteOutcome?
}

private enum HistoryPagingTestItems {
    static func make(_ ids: [String]) -> [HistoryItem] {
        ids.compactMap { HistoryItem(payload: ["id": $0, "ts": "2026-12-01T10:00:00Z", "text": "t-\($0)"]) }
    }
}

/// Скриптуемый IPC: handler можно сменить посреди теста, все вызовы журналируются.
private final class ScriptedHistoryIPC: @unchecked Sendable {
    typealias Handler = @Sendable (String, [String: Any]) throws -> [String: Any]

    private let lock = NSLock()
    private var handler: Handler
    private var calls: [(method: String, cursor: String?)] = []

    init(_ handler: @escaping Handler) { self.handler = handler }

    func setHandler(_ new: @escaping Handler) {
        lock.lock()
        handler = new
        lock.unlock()
    }

    func perform(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        lock.lock()
        calls.append((method, params["cursor"] as? String))
        let current = handler
        lock.unlock()
        return try current(method, params)
    }

    /// Число вызовов метода; `cursor` фильтрует по строковому курсору запроса.
    func count(_ method: String, cursor: String? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0.method == method && (cursor == nil || $0.cursor == cursor) }.count
    }
}

/// Провайдер для async-пути IPCClient: контроллеру нужен только валидный клиент.
private struct HistoryNoopProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(
            request: Array(payload), into: #"{"ok":true,"result":{}}"#)
        return Data((response + "\n").utf8)
    }
}
