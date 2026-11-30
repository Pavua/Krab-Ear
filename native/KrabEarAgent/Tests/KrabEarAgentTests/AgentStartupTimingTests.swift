import XCTest
@testable import KrabEarAgent

private final class StartupLogFixture: AgentLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
    func info(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        storage.append(message)
    }
    func warn(_ message: String) {}
    func error(_ message: String) {}
}

@MainActor
final class AgentStartupTimingTests: XCTestCase {
    func test_monotonicFormatOneShotAndUnconfirmedOutcome() {
        let origin = ContinuousClock.now
        var instant = origin
        let log = StartupLogFixture()
        let timing = AgentStartupTiming(now: { instant }, logger: log, runID: "fixture")
        timing.record(.processStart)
        instant = origin.advanced(by: .milliseconds(12))
        timing.record(.settingsLoaded, ready: false)
        timing.record(.settingsLoaded)
        XCTAssertEqual(log.lines, [
            "agent_startup_v1 run=fixture phase=process_start elapsed_ns=0 outcome=ready",
            "agent_startup_v1 run=fixture phase=settings_loaded elapsed_ns=12000000 outcome=unconfirmed",
        ])
    }
}
