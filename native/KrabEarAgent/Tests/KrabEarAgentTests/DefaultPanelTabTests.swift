import XCTest
@testable import KrabEarAgent

/// Q1 редизайна 2026-11: при первом запуске панель открывается на «Диктовке».
/// Умолчание агента обязано совпадать с бэкендом (core/config.py), а уже
/// сохранённая пользователем вкладка не перетирается.
final class DefaultPanelTabTests: XCTestCase {

    func test_agentSettingsDefault_isDictation() {
        XCTAssertEqual(AgentSettings.default.uiLastTab, "dictation")
    }

    func test_payloadWithoutKey_fallsBackToDictation() {
        XCTAssertEqual(AgentSettings(from: [:]).uiLastTab, "dictation")
    }

    func test_savedHistory_isKept() {
        XCTAssertEqual(AgentSettings(from: ["ui_last_tab": "history"]).uiLastTab, "history")
        XCTAssertEqual(HistoryPanelController.PanelTab.from(settingsValue: "history"), .history)
    }

    func test_unknownOrEmptyValue_opensDictation() {
        XCTAssertEqual(HistoryPanelController.PanelTab.from(settingsValue: ""), .dictation)
        XCTAssertEqual(HistoryPanelController.PanelTab.from(settingsValue: "settingz"), .dictation)
    }

    func test_everyPanelTab_roundTripsThroughSettingsValue() {
        let all: [HistoryPanelController.PanelTab] = [
            .dictation, .liveTranslation, .history, .conversation, .callAutomation, .diagnostics, .archive,
            .settings,
        ]
        for tab in all {
            XCTAssertEqual(HistoryPanelController.PanelTab.from(settingsValue: tab.rawValue), tab)
        }
    }
}
