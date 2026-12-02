import Foundation

/// Строгий разбор ответа backend на `call_start`.
///
/// 🔴 Раньше любой `result` без отказа «не настроен» порождал сессию: `ok == false` или отсутствие
/// `session_id` давали фантомный звонок со случайным UUID и polling несуществующей сессии.
/// Теперь успех = непустой строковый `session_id` и `ok != false`.
enum CallDialOutcome: Equatable {
    /// Ответа нет (таймаут, обрыв, битый конверт): запрос мог дойти, звонок мог начаться.
    case missingResponse
    /// Запрос не ушёл: сокет не создан или не подключён. Звонка точно нет.
    case notDelivered
    case needsConfiguration
    case started(sessionID: String, status: String)
    case failed(String)

    /// Коды сверены с backend буква в букву: `gateway_not_configured` возвращает
    /// GatewayCallProvider, `call_provider_unavailable` — CallSessionService.
    static let notConfiguredCodes: Set<String> = ["gateway_not_configured", "call_provider_unavailable"]

    /// Брошенная ошибка IPC. Тот же водораздел, что в `CallEndOutcome.from(error:)`.
    ///
    /// `.backendError` — любой конверт `ok: false`. Тот, при котором набор ещё идёт (backstop IPC,
    /// 180 с), сюда не доходит: `call_start` ждёт 60 с и раньше получает `.timeout`. Остальные
    /// конверты (отказ до выполнения, исключение обработчика) считаются определённым отказом;
    /// для исключения после набора это не доказано.
    ///
    /// Не-`IPCError` сегодня бросается только до записи в сокет (`MainThreadSyncIPCRefusal`,
    /// сериализация запроса). Это fail-open: новая ошибка после отправки, не оформленная как
    /// `IPCError`, тоже разрешила бы повторный набор.
    static func from(error: Error) -> CallDialOutcome {
        guard let ipcError = error as? IPCError else { return .notDelivered }
        switch ipcError {
        case .backendError: return .failed("backend_error")
        case .socketCreateFailed, .socketConnectFailed: return .notDelivered
        case .writeFailed, .readFailed, .timeout, .invalidResponse: return .missingResponse
        }
    }

