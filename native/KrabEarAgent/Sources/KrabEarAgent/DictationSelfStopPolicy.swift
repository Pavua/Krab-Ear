/*
 DictationSelfStopPolicy — решения о диктовке, захват которой backend закончил сам.

 Живой случай (05.12.2026): микрофонный поток перестал отдавать кадры. Backend
 финализирует такую диктовку без stop клиента (PR #2469), а агент должен убрать
 оверлей и по нажатию хоткея забрать результат по своему generation token.

 Что отдаёт `get_recording_state` для нашего поколения G1 после самоостановки:
 - захват кончился, но G1 ещё активна (privacy включена или неизвестна, либо
   финализация ещё не началась): `is_recording=false`, `owner=dictation`, наш token;
 - идёт финализация или она завершена: `is_recording=false`, `owner=null`,
   `generation_token=null` (`stop_recording` с token отвечает `stop_in_progress`
   либо закреплённым терминальным ответом).

 Здесь только чистая логика без побочных эффектов — она тестируется юнитами.
*/

import Foundation

/// Локальное состояние агента, от которого зависит право трогать диктовку.
struct DictationSelfStopLocalState: Equatable {
    var generationToken: String?
    var generationOwner: String?
    var ownerRevision: Int?
    var isProcessing = false
    var startInFlight = false
    var startAmbiguous = false
    var stopRecoveryPending = false
    var quickCaptureActive = false
    /// Это поколение передаётся (или передано) встрече.
    var meetingPromotionPending = false
}

/// Что подтверждённый снимок backend говорит о захвате нашего поколения.
enum DictationSelfStopEvidence: Equatable {
    /// Ничего не доказано: запись идёт, снимок не подтверждён или он чужой.
    case absent
    /// Backend отпустил поколение: идёт финализация или она уже завершена.
    case terminalIdle
    /// Захват кончился, но поколение ждёт stop клиента (так ведёт себя privacy).
    case captureEndedHeld
}

enum DictationSelfStopPolicy {
    /// Своя hotkey-диктовка без start/stop в полёте и без незавершённого recovery.
    static func mayAct(_ local: DictationSelfStopLocalState) -> Bool {
        guard let token = local.generationToken, !token.isEmpty else { return false }
        return local.generationOwner == "dictation"
            && !local.isProcessing
            && !local.startInFlight
            && !local.startAmbiguous
            && !local.stopRecoveryPending
            && !local.quickCaptureActive
            && !local.meetingPromotionPending
    }

    static func evidence(
        local: DictationSelfStopLocalState,
        snapshot: RecordingStateSnapshot
    ) -> DictationSelfStopEvidence {
        guard mayAct(local), snapshot.stateVerified else { return .absent }
        if snapshot.provesTerminalIdle { return .terminalIdle }
        guard !snapshot.isRecording,
              snapshot.owner == "dictation",
              snapshot.generationToken == local.generationToken else {
            return .absent
        }
        if let revision = local.ownerRevision, snapshot.ownerRevision != revision {
            return .absent
        }
        return .captureEndedHeld
    }

    /// Надо ли по нажатию забрать результат обычным stop с нашим token.
    /// Для terminal idle требуется, чтобы агент сам считал запись идущей или уже
    /// обнаружил самоостановку: иначе это давно брошенный token, и нажатие
    /// означает новую запись.
    static func shouldFetchOnPress(
        local: DictationSelfStopLocalState,
        snapshot: RecordingStateSnapshot,
        wasRecordingLocally: Bool,
        alreadyDetected: Bool
    ) -> Bool {
        switch evidence(local: local, snapshot: snapshot) {
        case .absent:
            return false
        case .captureEndedHeld:
            return true
        case .terminalIdle:
            return wasRecordingLocally || alreadyDetected
        }
    }
}

/// Один случайный снимок не повод гасить оверлей: нужны несколько подряд
/// подтверждений для одного и того же поколения.
struct DictationSelfStopDebounce {
    static let requiredSamples = 2

