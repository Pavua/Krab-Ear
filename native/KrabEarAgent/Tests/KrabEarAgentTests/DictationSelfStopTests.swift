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

    func test_pending_result_wait_is_bounded_only_after_backend_released_it() {
        let start = SuspendingClock().now
        let window: Duration = .seconds(100)

        var released = DictationSelfStopPendingTracker(evidence: .terminalIdle, now: start)
        XCTAssertEqual(released.observe(
            local: ownDictation(), snapshot: snapshot(),
            now: start.advanced(by: .seconds(99)), holdWindow: window
        ), .keep)
        XCTAssertEqual(released.observe(
            local: ownDictation(), snapshot: nil,
            now: start.advanced(by: .seconds(100)), holdWindow: window
        ), .expired)

        var held = DictationSelfStopPendingTracker(evidence: .captureEndedHeld, now: start)
        XCTAssertEqual(held.observe(
            local: ownDictation(), snapshot: heldSnapshot(),
            now: start.advanced(by: .seconds(10_000)), holdWindow: window
        ), .keep)
        XCTAssertEqual(held.observe(
            local: ownDictation(), snapshot: snapshot(),
            now: start.advanced(by: .seconds(10_001)), holdWindow: window
        ), .keep)
        XCTAssertEqual(held.observe(
            local: ownDictation(), snapshot: snapshot(),
            now: start.advanced(by: .seconds(10_101)), holdWindow: window
        ), .expired)
    }

    func test_pending_result_is_dropped_only_after_two_foreign_samples() {
        let start = SuspendingClock().now
        let meeting = snapshot(isRecording: true, owner: "meeting", token: "other", revision: 2)
        let ownCapture = snapshot(isRecording: true, owner: "dictation", token: ownToken, revision: 1)
        var tracker = DictationSelfStopPendingTracker(evidence: .terminalIdle, now: start)
        func observe(_ state: RecordingStateSnapshot?) -> DictationSelfStopPendingTracker.Verdict {
            tracker.observe(
                local: ownDictation(), snapshot: state, now: start, holdWindow: .seconds(100)
            )
        }
        XCTAssertEqual(observe(meeting), .keep)
        XCTAssertEqual(observe(snapshot(verified: false)), .keep)
        XCTAssertEqual(observe(meeting), .keep)
        XCTAssertEqual(observe(ownCapture), .keep)
        XCTAssertEqual(observe(meeting), .keep)
        XCTAssertEqual(observe(meeting), .superseded)
    }
}

private final class SelfStopBackendFake: IPCSocketProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var state: [String: Any]
    private var stopResults: [[String: Any]]
    private var stopError: String?
    private var stopIsHeld = false
    private var recorded: [(method: String, params: [String: Any])] = []

    init(state: [String: Any], stopResult: [String: Any] = ["status": "empty_audio"]) {
        self.state = state
        self.stopResults = [stopResult]
    }

    var methods: [String] { lock.withLock { recorded.map { $0.method } } }
    var stops: Int { methods.filter { $0 == "stop_recording" }.count }

    func params(of method: String) -> [String: Any]? {
        lock.withLock { recorded.first { $0.method == method }?.params }
    }

    func setState(_ value: [String: Any]) { lock.withLock { state = value } }
    /// Ответы по очереди; последний повторяется.
    func setStopResults(_ values: [[String: Any]]) { lock.withLock { stopResults = values } }
    func setStopError(_ value: String?) { lock.withLock { stopError = value } }
    func holdStop(_ value: Bool) { lock.withLock { stopIsHeld = value } }

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let request = (try JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
        let method = request["method"] as? String ?? ""
        lock.withLock {
            recorded.append((method: method, params: request["params"] as? [String: Any] ?? [:]))
        }
        if method == "stop_recording" {
            while lock.withLock({ stopIsHeld }) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let id = request["id"] as? String ?? ""
        let envelope: [String: Any] = lock.withLock {
            if method == "stop_recording" {
                if let stopError {
                    return ["id": id, "ok": false, "error": ["message": stopError]]
                }
                let result = stopResults.count > 1 ? stopResults.removeFirst() : stopResults[0]
                return ["id": id, "ok": true, "result": result]
            }
            return ["id": id, "ok": true, "result": state]
        }
        return try JSONSerialization.data(withJSONObject: envelope)
    }
}