    static func parse(_ response: [String: Any]?) -> CallDialOutcome {
        guard let response else { return .missingResponse }
        if let error = response["error"] as? [String: Any] {
            let code = (error["code"] as? String) ?? "unknown_error"
            return notConfiguredCodes.contains(code) ? .needsConfiguration : .failed(code)
        }
        guard let result = response["result"] as? [String: Any] else { return .failed("no_result") }
        if (result["ok"] as? Bool) == false {
            // call_start отвечает отказом В PAYLOAD, а не конвертом ошибки.
            let code = (result["error"] as? String) ?? "call_start_refused"
            return notConfiguredCodes.contains(code) ? .needsConfiguration : .failed(code)
        }
        guard let sessionID = (result["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty else { return .failed("no_session_id") }
        return .started(sessionID: sessionID, status: (result["status"] as? String) ?? "dialing")
    }

    /// Код backend буква в букву: `GatewayCallProvider.ERR_DIAL_UNKNOWN`.
    static let dialUnknownCode = "gateway_dial_unknown"
    /// Шлюз ответил успехом без идентификатора сессии (`GatewayCallProvider.dial`).
    static let noSessionIDCode = "gateway_no_session_id"
    /// Коды, после которых линия могла подняться: это не отказ, набор сверяется с журналом.
    static let unknownDialCodes: Set<String> = [dialUnknownCode, noSessionIDCode]

    /// Текст отказа набора. Для `unknownDialCodes` совет «проверьте настройки» неуместен.
    static func failureMessage(code: String) -> String {
        if code == dialUnknownCode {
            return "Шлюз не ответил вовремя: звонок мог начаться. "
                + "Проверьте активные звонки в Voice Gateway, прежде чем набирать снова."
        }
        if code == noSessionIDCode {
            return "Шлюз принял звонок, но не вернул идентификатор: звонок мог начаться. "
                + "Проверьте активные звонки в Voice Gateway, прежде чем набирать снова."
        }
        return "Не удалось начать звонок (\(code)). Проверьте настройки Voice Gateway."
    }
}

/// Поиск в журнале звонка, ответ на набор которого потерян (`call_session_list`, контракт прежний).
///
/// Находка доказывает, что звонок есть; пустой результат НЕ доказывает, что его нет: журнал пишется
/// после ответа шлюза, а при `gateway_dial_unknown` записи может не быть вовсе.
enum CallDialRecovery {
    struct Match: Equatable {
        let sessionID: String
        let status: CallSession.Status
    }

    /// Статусы, в которых у найденного звонка видны «Положить трубку» и экстренная остановка.
    static let adoptableStatuses: Set<CallSession.Status> = [.dialing, .connected, .talking]
    /// `created_at` журнала обрезан до секунд.
    static let clockSlackSec: TimeInterval = 5

    /// Первая (список идёт от новых) живая линия шлюза на этот номер, заведённая после нажатия.
    /// Старые незакрытые записи не годятся: управление ими не прервало бы новый звонок.
    static func liveMatch(in response: [String: Any]?, phone: String, dialStartedAt: Date) -> Match? {
        guard let result = response?["result"] as? [String: Any],
              let sessions = result["sessions"] as? [[String: Any]] else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let earliest = dialStartedAt.addingTimeInterval(-clockSlackSec)
        for entry in sessions {
            guard let id = entry["id"] as? String, !id.isEmpty,
                  (entry["phone_number"] as? String) == phone,
                  let line = entry["gateway_session_id"] as? String, !line.isEmpty,
                  let raw = entry["status"] as? String,
                  let status = CallBackendStatus.uiRawValue(raw).flatMap(CallSession.Status.init(rawValue:)),
                  adoptableStatuses.contains(status),
                  let createdRaw = entry["created_at"] as? String,
                  let created = formatter.date(from: createdRaw), created >= earliest
            else { continue }
            return Match(sessionID: id, status: status)
        }
        return nil
    }
}

/// Перевод статуса журнала backend (`CallStatus`) в статус UI (`CallSession.Status`).
///
/// 🔴 Журнал заканчивает звонок словами `completed` / `failed`, UI знает `ended` / `error`.
/// Сырое значение не совпадало, и опрос не замечал конца звонка, завершённого не кнопкой.
enum CallBackendStatus {
    private static let liveStatuses: Set<String> = ["idle", "dialing", "connected", "talking", "ending"]

    /// Возвращает rawValue для `CallSession.Status` или `nil` для неизвестного статуса.
    static func uiRawValue(_ backendStatus: String) -> String? {
        let status = backendStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch status {
        case "completed": return "ended"
        case "failed": return "error"
        default: return liveStatuses.contains(status) ? status : nil
        }
    }
}

/// Строгий разбор ответа на `call_session_end`.
///
/// 🔴 Раньше `try?` проглатывал ошибку, а UI всё равно помечал сессию `.ended`: живой звонок
/// выглядел завершённым. `.ended` только при подтверждённом ответе без ошибки.
enum CallEndOutcome: Equatable {
    case ended
    case failed(String)
    /// Ответа нет (таймаут, обрыв, битый конверт): backend мог уже завершить звонок, а мог и нет.
    /// Это не отказ — тексту «не удалось» здесь не место.
    case unknown

    /// Брошенная ошибка IPC. Конверт `ok: false` — отказ backend. Сокет не создан или не подключён —
    /// запрос не ушёл, это тоже определённый отказ. Таймаут, обрыв записи/чтения и битый ответ —
    /// исход неизвестен: запрос мог дойти и выполниться.
    static func from(error: Error) -> CallEndOutcome {
        guard let ipcError = error as? IPCError else { return .failed("not_sent") }
        switch ipcError {
        case .backendError: return .failed("backend_error")
        case .socketCreateFailed, .socketConnectFailed: return .failed("not_delivered")
        case .writeFailed, .readFailed, .timeout, .invalidResponse: return .unknown
        }
    }

    static func parse(_ response: [String: Any]?) -> CallEndOutcome {
        guard let response else { return .failed("no_response") }
        if let error = response["error"] as? [String: Any] {
            return .failed((error["code"] as? String) ?? "unknown_error")
        }
        guard let result = response["result"] as? [String: Any] else { return .failed("no_result") }
        let status = (result["status"] as? String)?.lowercased()
        if IPCWire.strictBool(result["ok"]) == false {
            // Повторный end по уже завершённой сессии: backend отвечает invalid_state_transition
            // с терминальным current_state. Звонка больше нет, для UI это «завершён».
            if (result["reason"] as? String) == "invalid_state_transition",
               let current = (result["current_state"] as? String)?.lowercased(),
               terminalStatuses.contains(current) {
                return .ended
            }
            return .failed((result["error"] as? String) ?? (result["reason"] as? String) ?? "call_end_refused")
        }
        // Подтверждение должно быть положительным: пустой result, нестроковый ok и нетерминальный
        // status («active», «talking») завершением не считаются.
        if let status, !terminalStatuses.contains(status) { return .failed("not_terminal:\(status)") }
        if IPCWire.strictBool(result["ok"]) == true || status != nil { return .ended }
        return .failed("no_acknowledgement")
    }

    /// Терминальные статусы backend (`CallStatus.COMPLETED`/`FAILED`).
    static let terminalStatuses: Set<String> = ["completed", "failed"]

    /// Отказ завершить звонок не должен «оживлять» сессию, уже помеченную завершённой
    /// конкурирующим обработчиком (hangup и emergency stop шлют end независимо).
    static func shouldRestoreAfterFailedEnd(sessionAlreadyEnded: Bool) -> Bool {
        !sessionAlreadyEnded
    }
}
