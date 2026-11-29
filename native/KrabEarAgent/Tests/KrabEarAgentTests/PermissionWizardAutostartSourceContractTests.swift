/*
 Автозапуск в онбординге сообщает итог только по подтверждённому результату.
 Без окон и launchctl: spy AutostartManaging, временный каталог и runner-заглушка.
 Имя класса содержит SourceContract — PR-CI гоняет такие классы.
*/

import XCTest
@testable import KrabEarAgent

private final class FailingAutostartSpy: AutostartManaging {
    var result: Bool
    private(set) var received: [Bool] = []
    init(result: Bool) { self.result = result }

    func setAutostart(enabled: Bool) -> Bool {
        received.append(enabled)
        return result
    }
}

@MainActor
final class PermissionWizardAutostartSourceContractTests: XCTestCase {

    private func complete(autostart: Bool, spyResult: Bool, was: Bool = false) -> AgentSettings {
        var settings = AgentSettings.default
        settings.autoStartEnabled = was
        return PermissionWizard().applyCompletionState(
            to: settings,
            autostart: autostart,
            persistSettings: { _ in },
            launchAgentManager: FailingAutostartSpy(result: spyResult)
        )
    }

    func test_enableFailed_settingsStayOff() {
        XCTAssertFalse(complete(autostart: true, spyResult: false).autoStartEnabled)
    }

    func test_disableFailed_settingsStayOn() {
        XCTAssertTrue(complete(autostart: false, spyResult: false, was: true).autoStartEnabled)
    }

    func test_enableConfirmed_settingsOn_disableConfirmed_off() {
        XCTAssertTrue(complete(autostart: true, spyResult: true).autoStartEnabled)
        XCTAssertFalse(complete(autostart: false, spyResult: true, was: true).autoStartEnabled)
    }

    func test_onboardingCompletesEvenWhenAutostartFails() {
        XCTAssertTrue(complete(autostart: true, spyResult: false).onboardingCompleted)
    }

    // MARK: - Реальный LaunchAgentManager в temp-каталоге, launchctl подменён

    private func makeManager(exitCode: Int32) -> LaunchAgentManager {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KrabEarAutostartContract-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let project = root.appendingPathComponent("project", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: project.appendingPathComponent("Krab Ear.app", isDirectory: true),
            withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return LaunchAgentManager(
            projectRoot: project.path,
            launchAgentsDirectory: root.appendingPathComponent("Library/LaunchAgents", isDirectory: true),
            processRunner: { _, _ in exitCode })
    }

    func test_install_returnsFalse_whenLaunchctlBootstrapFails() {
        XCTAssertFalse(makeManager(exitCode: 5).install())
    }

    func test_install_returnsTrue_whenLaunchctlSucceeds() {
        XCTAssertTrue(makeManager(exitCode: 0).install())
    }

    func test_uninstall_succeedsEvenIfBootoutReportsNotLoaded() {
        let manager = makeManager(exitCode: 3)
        manager.install()
        XCTAssertTrue(manager.uninstall(), "plist удалён — цель достигнута, ненулевой bootout для незагруженного агента допустим")
        XCTAssertFalse(manager.isAutostartEnabled())
    }
}
