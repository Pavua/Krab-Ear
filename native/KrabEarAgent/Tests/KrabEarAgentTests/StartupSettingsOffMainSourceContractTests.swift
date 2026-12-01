/*
 PR 9: чтение настроек на старте вне main-потока.
 Чистая часть — разбор ответа `get_settings`: только строго булев `ok == true` даёт
 настройки, всё остальное → nil (дальше fail-closed: privacy включён).
 Без окон, без реального сокета: IPC через тестовый socketProvider.
*/

import XCTest
@testable import KrabEarAgent

@MainActor
final class StartupSettingsOffMainSourceContractTests: XCTestCase {
    private actor Backend: IPCSocketProviding {
        private(set) var reads = 0
        func send(payload: Data, timeoutSec: Int) async throws -> Data {
            let request = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
            guard request?["method"] as? String == "get_settings" else { throw IPCError.invalidResponse }
            reads += 1
            return try JSONSerialization.data(withJSONObject: [
                "ok": true, "result": ["privacy_mode_enabled": false, "overlay_opacity_percent": 40],
            ])
        }
    }

    private let defaults = IsolatedUserDefaultsDomain(scope: "StartupSettingsOffMainSourceContractTests")

    override func tearDown() async throws {
        defaults.removePersistentDomain()
        try await super.tearDown()
    }

    func test_confirmedPayload_onlyForStrictBoolOk() {
        let result: [String: Any] = ["privacy_mode_enabled": false]
        XCTAssertNotNil(AgentAppDelegate.confirmedSettingsPayload(from: ["ok": true, "result": result]))
        XCTAssertNil(AgentAppDelegate.confirmedSettingsPayload(from: nil))
        XCTAssertNil(AgentAppDelegate.confirmedSettingsPayload(from: ["ok": false, "result": result]))
        XCTAssertNil(AgentAppDelegate.confirmedSettingsPayload(from: ["ok": "true", "result": result]))
        XCTAssertNil(AgentAppDelegate.confirmedSettingsPayload(from: ["ok": 1, "result": result]))
        XCTAssertNil(AgentAppDelegate.confirmedSettingsPayload(from: ["ok": true]))
        XCTAssertNil(AgentAppDelegate.confirmedSettingsPayload(from: ["ok": true, "result": "x"]))
    }

    func test_loadStartupSettings_readsAsync_andReturnsResult() async throws {
        let backend = Backend()
        let delegate = AgentAppDelegate(options: LaunchOptions(arguments: []), userDefaults: defaults.defaults)
        delegate.ipcClient = IPCClient(socketProvider: backend)
        let loaded = await delegate.loadStartupSettings()
        let payload = try XCTUnwrap(loaded)
        XCTAssertEqual(payload["privacy_mode_enabled"] as? Bool, false)
        let reads = await backend.reads
        XCTAssertEqual(reads, 1)
        // Чтение само по себе ничего не применяет: privacy остаётся в дефолте fail-closed.
        XCTAssertTrue(delegate.privacyModeEnabled)
    }
}