/// Вставка целиком на подменах: свой pasteboard, события клавиш пишутся в
/// массив, приложения не активируются, системный буфер не трогается.
@MainActor
private final class SelfStopPasteRig {
    let name = "krabear.self-stop.paste.\(UUID().uuidString)"
    let board: NSPasteboard
    let defaults: UserDefaults
    var events: [String] = []
    var activations = 0
    var frontmost: NSRunningApplication? = .current
    /// Что сейчас впереди для активатора; 101 — приложение диктовки.
    var activatorFrontPID: pid_t = 101
    /// Какие приложения вставка выбрала адресатом.
    var activationTargets: [pid_t] = []

    init() {
        board = NSPasteboard(name: .init(name))
        defaults = UserDefaults(suiteName: name)!
        board.clearContents()
        board.setString("original", forType: .string)
    }

    func service() -> PasteService {
        PasteService(
            pasteboard: board, defaults: defaults,
            modifierKeysDown: { false }, accessibilityTrusted: { true },
            keyEventFactory: { _, key, _ in
                PasteKeyEventPair(
                    down: { self.events.append("d\(key)") },
                    up: { self.events.append("u\(key)") }
                )
            },
            inputQueue: InputAutomationQueue(capacity: 8), frontmostPID: { 101 },
            targetIsAlive: { _ in true }, focusRole: { _ in "AXTextArea" },
            focusEditable: { _ in true }, collapseSelection: { _ in },
            runner: ControlledDuckingRunner()
        )
    }

