/*
 Автозапуск в онбординге сообщает итог только по подтверждённому результату и фактическому
 состоянию. Без окон и launchctl: spy AutostartManaging, временный каталог, runner-заглушка.
 Имя класса содержит SourceContract — PR-CI гоняет такие классы.
*/

import XCTest
@testable import KrabEarAgent

private final class FailingAutostartSpy: AutostartManaging {
    var result: Bool
    var actual: Bool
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

/// processRunner @Sendable: счётчик вызовов bootstrap с блокировкой.
private final class BootstrapCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@MainActor
final class PermissionWizardAutostartSourceContractTests: XCTestCase {

    private func complete(autostart: Bool, applied: Bool, actual: Bool) -> AgentSettings {
        PermissionWizard().applyCompletionState(
            to: AgentSettings.default,
            autostart: autostart,
            persistSettings: { _ in },
            launchAgentManager: FailingAutostartSpy(result: applied, actual: actual)
        )
    }

    func test_enableFailed_noPlist_settingsOff() {
        XCTAssertFalse(complete(autostart: true, applied: false, actual: false).autoStartEnabled)
    }

    func test_enableFailed_oldPlistAlive_settingsFollowFact() {
        // Повторный онбординг: новый plist не записан, старый рабочий остался — настройка = факт (ON).
        XCTAssertTrue(complete(autostart: true, applied: false, actual: true).autoStartEnabled)
    }

    func test_disableFailed_plistStillThere_settingsOn() {
        XCTAssertTrue(complete(autostart: false, applied: false, actual: true).autoStartEnabled)
    }

    func test_confirmed_settingsFollowRequest() {
        XCTAssertTrue(complete(autostart: true, applied: true, actual: true).autoStartEnabled)
        XCTAssertFalse(complete(autostart: false, applied: true, actual: false).autoStartEnabled)
    }

    func test_onboardingCompletesEvenWhenAutostartFails() {
        XCTAssertTrue(complete(autostart: true, applied: false, actual: false).onboardingCompleted)
    }

    func test_failureText_describesFactNotIntent() {
        let on = PermissionWizard.autostartFailureText(requested: true, nowEnabled: false)
        XCTAssertTrue(on.body.contains("Автозапуск выключен;"))
        let old = PermissionWizard.autostartFailureText(requested: true, nowEnabled: true)
        XCTAssertTrue(old.body.contains("прежний автозапуск остаётся включённым"))
        let off = PermissionWizard.autostartFailureText(requested: false, nowEnabled: true)
        XCTAssertTrue(off.body.contains("остаётся включённым"))
    }

    // MARK: - Реальный LaunchAgentManager в temp-каталоге, launchctl подменён

    private struct Fixture {
        let manager: LaunchAgentManager
        let directory: URL
    }

    /// bootstrap и bootout отвечают разными кодами (различаем по первому аргументу).
    private func makeFixture(bootstrap: Int32, bootout: Int32) -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KrabEarAutostartContract-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let project = root.appendingPathComponent("project", isDirectory: true)
        let directory = root.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: project.appendingPathComponent("Krab Ear.app", isDirectory: true),
            withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let manager = LaunchAgentManager(
            projectRoot: project.path,
            launchAgentsDirectory: directory,
            processRunner: { _, arguments in arguments.first == "bootstrap" ? bootstrap : bootout })
        return Fixture(manager: manager, directory: directory)
    }

    func test_install_bootstrapFails_returnsFalseAndLeavesNoPlist() {
        let fixture = makeFixture(bootstrap: 5, bootout: 0)
        XCTAssertFalse(fixture.manager.install())
        XCTAssertFalse(fixture.manager.isAutostartEnabled(),
                       "plist после провала bootstrap загрузился бы при входе и чекбокс показал бы ON")
    }

    func test_install_succeeds_whenLaunchctlSucceeds() {
        let fixture = makeFixture(bootstrap: 0, bootout: 0)
        XCTAssertTrue(fixture.manager.install())
        XCTAssertTrue(fixture.manager.isAutostartEnabled())
    }

    func test_uninstall_succeedsEvenIfBootoutReportsNotLoaded() {
        let fixture = makeFixture(bootstrap: 0, bootout: 3)
        XCTAssertTrue(fixture.manager.install())
        XCTAssertTrue(fixture.manager.isAutostartEnabled())
        XCTAssertTrue(fixture.manager.uninstall(),
                      "plist удалён — цель достигнута, ненулевой bootout для незагруженного агента допустим")
        XCTAssertFalse(fixture.manager.isAutostartEnabled())
    }

    func test_uninstall_alsoRemovesLegacyPlist() throws {
        let fixture = makeFixture(bootstrap: 0, bootout: 0)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let legacy = fixture.directory.appendingPathComponent("com.krabear.agent.plist")
        try Data("legacy".utf8).write(to: legacy)
        XCTAssertTrue(fixture.manager.uninstall())
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path),
                       "старый автозапуск не должен переживать «выключено»")
    }

    // MARK: - Повторная установка: прежний рабочий plist переживает провал замены

    func test_reinstallFails_restoresPreviousPlistAndRetriesBootstrap() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KrabEarAutostartRestore-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let project = root.appendingPathComponent("project", isDirectory: true)
        let directory = root.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("Krab Ear.app", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bootstraps = BootstrapCounter()
        let manager = LaunchAgentManager(
            projectRoot: project.path,
            launchAgentsDirectory: directory,
            processRunner: { _, arguments in
                guard arguments.first == "bootstrap" else { return 0 }
                bootstraps.increment()
                return 5
            })
        let old = Data("OLD-WORKING-PLIST".utf8)
        let legacy = directory.appendingPathComponent("com.krabear.agent.plist")
        try old.write(to: URL(fileURLWithPath: manager.plistPathForTest))
        try Data("legacy".utf8).write(to: legacy)

        XCTAssertFalse(manager.install())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: manager.plistPathForTest)), old,
                       "провал замены не должен уничтожать прежний рабочий автозапуск")
        XCTAssertTrue(manager.isAutostartEnabled())
        XCTAssertEqual(bootstraps.value, 2, "новая попытка + повторная загрузка прежнего plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path),
                      "legacy убирается только после подтверждённого bootstrap")
    }

    func test_install_success_removesLegacyPlist() throws {
        let fixture = makeFixture(bootstrap: 0, bootout: 0)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let legacy = fixture.directory.appendingPathComponent("com.krabear.agent.plist")
        try Data("legacy".utf8).write(to: legacy)
        XCTAssertTrue(fixture.manager.install())
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }
}
