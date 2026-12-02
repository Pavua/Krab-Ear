/*
 VoiceGatewayBearerTargetTests — куда уходит сохранённый ключ Voice Gateway (W04-01, W04-02, P1).

 Инвариант: ключ уходит только на адрес, который backend подтвердил (сохранил).
 Отказ записи, ошибка и неизвестный исход — ключ не отправлять. Ошибка чтения
 credential — не «пустой ключ».

 Было:
   - W04-01: карточка применяла адрес к разговору с AI до ответа backend; отклонённый
     адрес получал сохранённый ключ в следующем разговоре.
   - W04-02: «Проверить подключение» брала адрес из поля сразу, не дожидаясь записи;
     неподтверждённый хост, ответивший 2xx на /health, получал Bearer. Сбой чтения
     credential превращался в пустой ключ и итог «ключ нужен».

 Только вымышленные ключи и хосты *.vg.test; сеть — URLProtocol-заглушка,
 backend — локальный Unix-сокет во временном каталоге. Реального Keychain нет.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

/// Заглушка сети: любой хост отвечает 2xx на /health; маршрут с авторизацией — 200 только
/// с вымышленным ключом. Журнал хранит хост, путь и заголовок Authorization.
final class VGBearerStubProtocol: URLProtocol {
    struct Seen: Equatable { let host: String; let path: String; let auth: String? }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var log: [Seen] = []

    static func reset() { lock.lock(); log = []; lock.unlock() }
    static var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return log }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let path = request.url?.path ?? ""
        let auth = request.value(forHTTPHeaderField: "Authorization")
        Self.lock.lock(); Self.log.append(Seen(host: host, path: path, auth: auth)); Self.lock.unlock()
        let code: Int
        if path == "/health" { code = 200 }
        else if path == "/v1/settings/conversation" {
            code = auth == "Bearer \(VoiceGatewayBearerTargetTests.fictionalKey)" ? 200 : 401
        } else { code = 404 }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"status":"ok"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Минимальный backend на Unix-сокете: на каждый метод — заданный `result`.
private final class FakeCredentialBackend: @unchecked Sendable {
    let path: String
    private let serverFd: Int32
    private let results: [String: [String: Any]]

    init(results: [String: [String: Any]]) throws {
        let socketPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("kvg-\(Int.random(in: 100_000...999_999)).sock")
        path = socketPath
        self.results = results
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
        let response: [String: Any] = ["id": request["id"] ?? NSNull(), "ok": true,
                                       "result": results[method] ?? [:]]
        guard var out = try? JSONSerialization.data(withJSONObject: response) else { return }
        out.append(UInt8(ascii: "\n"))
        _ = out.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
    }
}

@MainActor
final class VoiceGatewayBearerTargetTests: XCTestCase {
    nonisolated static let fictionalKey = "test-key-fictional-w04"
    private static let confirmedURL = "http://confirmed.vg.test"
    private static let unconfirmedHost = "unconfirmed.vg.test"

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        VGBearerStubProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VGBearerStubProtocol.self]
        HistoryPanelController.voiceGatewayProbeConfigurationForTesting = config
    }

    override func tearDown() {
        HistoryPanelController.voiceGatewayProbeConfigurationForTesting = nil
        super.tearDown()
    }

    // MARK: - Стенд

    private func makeBackend(key: String = fictionalKey) throws -> FakeCredentialBackend {
        let backend = try FakeCredentialBackend(results: [
            "get_voice_gateway_credential": ["voice_gateway_api_key": key,
                                             "voice_gateway_url": Self.confirmedURL],
        ])
        addTeardownBlock { backend.stop() }
        return backend
    }

    private func makeController(socketPath: String = "/nonexistent-krab-ear-test.sock",
                                saved: Bool) -> HistoryPanelController {
        let ipc = IPCClient(socketPath: socketPath)
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            settingsCommitter: { _ in Task { saved } },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
    }

    private func spin(_ seconds: TimeInterval = 0.3) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Проверка запущена и завершилась (итог записан в «Подробности»).
    private func waitCheckFinished(_ controller: HistoryPanelController) {
        waitUntil { !controller.lastVoiceGatewayCheckDetails.isEmpty
            && !controller.voiceGatewayConnectionView.isChecking }
    }

    private func press(_ button: NSButton) throws {
        let target = try XCTUnwrap(button.target as? NSObject)
        _ = target.perform(try XCTUnwrap(button.action), with: button)
    }

    // MARK: - W04-01: адрес к разговору — только после подтверждённой записи

    func test_rejectedURL_neverReachesConversation_andFieldReverts() throws {
        let controller = makeController(saved: false)
        let vc = try XCTUnwrap(controller.conversationVC)
        let before = vc.config.httpBaseURLString
        let card = controller.voiceGatewayConnectionView
        card.urlField.stringValue = "http://rejected.vg.test"

        controller.commitVoiceGatewayURL("http://rejected.vg.test")
        spin()

        XCTAssertEqual(vc.config.httpBaseURLString, before,
                       "отклонённый адрес попал в разговор вместе с сохранённым ключом")
        waitUntil { card.urlField.stringValue == AgentSettings.default.voiceGatewayURL }
        XCTAssertEqual(card.urlField.stringValue, AgentSettings.default.voiceGatewayURL,
                       "поле оставило адрес, который backend не принял")
    }

    func test_control_confirmedURL_reachesConversation() throws {
        let controller = makeController(saved: true)
        let vc = try XCTUnwrap(controller.conversationVC)
        controller.commitVoiceGatewayURL("http://10.0.0.2:8090/")
        waitUntil { vc.config.httpBaseURLString == "http://10.0.0.2:8090" }
        XCTAssertEqual(vc.config.httpBaseURLString, "http://10.0.0.2:8090")
    }

    // MARK: - W04-02: проверка подключения

    func test_check_neverSendsBearerToUnconfirmedHost() throws {
        let backend = try makeBackend()
        let controller = makeController(socketPath: backend.path, saved: false)
        let card = controller.voiceGatewayConnectionView
        card.setURL(Self.confirmedURL)
        card.urlField.stringValue = "http://\(Self.unconfirmedHost)"

        try press(card.checkButton)
        waitCheckFinished(controller)

        let leaked = VGBearerStubProtocol.seen.filter { $0.host == Self.unconfirmedHost && $0.auth != nil }
        XCTAssertEqual(leaked, [], "сохранённый ключ ушёл на неподтверждённый адрес")
    }

    func test_check_unreadableCredential_isNotEmptyKey() throws {
        // Сокета нет: credential не прочитан. Это не «ключа нет» — маршрут с авторизацией
        // без ключа не опрашиваем, итог «ключ нужен» был бы неправдой.
        let controller = makeController(saved: true)
        controller.voiceGatewayConnectionView.setURL(Self.confirmedURL)

        controller.runVoiceGatewayCheck()
        waitCheckFinished(controller)

        let authProbes = VGBearerStubProtocol.seen.filter { $0.path == "/v1/settings/conversation" }
        XCTAssertEqual(authProbes, [], "сбой чтения credential прочитан как пустой ключ")
    }

    func test_control_confirmedHost_getsBearerOnAuthRouteOnly() throws {
        let backend = try makeBackend()
        let controller = makeController(socketPath: backend.path, saved: true)
        controller.voiceGatewayConnectionView.setURL(Self.confirmedURL)

        controller.runVoiceGatewayCheck()
        waitCheckFinished(controller)

        let withKey = VGBearerStubProtocol.seen.filter { $0.auth != nil }
        XCTAssertEqual(withKey, [VGBearerStubProtocol.Seen(host: "confirmed.vg.test",
                                                           path: "/v1/settings/conversation",
                                                           auth: "Bearer \(Self.fictionalKey)")])
        XCTAssertFalse(controller.lastVoiceGatewayCheckDetails.contains(Self.fictionalKey))
    }

    func test_checkTarget_credentialWithoutKeyField_isUnknownKey() {
        let target = HistoryPanelController.voiceGatewayCheckTarget(
            fieldURL: Self.confirmedURL + "/", credential: ["voice_gateway_url": Self.confirmedURL])
        XCTAssertEqual(target.base, Self.confirmedURL)
        XCTAssertNil(target.apiKey, "нет поля ключа в ответе — ключ неизвестен, а не пустой")
    }

    func test_control_checkTarget_confirmedFieldGetsKey() {
        let target = HistoryPanelController.voiceGatewayCheckTarget(
            fieldURL: " \(Self.confirmedURL)/ ",
            credential: ["voice_gateway_url": Self.confirmedURL, "voice_gateway_api_key": Self.fictionalKey])
        XCTAssertEqual(target.base, Self.confirmedURL)
        XCTAssertEqual(target.apiKey, Self.fictionalKey)
        XCTAssertNil(target.note)
    }

    func test_control_noSavedKey_sendsNoAuthorization() throws {
        let backend = try makeBackend(key: "")
        let controller = makeController(socketPath: backend.path, saved: true)
        controller.voiceGatewayConnectionView.setURL(Self.confirmedURL)

        controller.runVoiceGatewayCheck()
        waitCheckFinished(controller)

        XCTAssertFalse(VGBearerStubProtocol.seen.isEmpty, "проверка не дошла до сети")
        XCTAssertEqual(VGBearerStubProtocol.seen.filter { $0.auth != nil }, [])
    }
}
