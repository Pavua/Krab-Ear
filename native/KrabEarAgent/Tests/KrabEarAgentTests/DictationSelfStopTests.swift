/*
 DictationSelfStopTests — агент после самоостановки диктовки в backend (05.12.2026).

 Три слоя: чистая политика, настоящий AgentAppDelegate с поддельным IPC
 (без backend, системного звука и уведомлений) и source-проверки проводки.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

private let ownToken = "generation-own"

private func snapshot(
    isRecording: Bool = false,
    owner: String? = nil,
    ownerFieldPresent: Bool = true,
    token: String? = nil,
    revision: Int? = nil,
    verified: Bool = true
) -> RecordingStateSnapshot {
    RecordingStateSnapshot(
        isRecording: isRecording,
        owner: owner,
        ownerFieldPresent: ownerFieldPresent,
        generationToken: token,
        ownerRevision: revision,
        stateVerified: verified
    )
}

private func ownDictation() -> DictationSelfStopLocalState {
    DictationSelfStopLocalState(
        generationToken: ownToken, generationOwner: "dictation", ownerRevision: 1
    )
}

/// Удержанное поколение: так backend отвечает под privacy.
private func heldSnapshot() -> RecordingStateSnapshot {
    snapshot(owner: "dictation", token: ownToken, revision: 1)
}

final class DictationSelfStopPolicyTests: XCTestCase {
    func test_terminal_idle_and_held_generation_are_evidence() {
        XCTAssertEqual(
            DictationSelfStopPolicy.evidence(local: ownDictation(), snapshot: snapshot()),
            .terminalIdle
        )
        XCTAssertEqual(
            DictationSelfStopPolicy.evidence(local: ownDictation(), snapshot: heldSnapshot()),
            .captureEndedHeld
        )
    }

    func test_unverified_recording_and_foreign_snapshots_are_not_evidence() {
        let rejected: [(String, RecordingStateSnapshot)] = [
            ("unverified", snapshot(verified: false)),
            ("old backend", snapshot(ownerFieldPresent: false)),
            ("capturing", snapshot(isRecording: true, owner: "dictation", token: ownToken, revision: 1)),
            ("meeting", snapshot(owner: "meeting", token: ownToken, revision: 2)),
            ("quick capture", snapshot(owner: "quick_capture", token: "other", revision: 2)),
            ("unmanaged", snapshot(isRecording: true)),
            ("token mismatch", snapshot(owner: "dictation", token: "other", revision: 1)),
            ("revision mismatch", snapshot(owner: "dictation", token: ownToken, revision: 3)),
        ]
        for (name, state) in rejected {
            XCTAssertEqual(
                DictationSelfStopPolicy.evidence(local: ownDictation(), snapshot: state),
                .absent, name
            )
        }
    }

    func test_local_state_in_transition_or_not_ours_blocks_everything() {
        let mutations: [(String, (inout DictationSelfStopLocalState) -> Void)] = [
            ("no token", { $0.generationToken = nil }),
            ("empty token", { $0.generationToken = "" }),
            ("no owner", { $0.generationOwner = nil }),
            ("quick capture owner", { $0.generationOwner = "quick_capture" }),
            ("processing", { $0.isProcessing = true }),
            ("start in flight", { $0.startInFlight = true }),
            ("start ambiguous", { $0.startAmbiguous = true }),
            ("stop recovery", { $0.stopRecoveryPending = true }),
            ("quick capture", { $0.quickCaptureActive = true }),
            ("meeting promotion", { $0.meetingPromotionPending = true }),
        ]
        for (name, mutate) in mutations {
            var local = ownDictation()
            mutate(&local)
            XCTAssertFalse(DictationSelfStopPolicy.mayAct(local), name)
            for state in [snapshot(), heldSnapshot()] {
                XCTAssertFalse(
                    DictationSelfStopPolicy.shouldFetchOnPress(
                        local: local, snapshot: state,
                        wasRecordingLocally: true, alreadyDetected: true
                    ), name
                )
            }
        }
    }

    func test_press_does_not_resurrect_abandoned_token_on_plain_idle() {
        XCTAssertFalse(DictationSelfStopPolicy.shouldFetchOnPress(
            local: ownDictation(), snapshot: snapshot(),
            wasRecordingLocally: false, alreadyDetected: false
        ))
        XCTAssertTrue(DictationSelfStopPolicy.shouldFetchOnPress(
            local: ownDictation(), snapshot: snapshot(),
            wasRecordingLocally: true, alreadyDetected: false
        ))
        XCTAssertTrue(DictationSelfStopPolicy.shouldFetchOnPress(
            local: ownDictation(), snapshot: snapshot(),
            wasRecordingLocally: false, alreadyDetected: true
        ))
        XCTAssertTrue(DictationSelfStopPolicy.shouldFetchOnPress(
            local: ownDictation(), snapshot: heldSnapshot(),
            wasRecordingLocally: false, alreadyDetected: false
        ))
    }

    func test_single_sample_is_never_enough_and_gaps_reset_the_count() {
        var debounce = DictationSelfStopDebounce()
        XCTAssertFalse(debounce.observe(.terminalIdle, token: ownToken))
        XCTAssertFalse(debounce.observe(.absent, token: ownToken))
        XCTAssertFalse(debounce.observe(.terminalIdle, token: ownToken))
        XCTAssertFalse(debounce.observe(.terminalIdle, token: "next"))
        debounce.reset()
        XCTAssertFalse(debounce.observe(.captureEndedHeld, token: ownToken))
        XCTAssertTrue(debounce.observe(.terminalIdle, token: ownToken))
    }
}

private final class SelfStopBackendFake: IPCSocketProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var state: [String: Any]
    private var stopResult: [String: Any]
    private var recorded: [(method: String, params: [String: Any])] = []

    init(state: [String: Any], stopResult: [String: Any] = ["status": "empty_audio"]) {
        self.state = state
        self.stopResult = stopResult
    }

    var methods: [String] { lock.withLock { recorded.map { $0.method } } }

    func params(of method: String) -> [String: Any]? {
        lock.withLock { recorded.first { $0.method == method }?.params }
    }

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let request = (try JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
        let method = request["method"] as? String ?? ""
        let result: [String: Any] = lock.withLock {
            recorded.append((method: method, params: request["params"] as? [String: Any] ?? [:]))
            return method == "stop_recording" ? stopResult : state
        }
        return try JSONSerialization.data(withJSONObject: [
            "id": request["id"] as? String ?? "",
            "ok": true,
            "result": result,
        ] as [String: Any])
    }
}

private final class SelfStopNotificationSpy: NotificationProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var text: String { lock.withLock { recorded.joined(separator: "\n") } }
    func run(executableURL: URL, arguments: [String]) throws {
        lock.withLock { recorded.append(arguments.joined(separator: "\n")) }
    }
}

private func terminalIdleState() -> [String: Any] {
    ["is_recording": false, "owner": NSNull(), "generation_token": NSNull()]
}

private func heldState() -> [String: Any] {
    ["is_recording": false, "owner": "dictation", "generation_token": ownToken, "owner_revision": 1]
}

private func capturingState() -> [String: Any] {
    ["is_recording": true, "owner": "dictation", "generation_token": ownToken, "owner_revision": 1]
}

@MainActor
private struct SelfStopFixture {
    let delegate: AgentAppDelegate
    let backend: SelfStopBackendFake
    let notifications: SelfStopNotificationSpy
    let ducking: SystemAudioDuckingService
    let lease: AudioDuckingLease
    let suiteName: String

    static func make(backend: SelfStopBackendFake) async -> SelfStopFixture {
        _ = NSApplication.shared
        let suiteName = "krabear.self-stop.\(UUID().uuidString)"
        let notifications = SelfStopNotificationSpy()
        let ducking = SystemAudioDuckingService(runner: ControlledDuckingRunner())
        let lease = AudioDuckingLease()
        _ = await ducking.prepare(lease: lease, enabled: true, duckPercent: 100)
        let delegate = AgentAppDelegate(
            options: LaunchOptions(arguments: [CommandLine.arguments[0]]),
            userDefaults: UserDefaults(suiteName: suiteName)!,
            audioDuckingService: ducking,
            notificationService: NotificationService(processRunner: notifications),
            pasteStatusUpdater: { _, _ in },
            playPasteCompletionSound: {}
        )
        delegate.ipcClient = IPCClient(socketProvider: backend)
        delegate.settings.autoPaste = false
        delegate.settings.clipboardMode = "never_copy"
        delegate.dictationDuckingLease = lease
        delegate.activeGenerationToken = ownToken
        delegate.activeGenerationOwner = "dictation"
        delegate.activeGenerationOwnerRevision = 1
        delegate.isRecording = true
        return SelfStopFixture(
            delegate: delegate, backend: backend, notifications: notifications,
            ducking: ducking, lease: lease, suiteName: suiteName
        )
    }

    func close() {
        delegate.stopDictationSelfStopWatch()
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    func assertCleanedUp(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(delegate.activeGenerationToken, file: file, line: line)
        XCTAssertNil(delegate.activeGenerationOwner, file: file, line: line)
        XCTAssertNil(delegate.dictationDuckingLease, file: file, line: line)
        XCTAssertFalse(delegate.isRecording, file: file, line: line)
        XCTAssertFalse(delegate.isProcessing, file: file, line: line)
        XCTAssertFalse(delegate.recordingStopRecoveryPending, file: file, line: line)
    }

    func waitForDetection() async {
        let end = ContinuousClock.now + .seconds(3)
        while delegate.dictationSelfStopWatch.selfStoppedToken == nil && ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForSamples(_ count: Int) async {
        let end = ContinuousClock.now + .seconds(3)
        while backend.methods.count < count && ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

final class DictationSelfStopDelegateTests: XCTestCase {
    @MainActor
    func test_press_after_self_stop_sends_stop_with_token_and_takes_text() async {
        let backend = SelfStopBackendFake(
            state: terminalIdleState(),
            stopResult: ["status": "ok", "text": "самоостановка", "history_id": "fixture"]
        )
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        XCTAssertEqual(backend.methods.filter { $0 == "stop_recording" }.count, 1)
        XCTAssertFalse(backend.methods.contains("start_recording"))
        XCTAssertEqual(backend.params(of: "stop_recording")?["generation_token"] as? String, ownToken)
        XCTAssertEqual(backend.params(of: "stop_recording")?["expected_owner_revision"] as? Int, 1)
        XCTAssertEqual(f.delegate.lastResult?.finalText, "самоостановка")
        f.assertCleanedUp()
    }

    @MainActor
    func test_replies_without_result_still_say_recording_had_stopped() async {
        for status in ["empty_audio", "already_stopped", "unknown_generation"] {
            let backend = SelfStopBackendFake(
                state: terminalIdleState(), stopResult: ["status": status]
            )
            let f = await SelfStopFixture.make(backend: backend); defer { f.close() }

            await f.delegate.performRecordToggle(wasRecordingLocally: true)

            XCTAssertTrue(f.notifications.text.contains("остановилась сама")
                || f.notifications.text.contains("больше недоступен"), status)
            XCTAssertFalse(backend.methods.contains("start_recording"), status)
            XCTAssertNil(f.delegate.dictationDuckingLease, status)
            XCTAssertFalse(f.delegate.isRecording, status)
            XCTAssertFalse(f.delegate.recordingStopRecoveryPending, status)
        }
    }

    @MainActor
    func test_held_generation_under_privacy_is_stopped_even_after_local_flag_dropped() async {
        let backend = SelfStopBackendFake(state: heldState())
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }
        f.delegate.isRecording = false

        await f.delegate.performRecordToggle(wasRecordingLocally: false)

        XCTAssertEqual(backend.methods.filter { $0 == "stop_recording" }.count, 1)
        XCTAssertFalse(backend.methods.contains("start_recording"))
        f.assertCleanedUp()
        let restore = await restoreDucking(f.ducking, lease: f.lease)
        XCTAssertEqual(restore, .absentOrStale, "Звук обязан быть уже возвращён")
    }

    @MainActor
    func test_watcher_releases_ui_without_stop_or_paste_and_keeps_token() async {
        let backend = SelfStopBackendFake(state: terminalIdleState())
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }
        f.delegate.settings.realtimePreviewEnabled = false
        f.delegate.dictationSelfStopWatch.sampleInterval = .milliseconds(5)

        f.delegate.startDictationSelfStopWatch()
        await f.waitForDetection()

        XCTAssertEqual(f.delegate.dictationSelfStopWatch.selfStoppedToken, ownToken)
        XCTAssertGreaterThanOrEqual(backend.methods.count, DictationSelfStopDebounce.requiredSamples)
        XCTAssertTrue(backend.methods.allSatisfy { $0 == "get_recording_state" })
        XCTAssertEqual(f.delegate.activeGenerationToken, ownToken)
        XCTAssertNil(f.delegate.dictationDuckingLease)
        XCTAssertFalse(f.delegate.isRecording)
        XCTAssertFalse(f.delegate.recordingStopRecoveryPending)
        XCTAssertFalse(f.delegate.dictationStopAutoRetryArmed)
        XCTAssertNil(f.delegate.lastResult)
        XCTAssertTrue(f.notifications.text.contains(DictationSelfStopNotice.detected))

        // Авто-дострел не вправе забрать и вставить результат без нажатия.
        await f.delegate.attemptPendingDictationStopRecovery()
        XCTAssertFalse(backend.methods.contains("stop_recording"))

        await f.delegate.performRecordToggle(wasRecordingLocally: false)
        XCTAssertEqual(backend.params(of: "stop_recording")?["generation_token"] as? String, ownToken)
        f.assertCleanedUp()
    }

    @MainActor
    func test_watcher_keeps_held_generation_locally_busy() async {
        let backend = SelfStopBackendFake(state: heldState())
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }
        f.delegate.dictationSelfStopWatch.sampleInterval = .milliseconds(5)

        f.delegate.startDictationSelfStopWatch()
        await f.waitForDetection()

        XCTAssertEqual(f.delegate.dictationSelfStopWatch.selfStoppedToken, ownToken)
        XCTAssertTrue(f.delegate.isRecording)
        XCTAssertNil(f.delegate.dictationDuckingLease)
        XCTAssertFalse(backend.methods.contains("stop_recording"))
    }

    @MainActor
    func test_watcher_ignores_live_capture_and_exits_on_new_generation() async {
        let backend = SelfStopBackendFake(state: capturingState())
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }
        f.delegate.dictationSelfStopWatch.sampleInterval = .milliseconds(5)

        f.delegate.startDictationSelfStopWatch()
        await f.waitForSamples(4)

        XCTAssertNil(f.delegate.dictationSelfStopWatch.selfStoppedToken)
        XCTAssertEqual(f.delegate.dictationDuckingLease, f.lease)
        XCTAssertTrue(f.delegate.isRecording)

        f.delegate.activeGenerationToken = "generation-next"
        try? await Task.sleep(for: .milliseconds(100))
        let settled = backend.methods.count
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.methods.count, settled)
    }
}

final class DictationSelfStopWiringTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    func test_watch_starts_after_both_start_paths_and_stops_with_stop() throws {
        let hotkey = try source("main+HotkeyRecording.swift")
        XCTAssertEqual(
            hotkey.components(separatedBy: "startDictationSelfStopWatch()").count - 1, 2
        )
        let stop = try XCTUnwrap(hotkey.range(of: "func stopRecording("))
        let execute = try XCTUnwrap(hotkey.range(
            of: "RecordingStopCoordinator.execute",
            range: stop.upperBound..<hotkey.endIndex
        ))
        XCTAssertTrue(hotkey[stop.upperBound..<execute.lowerBound]
            .contains("stopDictationSelfStopWatch()"))
    }

    func test_press_fetch_is_behind_owner_gate() throws {
        let hotkey = try source("main+HotkeyRecording.swift")
        let gate = try XCTUnwrap(hotkey.range(
            of: "HotkeyRecordingOwnershipPolicy.isForeignRecording("
        ))
        let fetch = try XCTUnwrap(hotkey.range(of: "await fetchSelfStoppedDictation()"))
        XCTAssertLessThan(gate.lowerBound, fetch.lowerBound)
    }

    func test_watcher_never_stops_pastes_or_blocks_main() throws {
        let watch = try source("DictationSelfStopWatch.swift")
        for forbidden in [
            "stopRecording(", "attemptPendingDictationStopRecovery", "handleTranscriptionResult",
            "recordingStopRecoveryPending = true", "dictationStopAutoRetryArmed",
            "callWithRecovery", "callAsyncWithRecovery", "client.call(",
        ] {
            XCTAssertFalse(watch.contains(forbidden), forbidden)
        }
        XCTAssertTrue(watch.contains("client.callAsync("))
    }
}
