import XCTest
@testable import KrabEarAgent

final class MainThreadSyncIPCGateTests: XCTestCase {
    @MainActor
    func test_realSyncOverloadsRefuseBeforeSocketIO() {
        XCTAssertTrue(Thread.isMainThread)
        // Несуществующий путь: socketConnectFailed означал бы обход гейта.
        let client = IPCClient(socketPath: "/nonexistent/pr9.sock")
        for call in [
            { try client.call(method: "ping") },
            { try client.call(method: "ping", timeoutSec: 1) },
        ] {
            XCTAssertThrowsError(try call()) { error in
                XCTAssertTrue(error is MainThreadSyncIPCRefusal)
                XCTAssertFalse(error is IPCError, "Запрет нельзя превращать в recovery/restart")
            }
        }
    }

    @MainActor
    func test_allowlistedMainCallPassesPolicy_withoutOpeningProductionAllowlist() throws {
        XCTAssertTrue(Thread.isMainThread)
        try MainThreadSyncIPCGate.validate(method: "fixture", isMainThread: Thread.isMainThread, allowlist: ["fixture"])
        XCTAssertThrowsError(try MainThreadSyncIPCGate.validate(method: "other", isMainThread: true, allowlist: ["fixture"]))
        XCTAssertTrue(MainThreadSyncIPCGate.mainThreadAllowlist.isEmpty)
    }

    func test_backgroundSyncCallPassesPolicy() throws {
        try MainThreadSyncIPCGate.validate(method: "ping", isMainThread: false)
    }

    @MainActor
    func test_asyncMainCallStillReachesProvider() async throws {
        actor Provider: IPCSocketProviding {
            func send(payload: Data, timeoutSec: Int) async throws -> Data {
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                return try JSONSerialization.data(withJSONObject: [
                    "id": try XCTUnwrap(request["id"] as? String),
                    "ok": true, "result": ["status": "fixture"],
                ])
            }
        }
        let client = IPCClient(socketProvider: Provider())
        let response = try await client.callAsync(method: "ping")
        XCTAssertEqual((response["result"] as? [String: Any])?["status"] as? String, "fixture")
    }
}
