/*
 DictationSelfStopWatch — наблюдение за самоостановкой во время hotkey-диктовки.

 Отдельный async-опрос, потому что опрос оверлея живёт только при включённом
 realtime-превью. Наблюдатель ничего не вставляет и не шлёт stop: он гасит
 оверлей, возвращает звук и wake word и сообщает пользователю. Результат
 забирает следующее нажатие (main+HotkeyRecording.swift). До этого агент
 остаётся локально «занят записью»: иначе быстрая заметка затёрла бы token, а
 отпускание клавиши в hold-режиме ничего не делало бы. Ожидание конечно: когда
 backend уже не может хранить результат, наблюдатель освобождает состояние.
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
    /// Сколько ждать нажатия за результатом; тесты сокращают.
    var resultHoldWindow: Duration = DictationSelfStopPendingTracker.resultHoldWindow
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

    /// Держит ли незабранный результат локальный флаг записи при этом снимке.
    /// Идущий stop не считается препятствием: повторное нажатие во время
    /// получения результата не должно «освобождать» диктовку.
    func keepsLocalDictationForSelfStop(_ snapshot: RecordingStateSnapshot) -> Bool {
        guard isSelfStoppedDictation(activeGenerationToken) else { return false }
        var local = dictationSelfStopLocalState()
        local.isProcessing = false
        return DictationSelfStopPolicy.evidence(local: local, snapshot: snapshot) != .absent
    }

    /// Начать наблюдение за только что опубликованным поколением диктовки.
    func startDictationSelfStopWatch() {
        stopDictationSelfStopWatch()
        guard let token = activeGenerationToken, !token.isEmpty,
              activeGenerationOwner == "dictation" else { return }
        let interval = dictationSelfStopWatch.sampleInterval
        dictationSelfStopWatch.task = Task { @MainActor [weak self] in
            var debounce = DictationSelfStopDebounce()
            // nil — самоостановка ещё не обнаружена.
            var pending: DictationSelfStopPendingTracker?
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
                // Переключатель превью в настройках мог заново показать оверлей.
                if pending != nil, self.realtimeOverlayTimer != nil {
                    self.stopRealtimeOverlayPolling()
                }
                let snapshot = await self.dictationSelfStopSnapshot()
                guard !Task.isCancelled else { return }
                // Пока шёл IPC, мог начаться stop или смениться поколение.
                guard self.dictationSelfStopLocalState() == before else {
                    debounce.reset()
                    continue
                }
                if var tracker = pending {
                    let verdict = tracker.observe(
                        local: before, snapshot: snapshot,
                        now: SuspendingClock().now,
                        holdWindow: self.dictationSelfStopWatch.resultHoldWindow
                    )
                    pending = tracker
                    switch verdict {
                    case .keep:
                        continue
                    case .superseded:
                        self.releaseUnfetchedSelfStop(DictationSelfStopNotice.resultSuperseded)
                        return
                    case .expired:
                        self.releaseUnfetchedSelfStop(DictationSelfStopNotice.resultExpired)
                        return
                    }
                }
                guard let snapshot else {
                    debounce.reset()
                    continue
                }
                let evidence = DictationSelfStopPolicy.evidence(
                    local: before, snapshot: snapshot
                )
                if debounce.observe(evidence, token: token) {
                    self.handleDictationSelfStopDetected()
                    pending = DictationSelfStopPendingTracker(
                        evidence: evidence, now: SuspendingClock().now
                    )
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

    private func handleDictationSelfStopDetected() {
        guard let token = activeGenerationToken else { return }
        logger.warn("Захват диктовки закончился без команды stop — убираю индикацию записи")
        dictationSelfStopWatch.selfStoppedToken = token
        // Результат ещё не забран: локально остаёмся заняты, чтобы быстрая
        // заметка не затёрла token, а отпускание клавиши в hold-режиме работало.
        isRecording = true
        // Прячет оверлей, гасит SSE превью/streaming paste и возвращает wake word.
        stopRealtimeOverlayPolling()
        releaseDictationDucking(expectedLease: dictationDuckingLease)
        refreshStatusItemTitle()
        rebuildStatusMenu()
        notify(title: "Krab Ear", body: DictationSelfStopNotice.detected)
    }

    /// Результата по этому token больше не получить: освобождаем состояние.
    private func releaseUnfetchedSelfStop(_ message: String) {
        logger.warn("Результат самоостановившейся диктовки не забран — освобождаю состояние")
        dictationSelfStopWatch.task = nil
        activeGenerationToken = nil
        activeGenerationOwner = nil
        activeGenerationOwnerRevision = nil
        activeGenerationStartRequestID = nil
        isRecording = false
        recordingTargetApp = nil
        releaseDictationDucking(expectedLease: dictationDuckingLease)
        refreshStatusItemTitle()
        rebuildStatusMenu()
        notify(title: "Krab Ear", body: message)
    }
}
