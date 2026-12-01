/*
 BookmarkTitleOwnershipTests — K7 (BM-01/BM-02/BM-03).

 BM-01/02: временный заголовок menu bar (закладка, quick-replace) принадлежит токену
 поколения; по таймеру заголовок пересобирается из актуального состояния, а не
 восстанавливается из «оригинала», снятого до показа.
 BM-03: закладка привязана к записи, в которой нажат хоткей (generation_token),
 и не создаётся «__live__»-закладка, если запись уже остановлена.

 Таймер подменён ручным планировщиком — тесты не спят. Окна и реальный IPC не
 нужны (кроме invisible NSStatusItem в интеграционных тестах заголовка — тот же
 приём, что в StatusItemIdleRefreshTests).
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Ручной планировщик

@MainActor
private final class ManualTitleScheduler {
    private(set) var delays: [TimeInterval] = []
    private var actions: [@MainActor @Sendable () -> Void] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) {
        delays.append(delay)
        actions.append(action)
    }

    func fire(_ index: Int) { actions[index]() }
    func fireAll() { for action in actions { action() } }
}

// MARK: - Чистая логика токена

/// Счётчик вызовов; MainActor-класс, чтобы безопасно захватываться в @MainActor-замыкания.
@MainActor
private final class TitleCallRecorder {
    var applied = 0
    var expired: [String] = []
}

@MainActor
final class TemporaryStatusTitleGateTests: XCTestCase {

    func test_single_present_expires_after_timer() {
        let scheduler = ManualTitleScheduler()
        let gate = TemporaryStatusTitleGate(scheduler: { d, a in scheduler.schedule(d, a) })
        let rec = TitleCallRecorder()
        gate.present(duration: 2.0, apply: { rec.applied += 1 }, expire: { rec.expired.append("only") })
        XCTAssertEqual(rec.applied, 1)
        XCTAssertEqual(rec.expired, [], "expire не вызывается до срабатывания таймера")
        XCTAssertEqual(scheduler.delays, [2.0])
        scheduler.fire(0)
        XCTAssertEqual(rec.expired, ["only"])
    }

    func test_second_present_makes_first_timer_a_noop() {
        let scheduler = ManualTitleScheduler()
        let gate = TemporaryStatusTitleGate(scheduler: { d, a in scheduler.schedule(d, a) })
        let rec = TitleCallRecorder()
        gate.present(duration: 2.0, apply: {}, expire: { rec.expired.append("first") })
        gate.present(duration: 2.0, apply: {}, expire: { rec.expired.append("second") })
        scheduler.fire(0)
        XCTAssertEqual(rec.expired, [], "таймер устаревшего показа не владеет заголовком")
        scheduler.fire(1)
        XCTAssertEqual(rec.expired, ["second"])
    }

    func test_invalidate_cancels_pending_timer() {
        let scheduler = ManualTitleScheduler()
        let gate = TemporaryStatusTitleGate(scheduler: { d, a in scheduler.schedule(d, a) })
        let rec = TitleCallRecorder()
        gate.present(duration: 2.0, apply: {}, expire: { rec.expired.append("x") })
        gate.invalidate()
        scheduler.fireAll()
        XCTAssertEqual(rec.expired, [])
    }

    func test_generation_grows_with_each_present() {
        let scheduler = ManualTitleScheduler()
        let gate = TemporaryStatusTitleGate(scheduler: { d, a in scheduler.schedule(d, a) })
        let start = gate.generation
        gate.present(duration: 1, apply: {}, expire: {})
        gate.present(duration: 1, apply: {}, expire: {})
        XCTAssertEqual(gate.generation, start + 2)
    }
}

// MARK: - Заголовок кнопки (реальный делегат, invisible NSStatusItem)

@MainActor
final class BookmarkTemporaryTitleTests: XCTestCase {

    private func withDelegate(
        _ body: (AgentAppDelegate, NSStatusBarButton, ManualTitleScheduler) -> Void
    ) {
        _ = NSApplication.shared
        let defaults = IsolatedUserDefaultsDomain(scope: "BookmarkTemporaryTitleTests")
        let delegate = AgentAppDelegate(
            options: LaunchOptions(arguments: [CommandLine.arguments[0]]),
            userDefaults: defaults.defaults
        )
        let scheduler = ManualTitleScheduler()
        delegate.temporaryStatusTitleGate = TemporaryStatusTitleGate(
            scheduler: { d, a in scheduler.schedule(d, a) }
        )
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.isVisible = false
        delegate.statusItem = item
        defer {
            delegate.statusItem = nil
            NSStatusBar.system.removeStatusItem(item)
            defaults.removePersistentDomain()
        }
        guard let button = item.button else {
            XCTFail("AppKit не создал status button")
            return
        }
        body(delegate, button, scheduler)
    }

    /// BM-01: две закладки подряд — после обоих таймеров заголовок это статус, а не «📌».
    func test_two_bookmarks_in_a_row_restore_real_status() {
        withDelegate { delegate, button, scheduler in
            delegate.refreshStatusItemTitle()
            let status = button.title
            XCTAssertFalse(status.contains("📌"))

            delegate.showTemporaryBookmarkMessage("0:05")
            XCTAssertEqual(button.title, "📌 0:05")
            delegate.showTemporaryBookmarkMessage("0:07")
            XCTAssertEqual(button.title, "📌 0:07")

            scheduler.fire(0)
            XCTAssertEqual(button.title, "📌 0:07",
                           "таймер первой закладки не должен трогать заголовок второй")
            scheduler.fire(1)
            XCTAssertEqual(button.title, status)
        }
    }

    /// BM-02: статус обновился внутри окна — таймер не затирает его старым «оригиналом».
    func test_status_refresh_inside_window_survives_timer() {
        withDelegate { delegate, button, scheduler in
            delegate.refreshStatusItemTitle()
            XCTAssertFalse(button.title.contains("…"))

            delegate.showTemporaryBookmarkMessage("0:05")
            delegate.isProcessing = true
            delegate.refreshStatusItemTitle()
            XCTAssertTrue(button.title.contains("…"))

            scheduler.fireAll()
            XCTAssertTrue(button.title.contains("…"),
                          "заголовок обязан отражать актуальный isProcessing, а не снятый до показа")
        }
    }

    /// Сиблинг quick-replace: тот же токен, окно 3 с; закладка и замена не затирают друг друга.
    func test_replace_result_and_bookmark_share_ownership() {
        withDelegate { delegate, button, scheduler in
            delegate.refreshStatusItemTitle()
            let status = button.title

            delegate.showTemporaryBookmarkMessage("0:05")
            delegate.showTemporaryStatusTitle("Заменено 1 вхождение", duration: 3.0)
            XCTAssertEqual(scheduler.delays, [2.0, 3.0])

            scheduler.fire(0)
            XCTAssertEqual(button.title, "Заменено 1 вхождение")
            scheduler.fire(1)
            XCTAssertEqual(button.title, status)
        }
    }

    func test_without_button_reports_false_and_does_not_schedule() {
        _ = NSApplication.shared
        let defaults = IsolatedUserDefaultsDomain(scope: "BookmarkTemporaryTitleTests.nobutton")
        defer { defaults.removePersistentDomain() }
        let delegate = AgentAppDelegate(
            options: LaunchOptions(arguments: [CommandLine.arguments[0]]),
            userDefaults: defaults.defaults
        )
        let scheduler = ManualTitleScheduler()
        delegate.temporaryStatusTitleGate = TemporaryStatusTitleGate(
            scheduler: { d, a in scheduler.schedule(d, a) }
        )
        XCTAssertFalse(delegate.showTemporaryStatusTitle("x", duration: 2.0))
        XCTAssertTrue(scheduler.delays.isEmpty)
    }
}

// MARK: - BM-03: привязка закладки к записи

@MainActor
final class BookmarkAnchorTests: XCTestCase {

    private func state(
        isRecording: Any? = true,
        token: Any? = "gen-A",
        session: Any? = "sess-A",
        elapsed: Any? = 12.5,
        envelope: Bool = false
    ) -> [String: Any] {
        var payload: [String: Any] = [:]
        if let isRecording { payload["is_recording"] = isRecording }
        if let token { payload["generation_token"] = token }
        if let session { payload["session_id"] = session }
        if let elapsed { payload["elapsed_sec"] = elapsed }
        return envelope ? ["ok": true, "result": payload] : payload
    }

    func test_matching_generation_anchors_to_state_values() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(state: state(), pressedGenerationToken: "gen-A"),
            .anchor(sessionId: "sess-A", offsetSec: 12.5)
        )
    }

    func test_envelope_result_is_unwrapped() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(
                state: state(envelope: true), pressedGenerationToken: "gen-A"),
            .anchor(sessionId: "sess-A", offsetSec: 12.5)
        )
    }

    func test_next_recording_B_is_refused() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(
                state: state(token: "gen-B", session: "sess-B"), pressedGenerationToken: "gen-A"),
            .refuse(.generationChanged)
        )
    }

    func test_missing_backend_token_with_pressed_token_is_refused() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(
                state: state(token: nil), pressedGenerationToken: "gen-A"),
            .refuse(.generationChanged)
        )
    }

    func test_not_recording_never_anchors_to_live() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(
                state: state(isRecording: false, token: nil, session: "__live__", elapsed: 0.0),
                pressedGenerationToken: "gen-A"),
            .refuse(.notRecording)
        )
        // Даже без захваченного токена остановленная запись закладку не получает.
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(
                state: state(isRecording: false, session: "__live__"), pressedGenerationToken: nil),
            .refuse(.notRecording)
        )
    }

    func test_unknown_pressed_token_falls_back_to_is_recording_only() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(state: state(), pressedGenerationToken: nil),
            .anchor(sessionId: "sess-A", offsetSec: 12.5)
        )
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(state: state(), pressedGenerationToken: ""),
            .anchor(sessionId: "sess-A", offsetSec: 12.5)
        )
    }

    func test_backend_live_placeholder_is_accepted_while_recording() {
        XCTAssertEqual(
            AgentAppDelegate.resolveBookmarkAnchor(
                state: state(session: "__live__"), pressedGenerationToken: "gen-A"),
            .anchor(sessionId: "__live__", offsetSec: 12.5)
        )
    }

    func test_malformed_state_is_refused_fail_closed() {
        let missingFlag = AgentAppDelegate.resolveBookmarkAnchor(
            state: state(isRecording: nil), pressedGenerationToken: "gen-A")
        guard case .refuse(.invalidState) = missingFlag else {
            return XCTFail("нет is_recording → invalidState, получили \(missingFlag)")
        }
        let missingSession = AgentAppDelegate.resolveBookmarkAnchor(
            state: state(session: nil), pressedGenerationToken: "gen-A")
        guard case .refuse(.invalidState) = missingSession else {
            return XCTFail("нет session_id → invalidState, получили \(missingSession)")
        }
        let nanElapsed = AgentAppDelegate.resolveBookmarkAnchor(
            state: state(elapsed: Double.nan), pressedGenerationToken: "gen-A")
        guard case .refuse(.invalidState) = nanElapsed else {
            return XCTFail("NaN elapsed_sec → invalidState, получили \(nanElapsed)")
        }
        let negativeElapsed = AgentAppDelegate.resolveBookmarkAnchor(
            state: state(elapsed: -1.0), pressedGenerationToken: "gen-A")
        guard case .refuse(.invalidState) = negativeElapsed else {
            return XCTFail("отрицательный elapsed_sec → invalidState, получили \(negativeElapsed)")
        }
    }
}

// MARK: - BM-03: полный путь с подменой IPC

private final class RecordingBookmarkProvider: IPCSocketProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _methods: [String] = []
    private var _addBookmarkParams: [String: Any]?
    private let stateResponse: String

    init(stateResponse: String) { self.stateResponse = stateResponse }

    var methods: [String] { lock.withLock { _methods } }
    var addBookmarkParams: [String: Any]? { lock.withLock { _addBookmarkParams } }

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let dict = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        let method = (dict?["method"] as? String) ?? ""
        lock.withLock {
            _methods.append(method)
            if method == "add_bookmark" { _addBookmarkParams = dict?["params"] as? [String: Any] }
        }
        let response: String
        switch method {
        case "get_recording_state": response = stateResponse
        case "add_bookmark": response = #"{"id":"x","ok":true,"result":{"bookmark":{"id":"bm-1"}}}"#
        default: response = #"{"id":"x","ok":true,"result":{}}"#
        }
        return IPCFakeServerSupport.echoingRequestID(request: payload, intoData: Data((response + "\n").utf8))
    }
}

@MainActor
final class BookmarkCreationAnchoringTests: XCTestCase {

    private func run(
        state: String, pressedToken: String?
    ) async -> (AgentAppDelegate.BookmarkCreationOutcome, RecordingBookmarkProvider) {
        let provider = RecordingBookmarkProvider(stateResponse: state)
        let ipc = IPCClient(socketProvider: provider)
        let outcome = await AgentAppDelegate.performBookmarkCreation(
            ipc: ipc, pressedGenerationToken: pressedToken)
        return (outcome, provider)
    }

    /// Нажатие в записи A, к ответу backend уже идёт запись B: add_bookmark не вызывается.
    func test_bookmark_pressed_in_A_is_not_written_to_B() async {
        let state = #"{"id":"x","ok":true,"result":{"is_recording":true,"generation_token":"gen-B","session_id":"sess-B","elapsed_sec":2.0}}"#
        let (outcome, provider) = await run(state: state, pressedToken: "gen-A")
        XCTAssertEqual(outcome, .generationChanged)
        XCTAssertEqual(provider.methods, ["get_recording_state"], "add_bookmark не должен вызываться")
    }

    /// Запись уже остановлена: «__live__»-закладка с offset 0 не создаётся.
    func test_stopped_recording_creates_no_live_bookmark() async {
        let state = #"{"id":"x","ok":true,"result":{"is_recording":false,"generation_token":null,"session_id":"__live__","elapsed_sec":0.0}}"#
        let (outcome, provider) = await run(state: state, pressedToken: "gen-A")
        XCTAssertEqual(outcome, .notRecording)
        XCTAssertEqual(provider.methods, ["get_recording_state"])
    }

    /// Совпавшее поколение: закладка уходит с session_id/offset из того же снимка.
    func test_same_generation_creates_bookmark_with_state_session() async {
        let state = #"{"id":"x","ok":true,"result":{"is_recording":true,"generation_token":"gen-A","session_id":"sess-A","elapsed_sec":90.0}}"#
        let (outcome, provider) = await run(state: state, pressedToken: "gen-A")
        XCTAssertEqual(outcome, .created(offsetSec: 90.0, sessionId: "sess-A"))
        XCTAssertEqual(provider.methods, ["get_recording_state", "add_bookmark"])
        XCTAssertEqual(provider.addBookmarkParams?["session_id"] as? String, "sess-A")
        XCTAssertEqual(provider.addBookmarkParams?["offset_sec"] as? Double, 90.0)
    }
}
