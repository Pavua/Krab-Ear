/*
 IPCPrivacyPolicyRefusalTests — отказ `privacy_policy_unknown` отличим от неизвестного исхода.

 Импорт настроек и восстановление из копии при неизвестной приватности отклоняются
 backend'ом без записи: владельцу нужна причина и подсказка про кнопку ремонта.
 Тесты чистые: без окна, сети и backend.
*/

import XCTest
@testable import KrabEarAgent

final class IPCPrivacyPolicyRefusalTests: XCTestCase {

    private func parse(_ json: String, expectedID: String? = nil) throws -> [String: Any] {
        try IPCWire.parseEnvelope(Data((json + "\n").utf8), expectedID: expectedID)
    }

    private let refusal = #"{"id":"r","ok":false,"error":{"code":"privacy_policy_unknown","message":"x"}}"#

    func test_explicitRefusal_isTypedAndPointsToRepairButton() {
        XCTAssertThrowsError(try parse(refusal, expectedID: "r")) { error in
            XCTAssertTrue(error is IPCPrivacyPolicyUnknownRefusal, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains(PrivacyPolicyStatus.repairTitle))
            XCTAssertTrue(error.localizedDescription.contains("настройки не изменены"))
        }
    }

    func test_otherBackendError_keepsItsMessage() {
        let other = #"{"id":"r","ok":false,"error":{"code":"invalid_request","message":"нет файла"}}"#
        XCTAssertThrowsError(try parse(other)) { error in
            guard let ipc = error as? IPCError, case .backendError(let message) = ipc else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(message, "нет файла")
        }
    }

    func test_unreadableOrForeignReply_isNotARefusal() {
        let replies: [(String, String?)] = [
            (#"{"id":"r","ok":0,"error":{"code":"privacy_policy_unknown"}}"#, nil),
            (#"{"id":"r","ok":false,"error":{"code":"privacy_policy_unknown""#, nil),
            (refusal, "другой-запрос"),
        ]
        for (reply, expectedID) in replies {
            XCTAssertThrowsError(try parse(reply, expectedID: expectedID)) { error in
                guard let ipc = error as? IPCError, case .invalidResponse = ipc else {
                    return XCTFail("\(error)")
                }
            }
        }
    }
}
