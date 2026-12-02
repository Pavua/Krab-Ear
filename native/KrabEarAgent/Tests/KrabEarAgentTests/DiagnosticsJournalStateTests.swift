/*
 DiagnosticsJournalStateTests (RED-проба на базе) — EAR-PR4: только существующий API контроллера.
 Ожидается падение на базе: сбой чтения выглядит как «Нет ошибок — всё работает», неполный ответ
 принимается частично, поздний ответ чтения после подтверждённой очистки возвращает строку,
 обрыв транспорта при очистке не приводит к перечитыванию журнала.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

private final class RedJournalProvider: IPCSocketProviding, @unchecked Sendable {
    enum Step { case respond(String); case transportError; case hold(id: String, json: String) }

    private let lock = NSLock()
    private var steps: [String: [Step]] = [:]
    private var held: [String: CheckedContinuation<Void, Never>] = [:]

    func enqueue(_ method: String, _ step: Step) {
        lock.withLock { steps[method, default: []].append(step) }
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
        case let .respond(text): json = text
        case .transportError: throw IPCError.readFailed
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

private func redEntry(_ message: String = "Сбой") -> String {
    """
    {"severity":"error","component":"mlx","code":"TEST","message_user":"\(message)",\
    "message_debug":"","timestamp":"2026-12-02T10:00:00.000Z","context":{},"actionable":false,"action_id":null}
    """
}

private func redList(_ entries: [String]) -> String {
    #"{"ok":true,"result":{"errors":["# + entries.joined(separator: ",") + #"],"latest_seq":1}}"#
}

@MainActor
final class DiagnosticsJournalStateTests: XCTestCase {
    private func make() -> (DiagnosticsTabViewController, RedJournalProvider) {
        _ = NSApplication.shared
        let provider = RedJournalProvider()
        let vc = DiagnosticsTabViewController(ipcClient: IPCClient(socketPath: "/unused", socketProvider: provider))
        vc.announce = { _ in }
        vc.loadView()
        return (vc, provider)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    func test_RED_failedRead_doesNotClaimEverythingWorks() async {
        let (vc, provider) = make()
        provider.enqueue("list_recent_errors", .transportError)
        await vc.refresh()
        XCTAssertFalse(vc.emptyStateLabel.isHidden)
        XCTAssertNotEqual(vc.emptyStateLabel.stringValue, "Нет ошибок — всё работает")
    }

    func test_RED_partialReply_isNotAcceptedPartially() async {
        let (vc, provider) = make()
        provider.enqueue("list_recent_errors", .respond(redList([redEntry(), #"{"bad":true}"#])))
        await vc.refresh()
        XCTAssertTrue(vc.allErrors.isEmpty, "неполный ответ принят частично")
    }

    func test_RED_lateReadAfterConfirmedClear_doesNotRestoreRows() async throws {
        let (vc, provider) = make()
        provider.enqueue("list_recent_errors", .hold(id: "pre", json: redList([redEntry("удалено")])))
        provider.enqueue("clear_recent_errors", .respond(#"{"ok":true,"result":{"cleared":1}}"#))
        provider.enqueue("list_recent_errors", .respond(redList([])))
        let read = Task { await vc.refresh() }
        var deadline = Date().addingTimeInterval(5)
        while !provider.isHeld("pre") && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        let clear = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSButton }.first { $0.title == "Очистить" })
        clear.performClick(nil)
        deadline = Date().addingTimeInterval(1)
        while Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        provider.release("pre")
        await read.value
        XCTAssertTrue(vc.allErrors.isEmpty, "поздний ответ вернул удалённую строку")
    }

    func test_RED_clearTransportFailure_refetchesJournal() async throws {
        let (vc, provider) = make()
        provider.enqueue("list_recent_errors", .respond(redList([redEntry("было")])))
        provider.enqueue("clear_recent_errors", .transportError)
        provider.enqueue("list_recent_errors", .respond(redList([])))
        await vc.refresh()
        XCTAssertEqual(vc.allErrors.count, 1)
        let clear = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSButton }.first { $0.title == "Очистить" })
        clear.performClick(nil)
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(vc.allErrors.isEmpty, "исход очистки неизвестен, а журнал не перечитан")
    }
}
