/*
 CallDialGuardTests — пока звонок жив (или исход набора неизвестен), второй платный набор не уходит.

 Раньше «Начать звонок» включалась сразу после ответа набора и оставалась доступной весь разговор:
 повторное нажатие поднимало вторую линию, а первая теряла «Положить трубку» и экстренную остановку.
 Потерянный ответ набора предлагал «убедиться, что сервис запущен» и набрать ещё раз.

 Тесты идут через настоящую кнопку и настоящий Unix-сокет с поддельным backend: без сети, звонков,
 микрофона и окон на экране. Тесты `test_control_*` проверяют сам стенд и не зависят от защиты.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Поддельный backend на Unix-сокете

private enum FakeReply {
    case result([String: Any])
    /// Соединение закрывается без ответа: запрос дошёл, ответ потерян.
    case drop
}

private final class FakeCallBackend: @unchecked Sendable {
    typealias Handler = @Sendable (_ method: String) -> FakeReply?

    let path: String
    private let serverFd: Int32
    private let handler: Handler
    private let lock = NSLock()
    private var received: [String] = []

    init(handler: @escaping Handler) throws {
        let socketPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("kdg-\(Int.random(in: 100_000...999_999)).sock")
        path = socketPath
        self.handler = handler
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.socketCreateFailed(errno: errno) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < capacity else {
            close(fd)
            throw IPCError.socketConnectFailed("путь тестового сокета слишком длинный")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: capacity) { cPtr in
                for i in 0..<capacity { cPtr[i] = 0 }
                for (i, b) in bytes.enumerated() { cPtr[i] = CChar(bitPattern: b) }
            }
        }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            close(fd)
            throw IPCError.socketConnectFailed("тестовый сервер не поднялся")
        }
        serverFd = fd
        DispatchQueue.global(qos: .userInitiated).async { [self] in serve() }
    }

    func stop() {
        shutdown(serverFd, SHUT_RDWR)
        close(serverFd)
        unlink(path)
    }

    func count(of method: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return received.filter { $0 == method }.count
    }

    private func record(_ method: String) {
        lock.lock()
        defer { lock.unlock() }
        received.append(method)
    }

    private func serve() {
        while true {
            let client = Darwin.accept(serverFd, nil, nil)
            if client < 0 { return }
            answer(client)
            close(client)
        }
    }

    private func answer(_ client: Int32) {
        var noSigpipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !data.contains(UInt8(ascii: "\n")) {
            let n = Darwin.read(client, &chunk, chunk.count)
            if n <= 0 { return }
            data.append(contentsOf: chunk[0..<n])
        }
        let line = Data(data.prefix(while: { $0 != UInt8(ascii: "\n") }))
        guard let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let method = request["method"] as? String else { return }
        record(method)
        let result: [String: Any]
        switch handler(method) ?? Self.defaultReply(method) {
        case .drop: return
        case .result(let value): result = value
        }
        let response: [String: Any] = ["id": request["id"] ?? NSNull(), "ok": true, "result": result]
        guard var out = try? JSONSerialization.data(withJSONObject: response) else { return }
        out.append(UInt8(ascii: "\n"))
        _ = out.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
    }

    private static func defaultReply(_ method: String) -> FakeReply {
        switch method {
        case "call_session_list": return .result(["sessions": [[String: Any]](), "total": 0])
        case "call_session_get": return .result(["status": "dialing"])
        case "call_session_end": return .result(["session_id": "s-live", "status": "completed"])
        default: return .result([:])
        }
    }
}

/// Запоминает заголовок и текст алерта: проверяется именно совет владельцу.
@MainActor
private final class RecordingSheetPresenter: AlertSheetPresenting {
    private(set) var texts: [String] = []

    func presentAlert(_ alert: NSAlert, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        texts.append("\(alert.messageText) \(alert.informativeText)")
        completion(nil)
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

// MARK: - Тесты

@MainActor
final class CallDialGuardTests: XCTestCase {

    nonisolated private static let phone = "+34900000000"
    private static let startTitle = "Начать звонок"

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
    }

    private struct Stand {
        let vc: CallAutomationController
        let window: NSWindow
        let start: NSButton
        let alerts: RecordingSheetPresenter
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func button(in view: NSView, titleContains part: String) throws -> NSButton {
        try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSButton }.first { $0.title.contains(part) },
                      "нет кнопки «\(part)»")
    }

    private func field(in view: NSView, label: String) throws -> NSTextField {
        try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && $0.accessibilityLabel() == label }, "нет поля «\(label)»")
    }

    /// Контроллер с построенным UI в невидимом окне; поля заполнены годным номером и целью.
    private func makeStand(socketPath: String) throws -> Stand {
        let alerts = RecordingSheetPresenter()
        AlertSheetPresentation.presenter = alerts
        let vc = CallAutomationController(ipcClient: IPCClient(socketPath: socketPath))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = vc
        XCTAssertNotNil(vc.view.window, "UI вне окна: алерты и раскладка не проверяются")
        try field(in: vc.view, label: "Номер телефона").stringValue = Self.phone
        try field(in: vc.view, label: "Цель звонка").stringValue = "цель"
        let start = try button(in: vc.view, titleContains: Self.startTitle)
        return Stand(vc: vc, window: window, start: start, alerts: alerts)
    }

    private func makeBackend(_ handler: @escaping FakeCallBackend.Handler) throws -> FakeCallBackend {
        let backend = try FakeCallBackend(handler: handler)
        addTeardownBlock { backend.stop() }
        return backend
    }

    private func press(_ button: NSButton) throws {
        let target = try XCTUnwrap(button.target as? NSObject)
        _ = target.perform(try XCTUnwrap(button.action), with: button)
    }

    @discardableResult
    private func waitUntil(attempts: Int = 200, _ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    /// Ждёт, не уйдёт ли на backend больше `expected` наборов.
    private func assertDials(_ backend: FakeCallBackend, stayAt expected: Int, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(attempts: 40) { backend.count(of: "call_start") > expected }
        XCTAssertEqual(backend.count(of: "call_start"), expected, message, file: file, line: line)
    }

    private func session(_ status: CallSession.Status, id: String = "s-live") -> CallSession {
        CallSession(sessionID: id, status: status, phone: Self.phone, goal: "цель",
                    startedAt: Date(), endedAt: nil, transcript: "", costUSD: 0)
    }

    nonisolated private static func dialSuccess() -> FakeReply {
        .result(["ok": true, "session_id": "s-live", "gateway_session_id": "vs_1", "status": "dialing"])
    }

    nonisolated private static func journal(phone: String, createdAt: Date, status: String = "dialing") -> FakeReply {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let entry: [String: Any] = [
            "id": "s-found", "phone_number": phone, "goal_text": "цель", "status": status,
            "gateway_session_id": "vs_found", "created_at": formatter.string(from: createdAt),
        ]
        return .result(["sessions": [entry], "total": 1])
    }

    // MARK: Контроли стенда

    func test_control_standIsBuilt_idleButtonEnabled() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
        XCTAssertTrue(try button(in: stand.vc.view, titleContains: "Положить трубку").isHidden)
    }

    func test_control_pressWithoutSession_sendsOneDial_andShowsLiveCall() async throws {
        let backend = try makeBackend { $0 == "call_start" ? Self.dialSuccess() : nil }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        let hangup = try button(in: stand.vc.view, titleContains: "Положить трубку")

        try press(stand.start)
        try await waitUntil { !hangup.isHidden }

        XCTAssertFalse(hangup.isHidden, "стенд не доводит набор до активного звонка")
        XCTAssertEqual(backend.count(of: "call_start"), 1)
    }

    func test_control_terminalSessions_leaveButtonEnabled() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        for status in [CallSession.Status.ended, .error] {
            stand.vc.displaySession(session(status))
            XCTAssertTrue(stand.start.isEnabled, "\(status)")
        }
        stand.vc.displaySession(nil)
        XCTAssertTrue(stand.start.isEnabled)
    }

    func test_control_pressAfterEndedSession_dials() async throws {
        let backend = try makeBackend { $0 == "call_start" ? Self.dialSuccess() : nil }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.ended, id: "s-old"))

        try press(stand.start)
        try await waitUntil { backend.count(of: "call_start") == 1 }

        XCTAssertEqual(backend.count(of: "call_start"), 1)
    }

    func test_control_definiteRefusal_returnsButton() async throws {
        let backend = try makeBackend {
            $0 == "call_start" ? .result(["ok": false, "error": "http_403"]) : nil
        }
        let stand = try makeStand(socketPath: backend.path)

        try press(stand.start)
        try await waitUntil { !stand.alerts.texts.isEmpty }

        XCTAssertTrue(stand.alerts.texts.joined().contains("http_403"), "\(stand.alerts.texts)")
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    func test_control_undeliveredDial_saysStartService_andReturnsButton() async throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")

        try press(stand.start)
        try await waitUntil { !stand.alerts.texts.isEmpty }

        XCTAssertTrue(stand.alerts.texts.joined().contains("Убедитесь, что сервис запущен"),
                      "\(stand.alerts.texts)")
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    // MARK: Живой звонок

    func test_liveSession_disablesStartButton() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        for status in [CallSession.Status.dialing, .connected, .talking, .ending] {
            stand.vc.displaySession(session(status))
            XCTAssertFalse(stand.start.isEnabled, "\(status): можно набрать второй звонок")
            stand.vc.displaySession(session(.ended))
            XCTAssertTrue(stand.start.isEnabled, "после конца звонка кнопка не вернулась (\(status))")
        }
    }

    func test_pressDuringLiveSession_sendsNoDial() async throws {
        let backend = try makeBackend { $0 == "call_start" ? Self.dialSuccess() : nil }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        for status in [CallSession.Status.dialing, .talking, .ending] {
            stand.vc.displaySession(session(status))
            try press(stand.start)
            try await assertDials(backend, stayAt: 0, "\(status): ушёл набор поверх живого звонка")
        }
    }

    func test_successfulDial_keepsButtonDisabled_untilHangupConfirmed() async throws {
        let backend = try makeBackend { $0 == "call_start" ? Self.dialSuccess() : nil }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        let hangup = try button(in: stand.vc.view, titleContains: "Положить трубку")

        try press(stand.start)
        try await waitUntil { !hangup.isHidden }
        XCTAssertFalse(stand.start.isEnabled, "идёт звонок, а набор доступен")

        stand.vc.applyHangupOutcome(.unknown, sessionID: "s-live")
        XCTAssertFalse(stand.start.isEnabled, "неизвестный исход завершения не освобождает набор")

        stand.vc.applyHangupOutcome(.ended, sessionID: "s-live")
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    func test_emergencyStop_releasesButtonOnlyWhenConfirmed() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.ending))

        stand.vc.applyEmergencyStopOutcome(.failed("x"), sessionID: "s-live", statusBeforeStop: .talking)
        XCTAssertFalse(stand.start.isEnabled, "восстановленный после сбоя звонок жив")

        stand.vc.applyEmergencyStopOutcome(.ended, sessionID: "s-live", statusBeforeStop: .talking)
        XCTAssertTrue(stand.start.isEnabled)
    }

    // MARK: Неизвестный исход набора

    /// Первый «клик» после потерянного ответа снимает блокировку и НЕ набирает; второй набирает.
    private func assertUnknownDialNeedsExplicitUnlock(reply: @escaping @Sendable () -> FakeReply) async throws {
        let backend = try makeBackend { $0 == "call_start" ? reply() : nil }
        let stand = try makeStand(socketPath: backend.path)

        try press(stand.start)
        try await waitUntil { !stand.alerts.texts.isEmpty }
        let alert = stand.alerts.texts.joined()
        XCTAssertTrue(alert.contains("мог начаться"), alert)
        XCTAssertFalse(alert.contains("Убедитесь, что сервис запущен"), alert)
        XCTAssertNotEqual(stand.start.title, Self.startTitle, "кнопка приглашает набрать повторно")
        XCTAssertTrue(stand.start.isEnabled, "блокировка без выхода")

        try press(stand.start)
        try await assertDials(backend, stayAt: 1, "первое нажатие после неизвестного исхода набрало снова")
        try await waitUntil { stand.start.title == Self.startTitle && stand.start.isEnabled }
        XCTAssertEqual(stand.start.title, Self.startTitle)
        XCTAssertTrue(stand.start.isEnabled, "после явной разблокировки набор недоступен")

        try press(stand.start)
        try await waitUntil { backend.count(of: "call_start") >= 2 }
        XCTAssertEqual(backend.count(of: "call_start"), 2)
        try await waitUntil { stand.alerts.texts.count >= 2 }
    }

    func test_lostDialResponse_doesNotInviteRedial() async throws {
        try await assertUnknownDialNeedsExplicitUnlock { .drop }
    }

    func test_gatewayDialUnknown_doesNotInviteRedial() async throws {
        try await assertUnknownDialNeedsExplicitUnlock {
            .result(["ok": false, "error": "gateway_dial_unknown"])
        }
    }

    func test_lostDialResponse_adoptsFreshLiveCallFromJournal() async throws {
        let backend = try makeBackend { method in
            switch method {
            case "call_start": return .drop
            case "call_session_list": return Self.journal(phone: Self.phone, createdAt: Date())
            default: return nil
            }
        }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        let hangup = try button(in: stand.vc.view, titleContains: "Положить трубку")

        try press(stand.start)
        try await waitUntil { !hangup.isHidden }

        XCTAssertFalse(hangup.isHidden, "найденный в журнале звонок не получил управление")
        XCTAssertFalse(try button(in: stand.vc.view, titleContains: "ЭКСТРЕННО").isHidden)
        XCTAssertFalse(stand.start.isEnabled)
        XCTAssertTrue(stand.vc.hasSessionTimers, "найденный звонок не опрашивается")
        try await assertDials(backend, stayAt: 1, "набор повторён автоматически")
    }

    // MARK: Потерянный звонок

    private static let unlockTitle = "Разблокировать набор"

    private func failPolls(_ vc: CallAutomationController, _ count: Int, sessionID: String = "s-live") {
        for _ in 0..<count { vc.applySessionPoll(nil, sessionID: sessionID) }
    }

    func test_unreadableCallStatus_offersExplicitUnlock_notAForeverLock() async throws {
        let backend = try makeBackend { $0 == "call_start" ? Self.dialSuccess() : nil }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        let hangup = try button(in: stand.vc.view, titleContains: "Положить трубку")
        stand.vc.displaySession(session(.talking, id: "s-lost"))

        failPolls(stand.vc, CallAutomationController.lostPollThreshold - 1, sessionID: "s-lost")
        XCTAssertFalse(stand.start.isEnabled, "короткий сбой опроса не освобождает набор")
        failPolls(stand.vc, 1, sessionID: "s-lost")
        XCTAssertTrue(stand.start.isEnabled, "потерянный звонок запер набор навсегда")
        XCTAssertEqual(stand.start.title, Self.unlockTitle)

        try press(stand.start)
        try await assertDials(backend, stayAt: 0, "разблокировка сразу набрала номер")
        XCTAssertEqual(stand.start.title, Self.startTitle)
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertFalse(hangup.isHidden, "управление старым звонком пропало до нового набора")

        try press(stand.start)
        try await waitUntil { backend.count(of: "call_start") == 1 && stand.start.title == Self.startTitle }
        XCTAssertEqual(backend.count(of: "call_start"), 1)
        XCTAssertFalse(stand.start.isEnabled, "новый звонок не защищён")
    }

    func test_readableStatusAgain_restoresGuard_andTerminalStatusReleases() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.talking))
        failPolls(stand.vc, CallAutomationController.lostPollThreshold)
        try press(stand.start)

        stand.vc.applySessionPoll(["result": ["status": "talking"]], sessionID: "s-live")
        XCTAssertFalse(stand.start.isEnabled, "звонок снова виден, а набор остался разрешён")

        failPolls(stand.vc, CallAutomationController.lostPollThreshold)
        XCTAssertEqual(stand.start.title, Self.unlockTitle, "прежнее разрешение не переживает восстановление")
        stand.vc.applySessionPoll(["result": ["status": "completed"]], sessionID: "s-live")
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    func test_failedPollsOfAnotherSession_doNotReleaseCurrentOne() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        stand.vc.displaySession(session(.talking))
        failPolls(stand.vc, CallAutomationController.lostPollThreshold * 2, sessionID: "s-other")
        XCTAssertFalse(stand.start.isEnabled)
    }

    func test_gatewayNoSessionID_doesNotInviteRedial() async throws {
        // Шлюз принял звонок, но не вернул идентификатор: линия могла подняться.
        try await assertUnknownDialNeedsExplicitUnlock {
            .result(["ok": false, "error": "gateway_no_session_id"])
        }
    }

    // MARK: Звонок, который не удаётся завершить

    private func poll(_ vc: CallAutomationController, status: String = "talking",
                      sessionID: String = "s-stuck") {
        vc.applySessionPoll(["result": ["status": status]], sessionID: sessionID)
    }

    func test_unconfirmedHangup_offersExplicitUnlock_whenCallStillReadsLive() async throws {
        let backend = try makeBackend { $0 == "call_start" ? Self.dialSuccess() : nil }
        let stand = try makeStand(socketPath: backend.path)
        defer { stand.vc.stopSessionPollingForTesting() }
        let hangup = try button(in: stand.vc.view, titleContains: "Положить трубку")
        stand.vc.displaySession(session(.talking, id: "s-stuck"))

        stand.vc.applyHangupOutcome(.failed("hangup_failed"), sessionID: "s-stuck")
        XCTAssertFalse(stand.start.isEnabled, "сам отказ завершения набор не освобождает")
        poll(stand.vc)

        XCTAssertEqual(stand.start.title, Self.unlockTitle, "звонок не завершить, а набор заперт без выхода")
        XCTAssertTrue(stand.start.isEnabled)
        try press(stand.start)
        try await assertDials(backend, stayAt: 0, "разблокировка сразу набрала номер")
        XCTAssertEqual(stand.start.title, Self.startTitle)
        poll(stand.vc)
        XCTAssertTrue(stand.start.isEnabled, "следующий опрос отнял явное разрешение")
        XCTAssertFalse(hangup.isHidden, "управление старым звонком пропало до нового набора")

        try press(stand.start)
        try await waitUntil { backend.count(of: "call_start") == 1 && stand.start.title == Self.startTitle }
        XCTAssertEqual(backend.count(of: "call_start"), 1)
        XCTAssertFalse(stand.start.isEnabled, "новый звонок не защищён")
    }

    func test_unconfirmedEmergencyStop_offersExplicitUnlock_whenCallStillReadsLive() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.ending, id: "s-stuck"))

        stand.vc.applyEmergencyStopOutcome(.unknown, sessionID: "s-stuck", statusBeforeStop: .talking)
        poll(stand.vc)

        XCTAssertEqual(stand.start.title, Self.unlockTitle)
        XCTAssertTrue(stand.start.isEnabled)
    }

    func test_control_readablePollsWithoutEndAttempt_neverOfferUnlock() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.talking, id: "s-stuck"))
        for _ in 0..<(CallAutomationController.lostPollThreshold * 2) { poll(stand.vc) }
        XCTAssertFalse(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    func test_control_unconfirmedHangup_thenTerminalPoll_releasesNormally() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.talking, id: "s-stuck"))
        stand.vc.applyHangupOutcome(.unknown, sessionID: "s-stuck")
        poll(stand.vc, status: "completed")
        XCTAssertTrue(stand.start.isEnabled)
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    func test_control_unconfirmedHangup_doesNotUnlockOtherSessions() throws {
        let stand = try makeStand(socketPath: "/nonexistent-krab-ear-test.sock")
        defer { stand.vc.stopSessionPollingForTesting() }
        stand.vc.displaySession(session(.talking, id: "s-stuck"))
        stand.vc.applyHangupOutcome(.failed("hangup_failed"), sessionID: "s-stuck")

        poll(stand.vc, sessionID: "s-other")
        XCTAssertFalse(stand.start.isEnabled, "чужой опрос открыл разблокировку")

        poll(stand.vc)
        stand.vc.displaySession(session(.talking, id: "s-next"))
        poll(stand.vc, sessionID: "s-next")
        XCTAssertFalse(stand.start.isEnabled, "несостоявшееся завершение перешло на следующий звонок")
        XCTAssertEqual(stand.start.title, Self.startTitle)
    }

    // MARK: Разбор потерянного ответа

    func test_thrownDialError_separatesNotSentFromUnknown() {
        XCTAssertEqual(CallDialOutcome.from(error: IPCError.socketConnectFailed("x")), .notDelivered)
        XCTAssertEqual(CallDialOutcome.from(error: IPCError.socketCreateFailed(errno: 24)), .notDelivered)
        XCTAssertEqual(CallDialOutcome.from(error: IPCError.backendError("x")), .failed("backend_error"))
        for error in [IPCError.timeout, .readFailed, .writeFailed, .invalidResponse] {
            XCTAssertEqual(CallDialOutcome.from(error: error), .missingResponse, "\(error)")
        }
    }

    func test_journalMatch_requiresFreshLiveGatewayLineForSamePhone() {
        let pressed = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15T08:00:00 UTC
        func match(_ changes: [String: Any]) -> CallDialRecovery.Match? {
            var entry: [String: Any] = [
                "id": "s1", "phone_number": Self.phone, "status": "dialing",
                "gateway_session_id": "vs_1", "created_at": "2027-01-15T08:00:03",
            ]
            entry.merge(changes) { _, new in new }
            return CallDialRecovery.liveMatch(
                in: ["result": ["sessions": [entry]]], phone: Self.phone, dialStartedAt: pressed)
        }
        XCTAssertEqual(match([:]), CallDialRecovery.Match(sessionID: "s1", status: .dialing))
        XCTAssertNil(match(["created_at": "2027-01-15T07:50:00"]), "старая незакрытая запись")
        XCTAssertNil(match(["phone_number": "+34900000001"]))
        XCTAssertNil(match(["gateway_session_id": ""]), "журнальная запись без линии")
        for status in ["completed", "failed", "idle", "ending", "weird"] {
            XCTAssertNil(match(["status": status]), status)
        }
        XCTAssertNil(CallDialRecovery.liveMatch(in: nil, phone: Self.phone, dialStartedAt: pressed))
    }
}
