/*
 CallInterveneStateTests — кнопка «Вмешаться» не рапортует о ложном успехе.

 Раньше контроллер звал `let _ = try? ipcClient.call(...)` и переключал кнопку при любом
 исходе: отказ `gateway_agent_control_unavailable` (в payload, конверт `ok: true`) и таймаут
 выглядели как взятое управление. Тесты чистые: без окна, сети, микрофона и backend.
*/

import XCTest
@testable import KrabEarAgent

final class CallInterveneStateTests: XCTestCase {

    // MARK: - Хелперы

    private func session(_ id: String, _ status: CallSession.Status = .talking) -> CallSession {
        CallSession(
            sessionID: id, status: status, phone: "+34911234567", goal: "Test",
            startedAt: nil, endedAt: nil, transcript: "", costUSD: 0, errorMessage: nil
        )
    }

    private func boundState(_ id: String = "s-1") -> CallInterveneState {
        var state = CallInterveneState()
        state.bind(session: session(id))
        return state
    }

    /// Ответ ровно в том виде, в каком его отдаёт IPC: JSON-строка через строгий конверт.
    private func wire(_ json: String) throws -> [String: Any] {
        try IPCWire.parseEnvelope(Data((json + "\n").utf8), expectedID: nil)
    }

    private func localSuccess(_ id: String, botActive: Bool) throws -> [String: Any] {
        try wire(#"{"id":"r","ok":true,"result":{"ok":true,"session_id":"\#(id)","bot_active":\#(botActive),"scope":"local_only"}}"#)
    }

    // MARK: - Разбор ответа

    func test_gatewayRefusalInPayload_isRefusal_notSuccess() throws {
        var state = boundState()
        let request = try XCTUnwrap(state.begin())
        let response = try wire(#"{"id":"r","ok":true,"result":{"ok":false,"error":"gateway_agent_control_unavailable","session_id":"s-1","message":"x"}}"#)

        let outcome = CallInterveneOutcome.parse(response, request: request)
        XCTAssertEqual(outcome, .refused(code: "gateway_agent_control_unavailable"))

        let notice = try XCTUnwrap(state.finish(request, outcome: outcome))
        XCTAssertFalse(state.isMarkedLocally)
        XCTAssertEqual(state.buttonTitle, "Вмешаться")
        XCTAssertTrue(state.isButtonEnabled)
        XCTAssertTrue(notice.message.contains("не повлияла"), notice.message)
    }

    func test_documentedLocalSuccess_isLocalOnly() throws {
        var state = boundState()
        let takeover = try XCTUnwrap(state.begin())
        XCTAssertEqual(takeover.method, "call_intervene")
        let response = try localSuccess("s-1", botActive: false)
        XCTAssertEqual(CallInterveneOutcome.parse(response, request: takeover), .localOnly)

        _ = state.finish(takeover, outcome: .localOnly)
        let resume = try XCTUnwrap(state.begin())
        let resumed = try localSuccess("s-1", botActive: true)
        XCTAssertEqual(CallInterveneOutcome.parse(resumed, request: resume), .localOnly)
    }

    func test_unexpectedSuccessShapes_areUnconfirmed() throws {
        var state = boundState()
        let request = try XCTUnwrap(state.begin())
        for result in [
            #"{}"#,
            #"{"ok":true}"#,
            #"{"ok":true,"session_id":"s-1","bot_active":false}"#,
            #"{"ok":true,"session_id":"s-1","bot_active":false,"scope":"gateway"}"#,
            #"{"ok":true,"session_id":"s-2","bot_active":false,"scope":"local_only"}"#,
            #"{"ok":true,"session_id":"s-1","bot_active":true,"scope":"local_only"}"#,
            #"{"ok":1,"session_id":"s-1","bot_active":false,"scope":"local_only"}"#,
            #"{"ok":true,"session_id":"s-1","bot_active":0,"scope":"local_only"}"#,
        ] {
            let response = try wire(#"{"id":"r","ok":true,"result":\#(result)}"#)
            XCTAssertEqual(CallInterveneOutcome.parse(response, request: request), .unconfirmed, result)
        }
        XCTAssertEqual(CallInterveneOutcome.parse([:], request: request), .unconfirmed)
    }

    func test_errorEnvelopeAndThrownErrors() throws {
        var state = boundState()
        let request = try XCTUnwrap(state.begin())
        XCTAssertEqual(
            CallInterveneOutcome.parse(["error": ["code": "internal_error"]], request: request),
            .refused(code: "internal_error"))
        XCTAssertEqual(
            CallInterveneOutcome.from(error: IPCError.backendError("boom")),
            .refused(code: "backend_error"))
        for error in [IPCError.timeout, IPCError.readFailed, IPCError.invalidResponse,
                      IPCError.socketConnectFailed("x")] {
            XCTAssertEqual(CallInterveneOutcome.from(error: error), .unconfirmed, "\(error)")
        }
    }

    // MARK: - Состояние кнопки

    func test_localSuccess_togglesOnlyLocalMark_andSaysSo() throws {
        var state = boundState()
        let takeover = try XCTUnwrap(state.begin())
        let marked = try XCTUnwrap(state.finish(takeover, outcome: .localOnly))
        XCTAssertTrue(state.isMarkedLocally)
        XCTAssertEqual(state.buttonTitle, "Снять пометку", "локальный успех не «бот передан оператору»")
        XCTAssertTrue(marked.message.contains("только в журнале"), marked.message)
        XCTAssertTrue(marked.message.contains("не влияет"), marked.message)

        let resume = try XCTUnwrap(state.begin())
        XCTAssertEqual(resume.method, "call_resume_bot")
        let cleared = try XCTUnwrap(state.finish(resume, outcome: .localOnly))
        XCTAssertFalse(state.isMarkedLocally)
        XCTAssertEqual(state.buttonTitle, "Вмешаться")
        XCTAssertTrue(cleared.message.contains("не влияет"), cleared.message)
    }

    func test_failureKeepsPreviousState_inBothDirections() throws {
        for outcome in [CallInterveneOutcome.unconfirmed, .refused(code: "backend_error")] {
            var state = boundState()
            let first = try XCTUnwrap(state.begin())
            XCTAssertNotNil(state.finish(first, outcome: outcome))
            XCTAssertFalse(state.isMarkedLocally)

            let second = try XCTUnwrap(state.begin())
            XCTAssertTrue(second.takeover, "после отказа повторяется та же команда")
            _ = state.finish(second, outcome: .localOnly)
            let resume = try XCTUnwrap(state.begin())
            XCTAssertNotNil(state.finish(resume, outcome: outcome))
            XCTAssertTrue(state.isMarkedLocally, "отказ resume не снимает пометку")
        }
    }

    func test_secondClickWhileInFlight_isIgnored() throws {
        var state = boundState()
        let request = try XCTUnwrap(state.begin())
        XCTAssertFalse(state.isButtonEnabled)
        XCTAssertNil(state.begin())
        // Опрос статуса перерисовывает ту же сессию: запрос в полёте не теряется.
        state.bind(session: session("s-1", .connected))
        XCTAssertFalse(state.isButtonEnabled)
        XCTAssertNotNil(state.finish(request, outcome: .localOnly))
        XCTAssertTrue(state.isButtonEnabled)
        XCTAssertNil(state.finish(request, outcome: .unconfirmed), "повтор того же ответа отбрасывается")
    }

    func test_staleResponseForPreviousSession_isIgnored() throws {
        var state = boundState("s-1")
        let old = try XCTUnwrap(state.begin())
        state.bind(session: session("s-2"))
        XCTAssertTrue(state.isButtonEnabled)
        let current = try XCTUnwrap(state.begin())

        XCTAssertNil(state.finish(old, outcome: .localOnly))
        XCTAssertFalse(state.isMarkedLocally)
        XCTAssertFalse(state.isButtonEnabled, "чужой ответ не освобождает текущий запрос")
        XCTAssertNotNil(state.finish(current, outcome: .localOnly))
    }

    func test_endedSession_dropsMarkAndInFlightRequest() throws {
        for status in [CallSession.Status.ended, .error] {
            var state = boundState()
            let first = try XCTUnwrap(state.begin())
            _ = state.finish(first, outcome: .localOnly)
            let request = try XCTUnwrap(state.begin())
            state.bind(session: session("s-1", status))
            XCTAssertNil(state.finish(request, outcome: .localOnly))
            XCTAssertFalse(state.isMarkedLocally)
            XCTAssertFalse(state.isButtonEnabled)
            XCTAssertNil(state.begin())
        }
    }

    /// Неудачная экстренная остановка временно ставит `.ending` и возвращает прежний статус.
    func test_endingStatus_keepsBinding() throws {
        var state = boundState()
        let first = try XCTUnwrap(state.begin())
        _ = state.finish(first, outcome: .localOnly)
        state.bind(session: session("s-1", .ending))
        state.bind(session: session("s-1", .talking))
        XCTAssertTrue(state.isMarkedLocally)
    }

    func test_noSession_nothingToSend() {
        var state = CallInterveneState()
        XCTAssertNil(state.begin())
        XCTAssertFalse(state.isButtonEnabled)
        state.bind(session: nil)
        XCTAssertNil(state.begin())
    }

    // MARK: - Проводка контроллера

    func test_controllerAppliesOnlyParsedOutcome() throws {
        var root = URL(fileURLWithPath: #filePath)
        while root.path != "/", !FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Sources/KrabEarAgent").path) { root.deleteLastPathComponent() }
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/KrabEarAgent/CallAutomationController.swift"),
            encoding: .utf8)
        for token in ["interveneState.begin()", "CallInterveneOutcome.parse(response, request: request)",
                      "CallInterveneOutcome.from(error: error)", "interveneState.finish(request, outcome: outcome)",
                      "interveneState.bind(session: session)"] {
            XCTAssertTrue(text.contains(token), "контроллер обходит правило: \(token)")
        }
        XCTAssertEqual(
            text.components(separatedBy: "interveneButton.title =").count - 1, 1,
            "заголовок кнопки меняется только из состояния")
        XCTAssertTrue(text.contains("interveneButton.title = interveneState.buttonTitle"))
    }
}
