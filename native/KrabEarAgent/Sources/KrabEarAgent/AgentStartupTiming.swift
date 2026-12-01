import Foundation

/// Пять одноразовых отметок на main; длительности не зависят от календарных часов.
/// process_start — вход в Swift main (без dyld), panel_ready — построение без показа окна.
@MainActor
final class AgentStartupTiming {
    enum Phase: String, CaseIterable {
        case processStart = "process_start"
        case settingsLoaded = "settings_loaded"
        case hotkeyReady = "hotkey_ready"
        case panelReady = "panel_ready"
        case backendConnected = "backend_connected"
    }

    // Часы захватываем до создания файлового логгера.
    static let shared = AgentStartupTiming(startedAt: ContinuousClock.now)
    private let startedAt: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private let logger: any AgentLogging
    private let runID: String
    private var recorded: Set<Phase> = []

    init(
        startedAt: ContinuousClock.Instant? = nil,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        logger: any AgentLogging = AgentLogger.shared,
        runID: String = UUID().uuidString
    ) {
        self.startedAt = startedAt ?? now()
        self.now = now
        self.logger = logger
        self.runID = runID
    }

    func record(_ phase: Phase, ready: Bool = true) {
        guard recorded.insert(phase).inserted else { return }
        let elapsed = startedAt.duration(to: now()).components
        let nanoseconds = phase == .processStart ? 0
            : elapsed.seconds * 1_000_000_000 + elapsed.attoseconds / 1_000_000_000
        let outcome = ready ? "ready" : "unconfirmed"
        logger.info("agent_startup_v1 run=\(runID) phase=\(phase.rawValue) elapsed_ns=\(nanoseconds) outcome=\(outcome)")
    }
}
