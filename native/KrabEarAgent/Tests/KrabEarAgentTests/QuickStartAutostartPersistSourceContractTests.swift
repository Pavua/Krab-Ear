/*
 QuickStart («Завершить») включал/выключал launchd-автозапуск, но НЕ сохранял `auto_start_enabled`:
 меню, панель и «Все настройки» продолжали показывать прежнее значение, хотя фактическое состояние
 уже изменилось (и наоборот — при провале launchd). Без окон и launchctl: spy AutostartManaging.
 Имя класса содержит SourceContract — PR-CI гоняет такие классы.
*/

import XCTest
@testable import KrabEarAgent

private final class QuickStartAutostartSpy: AutostartManaging {
    let result: Bool
    let actual: Bool
    private(set) var received: [Bool] = []
    init(result: Bool, actual: Bool) {
        self.result = result
        self.actual = actual
    }

    func setAutostart(enabled: Bool) -> Bool {
        received.append(enabled)
        return result
    }

    func isAutostartEnabled() -> Bool { actual }
}

@MainActor
final class QuickStartAutostartPersistSourceContractTests: XCTestCase {

    private struct Outcome {
        var persisted: [Bool] = []
        var failures: [(requested: Bool, nowEnabled: Bool)] = []
        var settled = false
    }

    private func run(requested: Bool, applied: Bool, actual: Bool) -> Outcome {
        var outcome = Outcome()
        outcome.settled = PermissionWizard.applyAutostartChoice(
            requested: requested,
            launchAgentManager: QuickStartAutostartSpy(result: applied, actual: actual),
            persist: { outcome.persisted.append($0) },
            onFailed: { outcome.failures.append(($0, $1)) })
        return outcome
    }

    func test_enableConfirmed_persistsOn() {
        let outcome = run(requested: true, applied: true, actual: true)
        XCTAssertEqual(outcome.persisted, [true])
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertTrue(outcome.settled)
    }

    func test_disableConfirmed_persistsOff() {
        let outcome = run(requested: false, applied: true, actual: false)
        XCTAssertEqual(outcome.persisted, [false])
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    func test_enableFailed_noPlist_persistsOffAndReports() {
        let outcome = run(requested: true, applied: false, actual: false)
        XCTAssertEqual(outcome.persisted, [false], "настройка не должна обещать автозапуск, которого нет")
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertEqual(outcome.failures.first?.requested, true)
        XCTAssertEqual(outcome.failures.first?.nowEnabled, false)
    }

    func test_enableFailed_oldPlistAlive_persistsFact() {
        let outcome = run(requested: true, applied: false, actual: true)
        XCTAssertEqual(outcome.persisted, [true], "прежний рабочий plist — настройка следует факту")
        XCTAssertEqual(outcome.failures.first?.nowEnabled, true)
    }

    func test_disableFailed_plistStillThere_persistsOn() {
        let outcome = run(requested: false, applied: false, actual: true)
        XCTAssertEqual(outcome.persisted, [true])
        XCTAssertEqual(outcome.failures.first?.requested, false)
    }

    func test_requestIsForwardedToManagerExactlyOnce() {
        let spy = QuickStartAutostartSpy(result: true, actual: true)
        _ = PermissionWizard.applyAutostartChoice(
            requested: true, launchAgentManager: spy, persist: { _ in }, onFailed: { _, _ in })
        XCTAssertEqual(spy.received, [true])
    }
}
