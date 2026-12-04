/*
 RecommendedSetupUndoPreflightTests — «Отменить последнее» при неизвестной приватности.

 Отмена восстанавливает настройки из копии, а backend такое при неизвестной
 политике отклоняет. Агент спрашивает политику до мутации: называет причину и не
 оставляет отметку неподтверждённой записи privacy. Тесты чистые: без окна,
 сети и backend.
*/

import XCTest
@testable import KrabEarAgent

final class RecommendedSetupUndoPreflightTests: XCTestCase {

    func test_unknownPolicy_refusesWithTheRepairReason() {
        let refusal = RecommendedSetupUndoPreflight.refusal(settings: ["privacy_policy_state": "unknown"])
        XCTAssertEqual(refusal, IPCPrivacyPolicyUnknownRefusal().errorDescription)
        XCTAssertTrue(refusal?.contains(PrivacyPolicyStatus.repairTitle) == true)
    }

    func test_knownPolicy_oldBackendOrFailedRead_keepPreviousBehaviour() {
        XCTAssertNil(RecommendedSetupUndoPreflight.refusal(settings: ["privacy_policy_state": "known"]))
        XCTAssertNil(RecommendedSetupUndoPreflight.refusal(settings: [:]))
        XCTAssertNil(RecommendedSetupUndoPreflight.refusal(settings: nil))
    }

    /// Проводка: политика читается и отказ проверяется раньше самой мутации.
    func test_undoHandler_asksPolicyBeforeRestoring() throws {
        let source = try String(contentsOf: Self.sourceURL, encoding: .utf8)
        guard let handler = source.range(of: "func onUndoLastRecommendedSetup")?.upperBound else {
            XCTFail("обработчик отмены не найден")
            return
        }
        let body = source[handler...]
        guard let preflight = body.range(of: "RecommendedSetupUndoPreflight.refusal")?.lowerBound,
              let mutation = body.range(of: "performSettingsMutation(\"restore_settings_backup\"")?.lowerBound
        else {
            XCTFail("в обработчике нет preflight или мутации")
            return
        }
        XCTAssertTrue(preflight < mutation, "политика должна читаться до восстановления")
    }

    private static var sourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // KrabEarAgentTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // KrabEarAgent (package root)
            .appendingPathComponent("Sources/KrabEarAgent/HistoryPanelController+RecommendedSetup.swift")
    }
}
