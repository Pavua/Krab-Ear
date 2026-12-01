/*
 Сериализация IPC и «поколения» запросов для карточек настроек со списками
 (текстовые сниппеты, пресеты конфигурации). Волна K5a (SN-03/SN-04, CP-03).

 Проблема: каждая операция (add/remove/list) уходила в свою задачу на глобальной
 КОНКУРЕНТНОЙ очереди, а IPCClient открывает новый сокет на каждый вызов. Два быстрых
 клика доходили до backend в произвольном порядке, а запоздалый ответ старого запроса
 списка перезаписывал результат нового (или показывал устаревшую ошибку).

 Решение (по образцу QuickCaptureSettingsSync):
 * одна ПОСЛЕДОВАТЕЛЬНАЯ очередь на карточку — IPC уходит в порядке кликов;
 * токен поколения на каждый запрос списка — результат применяется к UI, только если
   с момента его начала не стартовал более новый запрос.
*/

import Foundation

/// Поколение запросов одного списка: актуален только токен последнего начатого запроса.
/// Потокобезопасен: `begin()` зовут и с main, и с фоновых очередей.
final class RequestGenerationGate: @unchecked Sendable {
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

/// Один IPC-вызов карточки. Шов для тестов: по умолчанию — `IPCClient.call`.
typealias SettingsListIPCCall = @Sendable (_ method: String, _ params: [String: Any]) throws -> [String: Any]

/// Очереди и поколения карточек сниппетов/пресетов одного контроллера.
final class SettingsListIOState: @unchecked Sendable {
    /// add/remove/list сниппетов идут строго в порядке постановки.
    let snippetsQueue = DispatchQueue(label: "krab.textSnippetsIO", qos: .userInitiated)
    /// create/delete/import/list пресетов идут строго в порядке постановки.
    let presetsQueue = DispatchQueue(label: "krab.configPresetsIO", qos: .userInitiated)

    private let snippetsGemini = RequestGenerationGate()
    private let snippetsClaudeDesign = RequestGenerationGate()
    private let presetsGemini = RequestGenerationGate()
    private let presetsClaudeDesign = RequestGenerationGate()

    private let lock = NSLock()
    private var injectedCall: SettingsListIPCCall?

    /// Подмена IPC в тестах (в проде всегда nil).
    var callOverride: SettingsListIPCCall? {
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

    func snippetsGate(isClaudeDesign: Bool) -> RequestGenerationGate {
        isClaudeDesign ? snippetsClaudeDesign : snippetsGemini
    }

    func presetsGate(isClaudeDesign: Bool) -> RequestGenerationGate {
        isClaudeDesign ? presetsClaudeDesign : presetsGemini
    }

    /// IPC-вызов для фоновой очереди: подменённый (тесты) либо реальный клиент.
    func ipcCall(_ client: IPCClient) -> SettingsListIPCCall {
        if let injected = callOverride { return injected }
        return { method, params in try client.call(method: method, params: params) }
    }
}

private enum SettingsListIOKeys {
    nonisolated(unsafe) static var state: UInt8 = 0
}

private let settingsListIOCreationLock = NSLock()

extension HistoryPanelController {
    /// Состояние IO карточек сниппетов/пресетов; создаётся лениво при первом обращении.
    var settingsListIO: SettingsListIOState {
        settingsListIOCreationLock.lock()
        defer { settingsListIOCreationLock.unlock() }
        if let existing = objc_getAssociatedObject(self, &SettingsListIOKeys.state) as? SettingsListIOState {
            return existing
        }
        let created = SettingsListIOState()
        objc_setAssociatedObject(self, &SettingsListIOKeys.state, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }
}
