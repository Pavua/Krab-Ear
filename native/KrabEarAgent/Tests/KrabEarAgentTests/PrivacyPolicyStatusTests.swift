/*
 PrivacyPolicyStatusTests — баннер ремонта privacy UNKNOWN: разбор get_settings и тексты итога.
 Чистые функции, без панели, IPC и VoiceOver.
*/

import XCTest
@testable import KrabEarAgent

final class PrivacyPolicyStatusTests: XCTestCase {
    func test_parse_unknownRepairable_knownAndOldBackend() {
        let unknown = PrivacyPolicyStatus(settings: [
            "privacy_policy_state": "unknown",
            "privacy_policy_reason": "unknown_missing_settings",
            "privacy_policy_repairable": true,
        ])
        XCTAssertEqual(unknown?.isUnknown, true)
        XCTAssertEqual(unknown?.repairable, true)
        XCTAssertEqual(unknown?.reason, "unknown_missing_settings")

        let notRepairable = PrivacyPolicyStatus(settings: [
            "privacy_policy_state": "unknown", "privacy_policy_repairable": "yes",
        ])
        XCTAssertEqual(notRepairable?.repairable, false, "только JSON true разрешает кнопку")

        let known = PrivacyPolicyStatus(settings: [
            "privacy_policy_state": "known", "privacy_policy_repairable": true,
        ])
        XCTAssertEqual(known?.isUnknown, false)
        XCTAssertEqual(known?.repairable, false)

        XCTAssertNil(PrivacyPolicyStatus(settings: ["privacy_mode_enabled": true]),
                     "старый backend без поля — баннера нет")
    }

    func test_outcomeText_followsReplyWithoutFalseSuccess() {
        XCTAssertEqual(PrivacyPolicyStatus.outcomeText(["ok": true, "source": "defaults", "completion_audit": true]),
                       "Состояние приватности восстановлено: приватность включена.")
        // Итоговая запись аудита не подтверждена (или поле отсутствует) — не обычный успех.
        for result: [String: Any] in [["ok": true, "completion_audit": false], ["ok": true]] {
            XCTAssertEqual(PrivacyPolicyStatus.outcomeText(result),
                           "Состояние приватности восстановлено: приватность включена. "
                           + "Журнал аудита не подтвердил запись о завершении.")
        }
        XCTAssertEqual(PrivacyPolicyStatus.outcomeText(["ok": true, "already_known": true]),
                       "Состояние приватности уже подтверждено.")
        for reason in ["encryption_unavailable", "audit_unconfirmed", "not_repairable", "encryption_state_unknown",
                       "backups_unreadable", PrivacyPolicyStatus.backendErrorReason] {
            XCTAssertTrue(PrivacyPolicyStatus.outcomeText(["ok": false, "reason": reason]).hasPrefix("Не")
                          || PrivacyPolicyStatus.outcomeText(["ok": false, "reason": reason]).hasPrefix("Восстановление недоступно"),
                          reason)
        }
        // Ответ не получен: запись могла пройти — не «не удалось», а «исход неизвестен».
        let unknown = PrivacyPolicyStatus.outcomeText(["ok": false, "reason": PrivacyPolicyStatus.outcomeUnknownReason])
        XCTAssertTrue(unknown.hasPrefix("Исход восстановления неизвестен"), unknown)
        XCTAssertFalse(unknown.hasPrefix("Не удалось"))
        XCTAssertEqual(PrivacyPolicyStatus.outcomeText(nil), "Не удалось восстановить: ответ backend непонятен.")
        XCTAssertEqual(PrivacyPolicyStatus.outcomeText(["ok": "true"]), "Не удалось восстановить: ответ backend непонятен.")
        // Числовые псевдобулевы значения — не JSON bool: ни успех, ни «уже подтверждено».
        XCTAssertEqual(PrivacyPolicyStatus.outcomeText(["ok": 1]), "Не удалось восстановить: ответ backend непонятен.")
        XCTAssertNotEqual(PrivacyPolicyStatus.outcomeText(["ok": true, "already_known": 1, "completion_audit": true]),
                          "Состояние приватности уже подтверждено.")
        XCTAssertTrue(PrivacyPolicyStatus.outcomeText(["ok": false, "reason": "backups_unreadable"])
            .contains("резервные копии настроек не читаются"))
    }
}