    private var token: String?
    private var count = 0

    mutating func observe(_ evidence: DictationSelfStopEvidence, token: String) -> Bool {
        guard evidence != .absent else {
            reset()
            return false
        }
        if self.token != token {
            self.token = token
            count = 0
        }
        count += 1
        return count >= Self.requiredSamples
    }

    mutating func reset() {
        token = nil
        count = 0
    }
}

/// Когда перестать ждать нажатия за результатом самоостановившейся диктовки.
/// Пока ждём, агент считает себя занятым записью, поэтому ожидание конечно.
struct DictationSelfStopPendingTracker {
    /// Backend держит закреплённый ответ не дольше 1800 с с конца финализации
    /// (`_PINNED_REPLAY_TTL_SEC`); запас покрывает саму финализацию. Удержанное
    /// (privacy) поколение срока не имеет и ждёт stop клиента.
    static let resultHoldWindow: Duration = .seconds(35 * 60)

    enum Verdict: Equatable {
        case keep
        /// Backend занят другим поколением.
        case superseded
        /// Закреплённый ответ заведомо истёк.
        case expired
    }

    /// Момент, с которого backend считается отпустившим поколение. Часы без
    /// учёта сна — как монотонные часы backend.
    private var releasedSince: SuspendingClock.Instant?
    private var foreignSamples = 0

    init(evidence: DictationSelfStopEvidence, now: SuspendingClock.Instant) {
        releasedSince = evidence == .terminalIdle ? now : nil
    }

    mutating func observe(
        local: DictationSelfStopLocalState,
        snapshot: RecordingStateSnapshot?,
        now: SuspendingClock.Instant,
        holdWindow: Duration
    ) -> Verdict {
        if let snapshot, snapshot.stateVerified {
            switch DictationSelfStopPolicy.evidence(local: local, snapshot: snapshot) {
            case .terminalIdle:
                foreignSamples = 0
                if releasedSince == nil { releasedSince = now }
            case .captureEndedHeld:
                foreignSamples = 0
                releasedSince = nil
            case .absent:
                let foreign = DictationSelfStopPolicy.mayAct(local)
                    && !snapshot.provesTerminalIdle
                    && snapshot.generationToken != local.generationToken
                foreignSamples = foreign ? foreignSamples + 1 : 0
                // Backend снова говорит о нашем поколении — срок не идёт.
                if !foreign { releasedSince = nil }
                if foreignSamples >= DictationSelfStopDebounce.requiredSamples {
                    return .superseded
                }
            }
        } else {
            foreignSamples = 0
        }
        if let releasedSince, releasedSince.duration(to: now) >= holdWindow {
            return .expired
        }
        return .keep
    }
}

/// Тексты уведомлений о самоостановившейся диктовке.
enum DictationSelfStopNotice {
    static let detected =
        "Запись остановилась сама. Нажмите горячую клавишу, чтобы получить результат."
    static let alreadyStoppedPrefix = "Запись уже остановилась сама. "
    static let noResult = "Результата нет — повторите диктовку."
    /// `unknown_generation`: сюда же приводит перезапуск backend, поэтому текст
    /// не утверждает, что запись остановилась сама.
    static let resultUnavailable =
        "Результат по горячей клавише недоступен: backend больше не знает эту запись " +
        "(перезапуск или истёк срок хранения). Проверьте историю и восстановленные " +
        "записи. Следующее нажатие начнёт новую запись."
    static let resultExpired =
        "Результат остановившейся диктовки больше не ждём: срок его хранения истёк. " +
        "Проверьте историю и восстановленные записи. Следующее нажатие начнёт новую запись."
    static let resultSuperseded =
        "Backend занят другой записью — результат остановившейся диктовки по горячей " +
        "клавише не получить. Проверьте историю и восстановленные записи."

    static func decorate(_ message: String, selfStopped: Bool) -> String {
        selfStopped ? alreadyStoppedPrefix + message : message
    }
}
