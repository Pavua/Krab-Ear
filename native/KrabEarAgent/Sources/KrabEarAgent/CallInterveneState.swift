/*
 CallInterveneState — решения кнопки «Вмешаться» (`call_intervene` / `call_resume_bot`).

 Связи модуля:
 1) CallAutomationController: держит состояние, шлёт IPC и показывает уведомление.
 2) Контракт ответа — docs/IPC_API_REFERENCE.md (`call_intervene`, `call_resume_bot`).

 🔴 Раньше контроллер глотал ответ (`let _ = try?`) и переключал кнопку всегда: отказ
 `gateway_agent_control_unavailable` и таймаут выглядели как «бот замолчал».
 Управлять ботом живого звонка backend не умеет вовсе: единственный успех — локальная
 пометка в журнале (`scope: "local_only"`), и выдавать её за управление звонком нельзя.
*/

import Foundation

/// Строгий разбор исхода `call_intervene` / `call_resume_bot`.
enum CallInterveneOutcome: Equatable {
    /// Подтверждён только локальный флаг журнала; на живой звонок он не влияет.
    case localOnly
    /// Backend явно отказал: отказом в payload или конвертом ошибки.
    case refused(code: String)
    /// Подтверждения нет (таймаут, обрыв, неожиданная форма ответа): результат неизвестен.
    case unconfirmed

    /// Код backend буква в букву: `CallSessionService._gateway_agent_control_refusal`.
    static let gatewayControlUnavailableCode = "gateway_agent_control_unavailable"
    static let localOnlyScope = "local_only"

    static func parse(_ response: [String: Any], request: CallInterveneState.Request) -> CallInterveneOutcome {
        if let error = response["error"] as? [String: Any] {
            return .refused(code: (error["code"] as? String) ?? "unknown_error")
        }
        guard let result = response["result"] as? [String: Any] else { return .unconfirmed }
        let ok = IPCWire.strictBool(result["ok"])
        if ok == false { return .refused(code: (result["error"] as? String) ?? "refused") }
        // Успех принимается только в задокументированной форме. Любая другая (без scope, с чужой
        // сессией, с противоположным флагом) — не подтверждение, а тем более не управление звонком.
        guard ok == true,
              (result["session_id"] as? String) == request.sessionID,
              IPCWire.strictBool(result["bot_active"]) == !request.takeover,
              (result["scope"] as? String) == localOnlyScope
        else { return .unconfirmed }
        return .localOnly
    }

    /// Брошенная ошибка IPC: конверт `ok: false` — это отказ, остальное — неизвестность.
    static func from(error: Error) -> CallInterveneOutcome {
        if let ipcError = error as? IPCError, case .backendError = ipcError {
            return .refused(code: "backend_error")
        }
        return .unconfirmed
    }
}

/// Что сказать оператору после ответа.
struct CallInterveneNotice: Equatable {
    let title: String
    let message: String

    init(outcome: CallInterveneOutcome, takeover: Bool) {
        switch outcome {
        case .localOnly:
            title = "Только локальная пометка"
            message = (takeover
                ? "Вмешательство отмечено только в журнале Krab Ear."
                : "Пометка вмешательства снята только в журнале Krab Ear.")
                + " На бота и живой звонок это не влияет."
        case .refused(let code) where code == CallInterveneOutcome.gatewayControlUnavailableCode:
            title = "Управление ботом недоступно"
            message = "Управление агентом Voice Gateway из Krab Ear недоступно: на бота в звонке "
                + "команда не повлияла. Чтобы прервать разговор, завершите звонок."
        case .refused(let code):
            title = "Команда отклонена"
            message = "Backend отклонил команду (\(code)). Состояние не изменено."
        case .unconfirmed:
            title = "Нет подтверждения"
            message = "Backend не подтвердил команду: результат неизвестен. Не рассчитывайте, "
                + "что она повлияла на бота."
        }
    }
}

/// Состояние кнопки: привязка к сессии, один запрос в полёте, отсев устаревших ответов.
struct CallInterveneState {
    /// Билет одного запроса. `serial` не даёт ответу из прошлой привязки сойти за текущий.
    struct Request: Equatable {
        let sessionID: String
        /// `true` — `call_intervene`, `false` — `call_resume_bot`.
        let takeover: Bool
        let serial: Int

        var method: String { takeover ? "call_intervene" : "call_resume_bot" }
    }

    private(set) var sessionID: String?
    /// Подтверждённая backend локальная пометка. Это НЕ «бот заглушён».
    private(set) var isMarkedLocally = false
    private var pending: Request?
    private var lastSerial = 0

    var buttonTitle: String { isMarkedLocally ? "Снять пометку" : "Вмешаться" }
    var isButtonEnabled: Bool { sessionID != nil && pending == nil }

    /// Зовётся при каждой перерисовке сессии: та же сессия ничего не сбрасывает,
    /// новая или завершённая сбрасывает пометку и обесценивает запрос в полёте.
    mutating func bind(session: CallSession?) {
        let isOver = session?.status == .ended || session?.status == .error
        let newID = isOver ? nil : session?.sessionID
        guard newID != sessionID else { return }
        sessionID = newID
        isMarkedLocally = false
        pending = nil
    }

    /// `nil` — слать нечего: нет сессии или прошлый запрос ещё не ответил.
    mutating func begin() -> Request? {
        guard let sessionID, pending == nil else { return nil }
        lastSerial += 1
        let request = Request(sessionID: sessionID, takeover: !isMarkedLocally, serial: lastSerial)
        pending = request
        return request
    }

    /// `nil` — ответ устарел: ни состояние, ни оператора трогать нельзя.
    mutating func finish(_ request: Request, outcome: CallInterveneOutcome) -> CallInterveneNotice? {
        guard request == pending else { return nil }
        pending = nil
        if outcome == .localOnly { isMarkedLocally = request.takeover }
        return CallInterveneNotice(outcome: outcome, takeover: request.takeover)
    }
}
