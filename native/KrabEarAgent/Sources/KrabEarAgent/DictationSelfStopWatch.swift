/*
 DictationSelfStopWatch — наблюдение за самоостановкой во время hotkey-диктовки.

 Отдельный async-опрос, потому что опрос оверлея живёт только при включённом
 realtime-превью. Наблюдатель ничего не вставляет и не шлёт stop: он гасит
 оверлей, возвращает звук и wake word и сообщает пользователю. Результат
 забирает следующее нажатие (main+HotkeyRecording.swift).
*/

import AppKit
import Foundation

@MainActor
final class DictationSelfStopWatchState {
    var task: Task<Void, Never>?
    /// Поколение, о самоостановке которого агент уже знает.
    var selfStoppedToken: String?
    /// Интервал между снимками; тесты его сокращают.
    var sampleInterval: Duration = .seconds(2)
}

private nonisolated(unsafe) var dictationSelfStopWatchStateKey: UInt8 = 0

extension AgentAppDelegate {

    var dictationSelfStopWatch: DictationSelfStopWatchState {
        if let state = objc_getAssociatedObject(
            self, &dictationSelfStopWatchStateKey
        ) as? DictationSelfStopWatchState {
            return state
        }
        let state = DictationSelfStopWatchState()
        objc_setAssociatedObject(
            self, &dictationSelfStopWatchStateKey, state,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        return state
    }

    func dictationSelfStopLocalState() -> DictationSelfStopLocalState {
        DictationSelfStopLocalState(
            generationToken: activeGenerationToken,
            generationOwner: activeGenerationOwner,
            ownerRevision: activeGenerationOwnerRevision,
            isProcessing: isProcessing,
            startInFlight: recordingStartInFlight,
            startAmbiguous: recordingStartAmbiguous,
            stopRecoveryPending: recordingStopRecoveryPending,
            quickCaptureActive: quickCaptureActive,
            meetingPromotionPending: promotedMeetingDucking != nil
                || (pendingMeetingPromotionToken != nil
                    && pendingMeetingPromotionToken == activeGenerationToken)
        )
    }

    func isSelfStoppedDictation(_ token: String?) -> Bool {
        guard let token else { return false }
        return dictationSelfStopWatch.selfStoppedToken == token
    }

    /// Начать наблюдение за только что опубликованным поколением диктовки.
    func startDictationSelfStopWatch() {
        stopDictationSelfStopWatch()
        guard let token = activeGenerationToken, !token.isEmpty,
              activeGenerationOwner == "dictation" else { return }
        let interval = dictationSelfStopWatch.sampleInterval
        dictationSelfStopWatch.task = Task { @MainActor [weak self] in
            var debounce = DictationSelfStopDebounce()
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                // Новое поколение, встреча, быстрая заметка или terminal cleanup.
                let before = self.dictationSelfStopLocalState()
                guard before.generationToken == token,
                      before.generationOwner == "dictation" else { return }
                guard DictationSelfStopPolicy.mayAct(before) else {
                    debounce.reset()
                    continue
                }
                let snapshot = await self.dictationSelfStopSnapshot()
                guard !Task.isCancelled else { return }
                // Пока шёл IPC, мог начаться stop или смениться поколение.
                guard let snapshot, self.dictationSelfStopLocalState() == before else {
                    debounce.reset()
                    continue
                }
                let evidence = DictationSelfStopPolicy.evidence(
                    local: before, snapshot: snapshot
                )
                if debounce.observe(evidence, token: token) {
                    self.handleDictationSelfStopDetected(evidence)
                    return
                }
            }
        }
    }

    func stopDictationSelfStopWatch() {
        dictationSelfStopWatch.task?.cancel()
        dictationSelfStopWatch.task = nil
    }

    /// Только async IPC и без recovery-обвязки: фоновое чтение не вправе
    /// перезапускать backend.
    private func dictationSelfStopSnapshot() async -> RecordingStateSnapshot? {
        let client = ipcClient
        guard
            let response = try? await client.callAsync(
                method: "get_recording_state",
                params: [:],
                timeoutSec: IPCClient.quickTimeoutSec
            ),
            let state = response["result"] as? [String: Any]
        else {
            return nil
        }
        return RecordingStateSnapshot(verifiedState: state)
    }

    private func handleDictationSelfStopDetected(_ evidence: DictationSelfStopEvidence) {
        guard let token = activeGenerationToken else { return }
        logger.warn("Захват диктовки закончился без команды stop — убираю индикацию записи")
        dictationSelfStopWatch.selfStoppedToken = token
        dictationSelfStopWatch.task = nil
        // Отпущенное backend поколение — запись больше не идёт. Удержанное
        // (privacy) остаётся локально занятым: иначе быстрая заметка начала бы
        // запись поверх, и backend финализировал бы диктовку без получателя.
        if evidence == .terminalIdle {
            isRecording = false
        }
        // Прячет оверлей, гасит SSE превью/streaming paste и возвращает wake word.
        stopRealtimeOverlayPolling()
        releaseDictationDucking(expectedLease: dictationDuckingLease)
        refreshStatusItemTitle()
        rebuildStatusMenu()
        notify(title: "Krab Ear", body: DictationSelfStopNotice.detected)
    }
}