    func close() {
        board.clearContents()
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: name)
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

/// Временный AF_UNIX-сервер для синхронных вызовов обычного preview-fallback:
/// по одному соединению на ответ.
private func servePreviewFallback(socketPath: String, responses: [String]) {
    let serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
    precondition(serverFd >= 0, "socket() failed")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: sunPathSize) { cPtr in
            for i in 0..<sunPathSize { cPtr[i] = 0 }
            let bytes = Array(socketPath.utf8)
            for (i, b) in bytes.enumerated() { cPtr[i] = CChar(bitPattern: b) }
        }
    }
    let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + socketPath.utf8.count + 1)
    let bound: Int32 = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(serverFd, $0, addrLen)
        }
    }
    precondition(bound == 0, "bind() failed")
    precondition(Darwin.listen(serverFd, 4) == 0, "listen() failed")
    DispatchQueue.global(qos: .utility).async {
        defer { close(serverFd) }
        for response in responses {
            let clientFd = Darwin.accept(serverFd, nil, nil)
            guard clientFd >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = Darwin.read(clientFd, &buffer, buffer.count)
            let echoed = IPCFakeServerSupport.echoingRequestID(
                request: Array(buffer.prefix(max(received, 0))), into: response
            )
            let bytes = Array((echoed + "\n").utf8)
            _ = bytes.withUnsafeBytes { Darwin.write(clientFd, $0.baseAddress, $0.count) }
            close(clientFd)
        }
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
    let rig: SelfStopPasteRig

    static func make(backend: SelfStopBackendFake) async -> SelfStopFixture {
        _ = NSApplication.shared
        let rig = SelfStopPasteRig()
        let notifications = SelfStopNotificationSpy()
        let ducking = SystemAudioDuckingService(runner: ControlledDuckingRunner())
        let lease = AudioDuckingLease()
        _ = await ducking.prepare(lease: lease, enabled: true, duckPercent: 100)
        let delegate = AgentAppDelegate(
            options: LaunchOptions(arguments: [CommandLine.arguments[0]]),
            userDefaults: rig.defaults,
            audioDuckingService: ducking,
            notificationService: NotificationService(processRunner: notifications),
            pasteService: rig.service(),
            pasteTargetActivator: PasteTargetActivator(frontmostPID: { rig.activatorFrontPID }),
            pasteActivationTarget: { app in
                rig.activationTargets.append(app.processIdentifier)
                return PasteActivationTarget(
                    pid: 101, isAlive: { true },
                    requestActivation: {
                        rig.activations += 1
                        rig.activatorFrontPID = 101
                        return true
                    }
                )
            },
            pasteFrontmostApplication: { rig.frontmost },
            pasteStatusUpdater: { _, _ in },
            playPasteCompletionSound: {}
        )
        delegate.ipcClient = IPCClient(socketProvider: backend)
        // menubar без созданного значка: тест не заводит системных элементов.
        delegate.settings.mode = "menubar"
        delegate.settings.autoPaste = false
        delegate.settings.clipboardMode = "never_copy"
        delegate.settings.quickEditEnabled = false
        delegate.settings.streamingPasteEnabled = false
        delegate.settings.realtimePreviewEnabled = false
        delegate.dictationDuckingLease = lease
        delegate.activeGenerationToken = ownToken
        delegate.activeGenerationOwner = "dictation"
        delegate.activeGenerationOwnerRevision = 1
        delegate.isRecording = true
        delegate.recordingTargetApp = .current
        return SelfStopFixture(
            delegate: delegate, backend: backend, notifications: notifications,
            ducking: ducking, lease: lease, rig: rig
        )
    }

    func close() {
        delegate.stopDictationSelfStopWatch()
        rig.close()
    }

    func assertCleanedUp(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(delegate.activeGenerationToken, file: file, line: line)
        XCTAssertNil(delegate.activeGenerationOwner, file: file, line: line)
        XCTAssertNil(delegate.dictationDuckingLease, file: file, line: line)
        XCTAssertFalse(delegate.isRecording, file: file, line: line)
        XCTAssertFalse(delegate.isProcessing, file: file, line: line)
        XCTAssertFalse(delegate.recordingStopRecoveryPending, file: file, line: line)
    }

    func wait(seconds: Int = 3, until condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition() && ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForDetection() async {
        await wait { delegate.dictationSelfStopWatch.selfStoppedToken != nil }
    }

    func waitForSamples(_ count: Int) async {
        await wait { backend.methods.count >= count }
    }

    func detect() async {
        delegate.dictationSelfStopWatch.sampleInterval = .milliseconds(5)
        delegate.startDictationSelfStopWatch()
        await waitForDetection()
    }

    func assertPasted(file: StaticString = #filePath, line: UInt = #line) async {
        await wait { rig.events.count >= 2 }
        XCTAssertEqual(rig.events, ["d9", "u9"], file: file, line: line)
    }

    /// Пользователь ушёл в другое приложение.
    func switchToAnotherApp() {
        rig.frontmost = nil
        rig.activatorFrontPID = 202
    }

    /// Активировано и получило вставку именно приложение старта записи.
    func assertPastedIntoCapturedApp(file: StaticString = #filePath, line: UInt = #line) async {
        await assertPasted(file: file, line: line)
        XCTAssertEqual(
            rig.activationTargets, [NSRunningApplication.current.processIdentifier],
            file: file, line: line
        )
        XCTAssertEqual(rig.activations, 1, file: file, line: line)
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

            if status == "unknown_generation" {
                // Так отвечает и перезапущенный backend: про самоостановку не утверждаем.
                XCTAssertTrue(f.notifications.text.contains(DictationSelfStopNotice.resultUnavailable))
                XCTAssertFalse(f.notifications.text.contains("остановилась сама"))
            } else {
                XCTAssertTrue(f.notifications.text.contains("остановилась сама"), status)
            }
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
    func test_watcher_releases_overlay_without_stop_or_paste_and_stays_busy() async {
        let backend = SelfStopBackendFake(state: terminalIdleState())
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }
        f.delegate.settings.autoPaste = true
        f.delegate.settings.clipboardMode = "always_copy"
        f.delegate.dictationSelfStopWatch.sampleInterval = .milliseconds(5)

        f.delegate.startDictationSelfStopWatch()
        await f.waitForDetection()
        await f.waitForSamples(backend.methods.count + 4)

        XCTAssertEqual(f.rig.events, [])
        XCTAssertEqual(f.rig.activationTargets, [])
        XCTAssertEqual(f.rig.board.string(forType: .string), "original")
        XCTAssertEqual(f.delegate.dictationSelfStopWatch.selfStoppedToken, ownToken)
        XCTAssertGreaterThanOrEqual(backend.methods.count, DictationSelfStopDebounce.requiredSamples)
        XCTAssertTrue(backend.methods.allSatisfy { $0 == "get_recording_state" })
        XCTAssertEqual(f.delegate.activeGenerationToken, ownToken)
        XCTAssertNil(f.delegate.dictationDuckingLease)
        // Пока результат не забран, быстрая заметка не вправе затереть token.
        XCTAssertTrue(f.delegate.isRecording)
        _ = f.delegate.applyRecordingStateSnapshot(snapshot())
        XCTAssertTrue(f.delegate.isRecording, "сверка состояния не освобождает диктовку")
        XCTAssertFalse(f.delegate.recordingStopRecoveryPending)
        XCTAssertFalse(f.delegate.dictationStopAutoRetryArmed)
        XCTAssertNil(f.delegate.lastResult)
        XCTAssertTrue(f.notifications.text.contains(DictationSelfStopNotice.detected))

        // Авто-дострел не вправе забрать и вставить результат без нажатия.
        await f.delegate.attemptPendingDictationStopRecovery()
        XCTAssertFalse(backend.methods.contains("stop_recording"))

        await f.delegate.performRecordToggle(wasRecordingLocally: true)
        XCTAssertEqual(backend.params(of: "stop_recording")?["generation_token"] as? String, ownToken)
        f.assertCleanedUp()
    }

    @MainActor
    private func pastingFixture(
        state: [String: Any] = terminalIdleState(),
        stopResult: [String: Any] = ["status": "ok", "text": "поздний текст", "history_id": "fixture"]
    ) async -> SelfStopFixture {
        let f = await SelfStopFixture.make(
            backend: SelfStopBackendFake(state: state, stopResult: stopResult)
        )
        f.delegate.settings.autoPaste = true
        return f
    }

    @MainActor
    func test_press_after_detection_pastes_into_captured_app_though_another_is_frontmost() async {
        let f = await pastingFixture(); defer { f.close() }
        await f.detect()
        f.switchToAnotherApp()

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        await f.assertPastedIntoCapturedApp()
        XCTAssertFalse(f.backend.methods.contains("start_recording"))
        f.assertCleanedUp()
    }

    @MainActor
    func test_press_before_watcher_noticed_pastes_into_captured_app() async {
        let f = await pastingFixture(); defer { f.close() }
        f.switchToAnotherApp()

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        await f.assertPastedIntoCapturedApp()
        f.assertCleanedUp()
    }

    @MainActor
    func test_ordinary_stop_pastes_into_the_captured_app() async {
        let f = await pastingFixture(state: capturingState()); defer { f.close() }
        f.switchToAnotherApp()

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        await f.assertPastedIntoCapturedApp()
        f.assertCleanedUp()
    }

    @MainActor
    func test_auto_refire_after_refused_stop_pastes_like_an_ordinary_stop() async {
        let f = await pastingFixture(); defer { f.close() }
        await f.detect()
        f.backend.setStopError("временный отказ")
        await f.delegate.performRecordToggle(wasRecordingLocally: true)
        XCTAssertTrue(f.delegate.recordingStopRecoveryPending)
        XCTAssertEqual(f.rig.events, [])

        f.backend.setStopError(nil)
        f.switchToAnotherApp()
        await f.delegate.attemptPendingDictationStopRecovery()

        await f.assertPastedIntoCapturedApp()
        XCTAssertTrue(f.notifications.text.contains("достреляна автоматически"))
        f.assertCleanedUp()
    }

    @MainActor
    func test_result_arriving_late_through_polling_is_pasted() async {
        let f = await pastingFixture(); defer { f.close() }
        f.backend.setStopResults([
            ["status": "stop_in_progress"],
            ["status": "ok", "text": "поздний текст", "history_id": "fixture"],
        ])
        f.switchToAnotherApp()

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        XCTAssertEqual(f.backend.stops, 2)
        await f.assertPastedIntoCapturedApp()
        f.assertCleanedUp()
    }

    @MainActor
    func test_preview_fallback_of_self_stop_pastes_like_an_ordinary_stop() async {
        let f = await pastingFixture(stopResult: ["status": "empty_text"])
        defer { f.close() }
        // Обычный fallback читает превью синхронным IPC — на временном сокете.
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ks-\(Int.random(in: 100_000...999_999)).sock")
        servePreviewFallback(socketPath: path, responses: [
            #"{"ok":true,"result":{"preview_text":"сохранённое превью диктовки"}}"#,
            #"{"ok":true,"result":{"id":"history-new"}}"#,
        ])
        defer { unlink(path) }
        f.delegate.ipcClient = IPCClient(socketPath: path, socketProvider: f.backend)
        await f.detect()
        f.switchToAnotherApp()

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        await f.assertPastedIntoCapturedApp()
        await f.wait { f.notifications.text.contains("fallback") }
        XCTAssertTrue(f.notifications.text.contains("fallback"))
        f.assertCleanedUp()
    }

    @MainActor
    func test_second_press_while_result_is_fetched_changes_nothing() async {
        let f = await pastingFixture(); defer { f.close() }
        await f.detect()
        f.backend.holdStop(true)
        let first = Task { @MainActor in
            await f.delegate.performRecordToggle(wasRecordingLocally: true)
        }
        await f.wait { f.backend.stops == 1 }

        await f.delegate.performRecordToggle(wasRecordingLocally: true)

        XCTAssertEqual(f.backend.stops, 1)
        XCTAssertFalse(f.backend.methods.contains("start_recording"))
        XCTAssertTrue(f.delegate.isRecording)
        XCTAssertTrue(f.delegate.isProcessing)
        XCTAssertEqual(f.delegate.activeGenerationToken, ownToken)
        f.backend.holdStop(false)
        await first.value
        await f.assertPasted()
        f.assertCleanedUp()
    }

    @MainActor
    func test_hold_mode_release_after_self_stop_fetches_the_result() async {
        let f = await pastingFixture(); defer { f.close() }
        await f.detect()
        let manager = f.delegate.makeHotkeyManager(settings: f.delegate.settings)

        manager.onHoldStart?()
        manager.onHoldStop?()
        await f.wait { f.delegate.activeGenerationToken == nil }

        XCTAssertEqual(f.backend.stops, 1)
        XCTAssertFalse(f.backend.methods.contains("start_recording"))
        await f.assertPasted()
        f.assertCleanedUp()
    }

    @MainActor
    func test_unfetched_result_does_not_keep_the_agent_busy_forever() async {
        let f = await SelfStopFixture.make(
            backend: SelfStopBackendFake(state: terminalIdleState())
        ); defer { f.close() }
        f.delegate.dictationSelfStopWatch.resultHoldWindow = .milliseconds(40)
        await f.detect()
        await f.wait { f.delegate.activeGenerationToken == nil }

        f.assertCleanedUp()
        XCTAssertNil(f.delegate.recordingTargetApp)
        XCTAssertEqual(f.backend.stops, 0)
        XCTAssertTrue(f.notifications.text.contains(DictationSelfStopNotice.resultExpired))
    }

    @MainActor
    func test_held_generation_never_expires_but_foreign_recording_releases_it() async {
        let backend = SelfStopBackendFake(state: heldState())
        let f = await SelfStopFixture.make(backend: backend); defer { f.close() }
        f.delegate.dictationSelfStopWatch.resultHoldWindow = .milliseconds(20)
        await f.detect()
        await f.waitForSamples(backend.methods.count + 8)
        XCTAssertEqual(f.delegate.activeGenerationToken, ownToken)
        XCTAssertTrue(f.delegate.isRecording)

        backend.setState([
            "is_recording": true, "owner": "meeting",
            "generation_token": "meeting-token", "owner_revision": 2,
        ])
        await f.wait { f.delegate.activeGenerationToken == nil }

        f.assertCleanedUp()
        XCTAssertEqual(backend.stops, 0)
        XCTAssertTrue(f.notifications.text.contains(DictationSelfStopNotice.resultSuperseded))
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

    /// Быстрая заметка пишет свой token поверх: гард по флагу записи обязан
    /// стоять раньше. Сам вызов в тесте показал бы настоящий тост.
    func test_quick_capture_refuses_while_recording_flag_is_up() throws {
        let capture = try source("main+QuickCapture.swift")
        let toggle = try XCTUnwrap(capture.range(of: "func onQuickCaptureToggle()"))
        let rest = toggle.upperBound..<capture.endIndex
        let guardRange = try XCTUnwrap(capture.range(of: "if isRecording", range: rest))
        let claim = try XCTUnwrap(capture.range(of: "quickCaptureActive = true", range: rest))
        XCTAssertLessThan(guardRange.lowerBound, claim.lowerBound)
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
