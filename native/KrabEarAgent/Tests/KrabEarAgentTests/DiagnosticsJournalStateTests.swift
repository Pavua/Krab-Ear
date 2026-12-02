/*
 DiagnosticsJournalStateTests — EAR-PR4: состояния журнала «Диагностики» и порядок очистки.

 Без окна и без viewDidLoad (нет таймера и стартовых IPC), без живого backend и VoiceOver:
 IPC подменяется сценарным провайдером, объявления — записывающим замыканием.

 Контракт:
 - принимается только полностью декодированный снимок, целиком;
 - подтверждённая пустота, пустой фильтр, сбой чтения и неполный ответ различаются в надписи;
 - при сбое последний полный снимок остаётся с явной пометкой «устарели»;
 - подтверждённая очистка делает прежние чтения устаревшими и запрашивает свежий снимок;
 - поздний ответ старого чтения отбрасывается по локальному поколению;
 - фоновое чтение не озвучивается, очистка — одним объявлением.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Сценарный провайдер

/// Отвечает по очереди для каждого метода. Шаг `.hold` не отвечает, пока тест его не отпустит.
private final class JournalScriptProvider: IPCSocketProviding, @unchecked Sendable {
    enum Step {
        case respond(String)
        case transportError
        case hold(id: String, json: String)
    }

    private let lock = NSLock()
    private var steps: [String: [Step]] = [:]
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private var calls: [String] = []

    // Только scoped-захват (`withLock`): голые lock()/unlock() недоступны из async-контекста (Swift 6).
    func enqueue(_ method: String, _ step: Step) {
        lock.withLock { steps[method, default: []].append(step) }
    }

    var methodsCalled: [String] {
        lock.withLock { calls }
    }

    func isHeld(_ id: String) -> Bool {
        lock.withLock { held[id] != nil }
    }

    func release(_ id: String) {
        let c = lock.withLock { held.removeValue(forKey: id) }
        c?.resume()
    }

    private func nextStep(for method: String) -> Step? {
        lock.withLock {
            calls.append(method)
            guard steps[method]?.isEmpty == false else { return nil }
            return steps[method]!.removeFirst()
        }
    }

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let firstLine = Data(payload.prefix(while: { $0 != UInt8(ascii: "\n") }))
        let method = ((try? JSONSerialization.jsonObject(with: firstLine)) as? [String: Any])?["method"] as? String ?? ""
        guard let step = nextStep(for: method) else { throw IPCError.invalidResponse }
        let json: String
        switch step {
        case let .respond(text):
            json = text
        case .transportError:
            throw IPCError.readFailed
        case let .hold(id, text):
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.withLock { held[id] = c }
            }
            json = text
        }
        let response = IPCFakeServerSupport.echoingRequestID(request: Array(payload), into: json)
        return Data((response + "\n").utf8)
    }
}

@MainActor
private final class JournalAnnouncements {
    private(set) var phrases: [String] = []
    func record(_ text: String) { phrases.append(text) }
}

private func entryJSON(severity: String = "error", component: String = "mlx", message: String = "Сбой") -> String {
    """
    {"severity":"\(severity)","component":"\(component)","code":"TEST","message_user":"\(message)",\
    "message_debug":"","timestamp":"2026-12-02T10:00:00.000Z","context":{},"actionable":false,"action_id":null}
    """
}

private func listJSON(_ entries: [String], latestSeq: Int = 1) -> String {
    #"{"ok":true,"result":{"errors":["# + entries.joined(separator: ",") + #"],"latest_seq":"# + "\(latestSeq)}}"
}

private let backendRefusal = #"{"ok":false,"error":{"message":"отказ"}}"#

// MARK: - Тексты

final class DiagnosticsJournalTextTests: XCTestCase {
    func test_overlay_distinguishesEmptyFilterFailureAndLoading() {
        let empty = DiagnosticsJournalText.emptyOverlay(state: .loaded, shown: 0, total: 0)
        let filtered = DiagnosticsJournalText.emptyOverlay(state: .loaded, shown: 0, total: 3)
        let transport = DiagnosticsJournalText.emptyOverlay(state: .failed(.transport), shown: 0, total: 0)
        let malformed = DiagnosticsJournalText.emptyOverlay(state: .failed(.malformed), shown: 0, total: 0)
        let partial = DiagnosticsJournalText.emptyOverlay(
            state: .failed(.partial(rejected: 1, total: 2)), shown: 0, total: 0)
        let loading = DiagnosticsJournalText.emptyOverlay(state: .loading, shown: 0, total: 0)
        let all = [empty, filtered, transport, malformed, partial, loading].compactMap { $0 }
        XCTAssertEqual(all.count, 6)
        XCTAssertEqual(Set(all).count, 6, "каждое состояние читается по-своему: \(all)")
        XCTAssertEqual(empty, "Журнал ошибок пуст")
        XCTAssertEqual(filtered, "Нет записей под выбранные фильтры (всего: 3)")
        XCTAssertEqual(partial, "Журнал не принят: не распознано записей 1 из 2")
        for text in all {
            XCTAssertFalse(text.contains("всё работает"), "пустой журнал не выдаётся за здоровье: \(text)")
        }
        XCTAssertNil(DiagnosticsJournalText.emptyOverlay(state: .loaded, shown: 1, total: 1))
    }

    func test_staleNotice_onlyForStaleSnapshot() {
        XCTAssertNil(DiagnosticsJournalText.staleNotice(state: .loaded))
        XCTAssertNil(DiagnosticsJournalText.staleNotice(state: .failed(.transport)))
        XCTAssertEqual(
            DiagnosticsJournalText.staleNotice(state: .stale(.transport)),
            "Данные устарели. Не удалось прочитать журнал ошибок"
        )
    }

    func test_decode_acceptsOnlyFullSnapshot() throws {
        func decode(_ json: String) throws -> Result<[KrabErrorPayload], DiagnosticsJournalReadFailure> {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            return DiagnosticsTabViewController.decodeJournal(obj)
        }
        XCTAssertEqual(try decode(listJSON([])).map(\.count), .success(0))
        XCTAssertEqual(try decode(listJSON([entryJSON(), entryJSON()])).map(\.count), .success(2))
        XCTAssertEqual(try decode(#"{"ok":true,"result":{}}"#).map(\.count), .failure(.malformed))
        XCTAssertEqual(try decode(#"{"ok":true,"result":{"errors":"x"}}"#).map(\.count), .failure(.malformed))
        XCTAssertEqual(try decode(listJSON([entryJSON(), #"{"severity":"error"}"#])).map(\.count),
                       .failure(.partial(rejected: 1, total: 2)))
        XCTAssertEqual(try decode(listJSON([entryJSON(), "42"])).map(\.count),
                       .failure(.partial(rejected: 1, total: 2)))
    }
}

// MARK: - Контроллер

@MainActor
final class DiagnosticsJournalStateTests: XCTestCase {

    private func makeController() -> (DiagnosticsTabViewController, JournalScriptProvider, JournalAnnouncements) {
        _ = NSApplication.shared
        let provider = JournalScriptProvider()
        let vc = DiagnosticsTabViewController(
            ipcClient: IPCClient(socketPath: "/unused", socketProvider: provider), toastPresenter: nil)
        let announcements = JournalAnnouncements()
        vc.announce = { announcements.record($0) }
        vc.loadView()
        return (vc, provider, announcements)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func clearButton(in vc: DiagnosticsTabViewController) throws -> NSButton {
        try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSButton }.first { $0.title == "Очистить" })
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5.0, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "не дождались: \(what)")
    }

    func test_emptySnapshot_readsAsEmptyJournal_notHealth() async {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([])))
        await vc.refresh()
        XCTAssertEqual(vc.journalState, .loaded)
        XCTAssertFalse(vc.emptyStateLabel.isHidden)
        XCTAssertEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
        XCTAssertTrue(vc.journalStatusLabel.isHidden)
        XCTAssertTrue(announcements.phrases.isEmpty, "фоновое чтение не озвучивается")
    }

    func test_firstReadFailure_doesNotLookLikeEmptyJournal() async {
        let cases: [(JournalScriptProvider.Step, DiagnosticsJournalReadFailure)] = [
            (.transportError, .transport),
            (.respond(backendRefusal), .transport),
            (.respond(#"{"ok":true,"result":{"errors":{"a":1}}}"#), .malformed),
            (.respond(listJSON([entryJSON(), #"{"bad":true}"#])), .partial(rejected: 1, total: 2)),
        ]
        for (step, reason) in cases {
            let (vc, provider, announcements) = makeController()
            provider.enqueue("list_recent_errors", step)
            await vc.refresh()
            XCTAssertEqual(vc.journalState, .failed(reason))
            XCTAssertTrue(vc.allErrors.isEmpty, "неполный ответ не принимается частично")
            XCTAssertFalse(vc.emptyStateLabel.isHidden)
            XCTAssertEqual(vc.emptyStateLabel.stringValue, DiagnosticsJournalText.failure(reason))
            XCTAssertNotEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
            XCTAssertTrue(announcements.phrases.isEmpty)
        }
    }

    func test_failureAfterSnapshot_keepsRowsWithStaleNotice() async {
        let (vc, provider, _) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(severity: "critical")])))
        provider.enqueue("list_recent_errors", .transportError)
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(), #"{"bad":true}"#])))
        provider.enqueue("list_recent_errors", .respond(listJSON([])))

        await vc.refresh()
        XCTAssertEqual(vc.filteredErrors.count, 1)
        XCTAssertTrue(vc.journalStatusLabel.isHidden)

        await vc.refresh()
        XCTAssertEqual(vc.journalState, .stale(.transport))
        XCTAssertEqual(vc.filteredErrors.count, 1, "последний полный снимок остаётся")
        XCTAssertTrue(vc.emptyStateLabel.isHidden)
        XCTAssertFalse(vc.journalStatusLabel.isHidden)
        XCTAssertEqual(vc.journalStatusLabel.stringValue, "Данные устарели. Не удалось прочитать журнал ошибок")

        // Неполный ответ не подменяет снимок своими распознанными строками.
        await vc.refresh()
        XCTAssertEqual(vc.journalState, .stale(.partial(rejected: 1, total: 2)))
        XCTAssertEqual(vc.allErrors.map(\.severity), ["critical"])

        // Полный снимок снимает пометку.
        await vc.refresh()
        XCTAssertEqual(vc.journalState, .loaded)
        XCTAssertTrue(vc.journalStatusLabel.isHidden)
        XCTAssertEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
    }

    func test_filterHidingAllRows_saysFilterNotEmptyJournal() async {
        let (vc, provider, _) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(severity: "critical")])))
        await vc.refresh()
        vc.activeSeverities = ["info"]
        vc.applyFilter()
        XCTAssertFalse(vc.emptyStateLabel.isHidden)
        XCTAssertEqual(vc.emptyStateLabel.stringValue, "Нет записей под выбранные фильтры (всего: 1)")
    }

    func test_lateOlderRead_cannotOverwriteNewerSnapshot() async {
        let (vc, provider, _) = makeController()
        provider.enqueue("list_recent_errors", .hold(id: "old", json: listJSON([entryJSON(message: "старое")])))
        provider.enqueue("list_recent_errors", .respond(listJSON([])))

        let older = Task { await vc.refresh() }
        await waitUntil("старое чтение в полёте") { provider.isHeld("old") }
        await vc.refresh()
        XCTAssertEqual(vc.journalState, .loaded)
        XCTAssertTrue(vc.allErrors.isEmpty)

        provider.release("old")
        await older.value
        XCTAssertTrue(vc.allErrors.isEmpty, "поздний ответ старого чтения отброшен")
        XCTAssertEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
    }

    func test_confirmedClear_dropsLateReadAndFetchesFreshSnapshot() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .hold(id: "pre-clear", json: listJSON([entryJSON(message: "удалено")])))
        provider.enqueue("clear_recent_errors", .respond(#"{"ok":true,"result":{"cleared":1}}"#))
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(message: "новое")], latestSeq: 2)))

        let preClearRead = Task { await vc.refresh() }
        await waitUntil("чтение до очистки в полёте") { provider.isHeld("pre-clear") }

        try clearButton(in: vc).performClick(nil)
        await waitUntil("свежий снимок после очистки") {
            vc.allErrors.map(\.message_user) == ["новое"]
        }
        XCTAssertEqual(provider.methodsCalled, ["list_recent_errors", "clear_recent_errors", "list_recent_errors"])

        provider.release("pre-clear")
        await preClearRead.value
        XCTAssertEqual(vc.allErrors.map(\.message_user), ["новое"], "удалённая строка не возвращается")
        XCTAssertEqual(vc.journalState, .loaded)
        XCTAssertEqual(announcements.phrases, ["Журнал ошибок очищен"], "одно объявление на очистку")
    }

    /// Квитанция очистки — не снимок: после неё журнал не объявляется пустым, пока свежее
    /// чтение не пришло; при сбое чтения надпись говорит о сбое, а не о пустоте (ревью W10 F03).
    func test_confirmedClear_thenFreshReadFails_doesNotClaimEmptyJournal() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON()])))
        provider.enqueue("clear_recent_errors", .respond(#"{"ok":true,"result":{"cleared":1}}"#))
        provider.enqueue("list_recent_errors", .transportError)
        await vc.refresh()
        XCTAssertEqual(vc.allErrors.count, 1)

        try clearButton(in: vc).performClick(nil)
        await waitUntil("чтение после очистки завершено") { provider.methodsCalled.count == 3 && vc.journalState != .loading }
        XCTAssertEqual(vc.journalState, .failed(.transport))
        XCTAssertTrue(vc.allErrors.isEmpty, "удалённые строки не возвращаются")
        XCTAssertEqual(vc.emptyStateLabel.stringValue, DiagnosticsJournalText.failure(.transport))
        XCTAssertNotEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
        XCTAssertEqual(announcements.phrases, ["Журнал ошибок очищен"])
    }

    func test_confirmedClear_whileFreshReadHeld_isNotShownAsEmptyJournal() async throws {
        let (vc, provider, _) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON()])))
        provider.enqueue("clear_recent_errors", .respond(#"{"ok":true,"result":{"cleared":1}}"#))
        provider.enqueue("list_recent_errors", .hold(id: "after-clear", json: listJSON([])))
        await vc.refresh()

        try clearButton(in: vc).performClick(nil)
        await waitUntil("чтение после очистки в полёте") { provider.isHeld("after-clear") }
        XCTAssertNotEqual(vc.journalState, .loaded, "квитанция очистки выдана за свежий снимок")
        XCTAssertNotEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
        XCTAssertTrue(vc.allErrors.isEmpty)

        provider.release("after-clear")
        await waitUntil("свежий пустой снимок") { vc.journalState == .loaded }
        XCTAssertEqual(vc.emptyStateLabel.stringValue, "Журнал ошибок пуст")
    }

    /// Повторное нажатие, пока очистка в полёте, не шлёт второй запрос (ревью W10 F01).
    func test_repeatedClearWhilePending_sendsOneRequest() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON()])))
        provider.enqueue("clear_recent_errors", .hold(id: "clear", json: #"{"ok":true,"result":{"cleared":1}}"#))
        provider.enqueue("clear_recent_errors", .respond(#"{"ok":true,"result":{"cleared":0}}"#))
        provider.enqueue("list_recent_errors", .respond(listJSON([])))
        provider.enqueue("list_recent_errors", .respond(listJSON([])))
        await vc.refresh()
        let button = try clearButton(in: vc)
        defer { provider.release("clear") }

        button.performClick(nil)
        await waitUntil("очистка в полёте") { provider.isHeld("clear") }
        button.performClick(nil)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(provider.methodsCalled.filter { $0 == "clear_recent_errors" }.count, 1)

        provider.release("clear")
        await waitUntil("очистка и перечитывание завершены") {
            vc.journalState == .loaded && provider.methodsCalled.count == 3
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(provider.methodsCalled, ["list_recent_errors", "clear_recent_errors", "list_recent_errors"])
        XCTAssertEqual(announcements.phrases, ["Журнал ошибок очищен"])
        XCTAssertTrue(button.isEnabled, "после завершения очистку снова можно запустить")
    }

    /// Неизвестный исход очистки не теряется на непонятном или неполном ответе перечитывания:
    /// снять пометку может только полный снимок (ревью W10 F02).
    func test_unknownClear_thenMalformedOrPartialRead_keepsUnknownMarker() async throws {
        for reread in [#"{"ok":true,"result":{}}"#, listJSON([entryJSON(), "42"])] {
            let (vc, provider, _) = makeController()
            provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON()])))
            provider.enqueue("clear_recent_errors", .transportError)
            provider.enqueue("list_recent_errors", .respond(reread))
            await vc.refresh()

            try clearButton(in: vc).performClick(nil)
            await waitUntil("перечитывание завершено") { provider.methodsCalled.count == 3 }
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(vc.journalState, .stale(.clearOutcomeUnknown), reread)
            XCTAssertTrue(vc.journalStatusLabel.stringValue.contains("Исход очистки неизвестен"), reread)
        }
    }

    func test_failedClear_keepsSnapshotAndDoesNotRefetch() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON()])))
        provider.enqueue("clear_recent_errors", .respond(backendRefusal))
        await vc.refresh()

        try clearButton(in: vc).performClick(nil)
        await waitUntil("отказ очистки озвучен") { !announcements.phrases.isEmpty }
        XCTAssertEqual(announcements.phrases, ["Не удалось очистить журнал ошибок"])
        XCTAssertEqual(vc.allErrors.count, 1)
        XCTAssertEqual(vc.journalState, .loaded)
        XCTAssertEqual(provider.methodsCalled, ["list_recent_errors", "clear_recent_errors"])
    }

    /// Обрыв/таймаут очистки: backend мог очистить. Ранние чтения устаревают, журнал перечитывается,
    /// объявление честно говорит, что исход неизвестен.
    func test_clearTransportFailure_outcomeUnknown_dropsLateReadAndRefetches() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(message: "было")])))
        provider.enqueue("list_recent_errors", .hold(id: "pre-clear", json: listJSON([entryJSON(message: "было")])))
        provider.enqueue("clear_recent_errors", .transportError)
        provider.enqueue("list_recent_errors", .respond(listJSON([])))
        await vc.refresh()
        XCTAssertEqual(vc.allErrors.count, 1)

        let preClearRead = Task { await vc.refresh() }
        await waitUntil("чтение до очистки в полёте") { provider.isHeld("pre-clear") }
        try clearButton(in: vc).performClick(nil)
        await waitUntil("журнал перечитан после неизвестного исхода") {
            provider.methodsCalled.count == 4 && vc.journalState == .loaded
        }
        XCTAssertEqual(provider.methodsCalled,
                       ["list_recent_errors", "list_recent_errors", "clear_recent_errors", "list_recent_errors"])
        XCTAssertTrue(vc.allErrors.isEmpty, "истину об очистке даёт свежее чтение")

        provider.release("pre-clear")
        await preClearRead.value
        XCTAssertTrue(vc.allErrors.isEmpty, "поздний ответ чтения до очистки отброшен")
        XCTAssertEqual(announcements.phrases, [DiagnosticsJournalText.clearOutcomeUnknownAnnouncement])
        XCTAssertFalse(announcements.phrases.contains("Не удалось очистить журнал ошибок"))
    }

    func test_clearOutcomeUnknown_thenRefetchFails_keepsRowsMarkedUnknown() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON()])))
        provider.enqueue("clear_recent_errors", .transportError)
        provider.enqueue("list_recent_errors", .transportError)
        await vc.refresh()

        try clearButton(in: vc).performClick(nil)
        await waitUntil("перечитывание завершено") { provider.methodsCalled.count == 3 }
        await waitUntil("состояние: исход неизвестен") { vc.journalState == .stale(.clearOutcomeUnknown) }
        XCTAssertEqual(vc.allErrors.count, 1, "строки остаются, но помечены")
        XCTAssertFalse(vc.journalStatusLabel.isHidden)
        XCTAssertEqual(vc.journalStatusLabel.stringValue,
                       "Данные устарели. Исход очистки неизвестен: журнал мог быть очищен")
        XCTAssertEqual(announcements.phrases, [DiagnosticsJournalText.clearOutcomeUnknownAnnouncement])
    }

    func test_clearOkWithoutCleared_isNotConfirmed() async throws {
        let (vc, provider, announcements) = makeController()
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(message: "осталось")])))
        provider.enqueue("clear_recent_errors", .respond(#"{"ok":true,"result":{}}"#))
        provider.enqueue("list_recent_errors", .respond(listJSON([entryJSON(message: "осталось")])))
        await vc.refresh()

        try clearButton(in: vc).performClick(nil)
        await waitUntil("перечитывание завершено") { provider.methodsCalled.count == 3 && vc.journalState == .loaded }
        XCTAssertEqual(vc.allErrors.map(\.message_user), ["осталось"])
        XCTAssertEqual(announcements.phrases, [DiagnosticsJournalText.clearOutcomeUnknownAnnouncement])
    }
}

final class DiagnosticsJournalClearContractTests: XCTestCase {
    private func obj(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func test_isClearConfirmed_requiresNonNegativeIntegerCleared() throws {
        XCTAssertTrue(DiagnosticsTabViewController.isClearConfirmed(try obj(#"{"ok":true,"result":{"cleared":0}}"#)))
        XCTAssertTrue(DiagnosticsTabViewController.isClearConfirmed(try obj(#"{"ok":true,"result":{"cleared":7}}"#)))
        for bad in [#"{"ok":true,"result":{}}"#, #"{"ok":true}"#, #"{"ok":true,"result":{"cleared":"1"}}"#,
                    #"{"ok":true,"result":{"cleared":true}}"#, #"{"ok":true,"result":{"cleared":-1}}"#,
                    #"{"ok":true,"result":{"cleared":1.5}}"#] {
            XCTAssertFalse(DiagnosticsTabViewController.isClearConfirmed(try obj(bad)), bad)
        }
    }

    /// Пометку «исход очистки неизвестен» снимает только полный снимок, не любой непринятый ответ.
    func test_unknownClearMarker_survivesAnyFailedRead() {
        for reason: DiagnosticsJournalReadFailure in [.transport, .malformed, .partial(rejected: 1, total: 2)] {
            XCTAssertEqual(DiagnosticsTabViewController.stateAfterFailedRead(.stale(.clearOutcomeUnknown), reason),
                           .stale(.clearOutcomeUnknown), "\(reason)")
            XCTAssertEqual(DiagnosticsTabViewController.stateAfterFailedRead(.failed(.clearOutcomeUnknown), reason),
                           .failed(.clearOutcomeUnknown), "\(reason)")
        }
        XCTAssertEqual(DiagnosticsTabViewController.stateAfterFailedRead(.stale(.transport), .malformed),
                       .stale(.malformed))
        XCTAssertEqual(DiagnosticsTabViewController.stateAfterFailedRead(.loaded, .transport), .stale(.transport))
        XCTAssertEqual(DiagnosticsTabViewController.stateAfterFailedRead(.loading, .transport), .failed(.transport))
        XCTAssertNotEqual(DiagnosticsJournalText.failure(.clearOutcomeUnknown),
                          DiagnosticsJournalText.failure(.transport))
    }
}
