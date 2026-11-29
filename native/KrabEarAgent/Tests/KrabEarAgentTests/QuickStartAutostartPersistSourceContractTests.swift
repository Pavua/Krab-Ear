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
        XCTAssertFalse(outcome.settled)
    }

    func test_enableFailed_noPlist_persistsOffAndReports() {
        let outcome = run(requested: true, applied: false, actual: false)
        XCTAssertEqual(outcome.persisted, [false], "настройка не должна обещать автозапуск, которого нет")
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertEqual(outcome.failures.first?.requested, true)
        XCTAssertEqual(outcome.failures.first?.nowEnabled, false)
        XCTAssertFalse(outcome.settled, "чекбокс не должен показывать ON при провале включения")
    }

    func test_enableFailed_oldPlistAlive_persistsFact() {
        let outcome = run(requested: true, applied: false, actual: true)
        XCTAssertEqual(outcome.persisted, [true], "прежний рабочий plist — настройка следует факту")
        XCTAssertEqual(outcome.failures.first?.nowEnabled, true)
        XCTAssertTrue(outcome.settled)
    }

    func test_disableFailed_plistStillThere_persistsOn() {
        let outcome = run(requested: false, applied: false, actual: true)
        XCTAssertEqual(outcome.persisted, [true])
        XCTAssertEqual(outcome.failures.first?.requested, false)
        XCTAssertTrue(outcome.settled)
    }

    func test_requestIsForwardedToManagerExactlyOnce() {
        let spy = QuickStartAutostartSpy(result: true, actual: true)
        _ = PermissionWizard.applyAutostartChoice(
            requested: true, launchAgentManager: spy, persist: { _ in }, onFailed: { _, _ in })
        XCTAssertEqual(spy.received, [true])
    }

    // MARK: - Проводка: QuickStart -> колбэк -> persistSettingsPayload("auto_start_enabled")

    private func mainSource() -> String {
        (try? String(contentsOfFile: #filePath.replacingOccurrences(
            of: "Tests/KrabEarAgentTests/QuickStartAutostartPersistSourceContractTests.swift",
            with: "Sources/KrabEarAgent/main.swift"), encoding: .utf8)) ?? ""
    }

    func test_openQuickStart_persistsSettledFlagThroughSettingsPayload() throws {
        let source = mainSource()
        XCTAssertFalse(source.isEmpty)
        let start = try XCTUnwrap(source.range(of: "func openQuickStart()"))
        let body = String(source[start.upperBound...].prefix(1800))
        let cb = try XCTUnwrap(body.range(of: "onAutostartSettled:"), "колбэк не передан в QuickStartWindowController")
        let tail = String(body[cb.upperBound...].prefix(260))
        XCTAssertTrue(tail.contains("persistSettledAutostart(settled)"),
                      "колбэк обязан писать итоговое значение через persistSettledAutostart")
    }

    func test_onFinish_routesChoiceThroughSettledPersist() throws {
        let source = mainSource()
        let start = try XCTUnwrap(source.range(of: "@objc private func onFinish()"))
        let body = String(source[start.upperBound...].prefix(900))
        XCTAssertTrue(body.contains("PermissionWizard.applyAutostartChoice("))
        XCTAssertTrue(body.contains("persist: onAutostartSettled"),
                      "persist не должен быть пустышкой — иначе баг «флаг не сохранён» вернётся")
        XCTAssertTrue(body.contains("autostartCheckbox.state = settled ? .on : .off"),
                      "чекбокс показывает итог, а не намерение")
    }

    func test_quickStartInit_hasNoDefaultForSettledCallback() throws {
        let source = mainSource()
        let line = try XCTUnwrap(source.components(separatedBy: "\n")
            .first { $0.contains("onAutostartSettled: @escaping (Bool) -> Void") && $0.contains("init") == false })
        XCTAssertFalse(line.contains("= {"), "значение по умолчанию маскирует забытую проводку")
    }

    /// Двойная переустановка launchd: запись флага без локального присваивания даёт
    /// previous != current в refreshSettings → applyAutostartChange → второй bootout+bootstrap.
    func test_persistSettledAutostart_assignsLocalFlagBeforeWrite() throws {
        let source = (try? String(contentsOfFile: #filePath.replacingOccurrences(
            of: "Tests/KrabEarAgentTests/QuickStartAutostartPersistSourceContractTests.swift",
            with: "Sources/KrabEarAgent/main+StatusMenu.swift"), encoding: .utf8)) ?? ""
        let start = try XCTUnwrap(source.range(of: "func persistSettledAutostart(_ settled: Bool)"))
        let body = String(source[start.upperBound...].prefix(260))
        let assign = try XCTUnwrap(body.range(of: "settings.autoStartEnabled = settled"),
                                   "без локального присваивания launchd переустановится второй раз")
        let write = try XCTUnwrap(body.range(of: "persistSettingsPayload([\"auto_start_enabled\": settled])"))
        XCTAssertLessThan(assign.lowerBound, write.lowerBound, "присваивание должно идти ДО записи")
    }
}
