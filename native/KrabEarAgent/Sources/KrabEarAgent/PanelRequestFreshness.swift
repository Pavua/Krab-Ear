/*
 Актуальность асинхронных ответов карточек панели (волна K5b: PD-02, SCH-02..04, MTG-01).

 Проблема: каждый запрос карточки уходил в свою задачу на глобальной КОНКУРЕНТНОЙ
 очереди, а IPCClient открывает новый сокет на каждый вызов. Порядок прихода ответов на
 main равен порядку их завершения, а не порядку запуска, поэтому запоздалый ответ старого
 запроса (в том числе ошибка/nil) перезаписывал результат более нового.

 Решение: токен поколения на запрос. Результат применяется к UI, только если с момента
 начала запроса не стартовал более новый (`LatestRequestGate`). Состояние живёт в
 `PanelRequestState`, привязанном к контроллеру (расширения не могут хранить свойства).

 Здесь же — шов для тестов: подмена IPC-вызова и вывода тоста. В проде оба — настоящие
 (`IPCClient.call`, `BackendToast.shared`).
*/

import Foundation
import ObjectiveC

/// Поколение запросов одного источника данных: актуален токен только последнего начатого запроса.
/// Потокобезопасен: `begin()` зовут и с main, и с фоновых очередей.
final class LatestRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    /// Начинает новый запрос и делает все прежние токены устаревшими.
    func begin() -> Int {
        lock.lock()
        defer { lock.unlock() }
        current += 1
        return current
    }

    /// `true` — после выдачи этого токена новых запросов не начиналось.
    func isCurrent(_ token: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token == current
    }
}

/// Один IPC-вызов карточки/окна. Шов для тестов: по умолчанию — `IPCClient.call`.
typealias PanelIPCCall = @Sendable (_ method: String, _ params: [String: Any]) throws -> [String: Any]

/// Состояние карточек «Приватность и данные», «Запланированные записи» и окна «Встреча».
/// Поля, помеченные «только main», читаются и пишутся исключительно на главном потоке.
final class PanelRequestState: @unchecked Sendable {
    // MARK: Поколения запросов (потокобезопасны)

    /// Сводка приватности: Gemini- и Claude Design-карточки грузятся независимо.
    let privacyGemini = LatestRequestGate()
    let privacyClaudeDesign = LatestRequestGate()
    /// Список запланированных записей.
    let scheduler = LatestRequestGate()
    /// Открытие отчёта встречи: актуален только последний запрошенный отчёт.
    let meetingOpen = LatestRequestGate()

    // MARK: Состояние UI (только main)

    /// Сколько записей `privacy_mode_enabled` ещё не подтверждено. Пока > 0, карточка
    /// показывает переключатель как «не подтверждён» и не отдаёт активный контрол.
    var privacyWritesInFlight = 0
    /// Последняя применённая сводка приватности: нужна, чтобы перерисовать карточку при
    /// начале/конце записи без нового запроса.
    var lastPrivacyData: PrivacyDashboardData?
    /// Отправка «Запланировать» ещё не завершилась: повторный клик дубликат не создаёт.
    var schedulerSubmitInFlight = false

    // MARK: Шов тестов

    private let lock = NSLock()
    private var injectedCall: PanelIPCCall?

    /// Подмена IPC в тестах (в проде всегда nil).
    var callOverride: PanelIPCCall? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return injectedCall
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            injectedCall = newValue
        }
    }

    /// Вывод тоста; вызывается только на main. В тестах подменяется, чтобы не показывать NSPanel.
    var toast: (String, TimeInterval) -> Void = { message, duration in
        MainActor.assumeIsolated {
            BackendToast.shared.show(message, duration: duration)
        }
    }

    func privacyGate(isClaudeDesign: Bool) -> LatestRequestGate {
        isClaudeDesign ? privacyClaudeDesign : privacyGemini
    }

    /// IPC-вызов для фоновой очереди: подменённый (тесты) либо реальный клиент.
    func ipcCall(_ client: IPCClient) -> PanelIPCCall {
        if let injected = callOverride { return injected }
        return { method, params in try client.call(method: method, params: params) }
    }
}

private enum PanelRequestStateKeys {
    nonisolated(unsafe) static var state: UInt8 = 0
}

private let panelRequestStateCreationLock = NSLock()

extension HistoryPanelController {
    /// Состояние запросов карточек; создаётся лениво при первом обращении.
    var panelRequestState: PanelRequestState {
        panelRequestStateCreationLock.lock()
        defer { panelRequestStateCreationLock.unlock() }
        if let existing = objc_getAssociatedObject(self, &PanelRequestStateKeys.state) as? PanelRequestState {
            return existing
        }
        let created = PanelRequestState()
        objc_setAssociatedObject(self, &PanelRequestStateKeys.state, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }
}
