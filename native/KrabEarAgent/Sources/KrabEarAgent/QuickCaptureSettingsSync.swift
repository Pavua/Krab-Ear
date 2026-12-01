import Foundation

/// Ключи «Быстрых заметок», которые живут вне кэшируемой AgentSettings и читаются/пишутся
/// живьём через `get_settings` / `set_settings` (см. main+QuickCapture.swift).
enum QuickCaptureSettingKey: String, CaseIterable, Sendable {
    case notes = "quick_capture_send_to_notes"
    case obsidian = "quick_capture_obsidian_sync"
    case showPanel = "quick_capture_show_panel"
    case hotkey = "quick_capture_hotkey"
}

/// Значение одного ключа: булев флаг либо идентификатор комбинации хоткея.
enum QuickCaptureSettingValue: Equatable, Sendable {
    case flag(Bool)
    case hotkey(String)

    /// Значение для `set_settings`.
    var wireValue: Any {
        switch self {
        case .flag(let on): return on
        case .hotkey(let id): return id
        }
    }

    /// Разбор значения из ответа `get_settings`. Отсутствующий ключ или значение не того типа — `nil`
    /// («backend ничего не сообщил»), а НЕ «выключено»: иначе устаревший или усечённый ответ молча
    /// гасил бы чекбокс, который владелец включил (экспорт заметок наружу — privacy-чувствительное место).
    static func parse(_ key: QuickCaptureSettingKey, from raw: Any?) -> QuickCaptureSettingValue? {
        switch key {
        case .notes, .obsidian, .showPanel:
            guard let flag = raw as? Bool else { return nil }
            return .flag(flag)
        case .hotkey:
            guard let id = raw as? String, !id.isEmpty else { return nil }
            return .hotkey(id)
        }
    }

    /// Прежнее значение флага, если оно неизвестно иначе: чекбокс только что переключён кликом.
    fileprivate var invertedFlag: QuickCaptureSettingValue? {
        if case .flag(let on) = self { return .flag(!on) }
        return nil
    }
}

/// Чистая модель состояния Quick Capture: подтверждённые backend'ом значения и «поколения» записей.
/// Без AppKit и без IPC — поэтому проверяется поведенческими тестами, а не подстроками исходника.
///
/// Инварианты (KC-S02):
/// * каждая запись получает токен (поколение) своего ключа; «последняя» — запись с наибольшим токеном;
/// * при отказе контрол возвращается к ПОДТВЕРЖДЁННОМУ значению, а не инвертируется;
/// * отказ устаревшей записи (позже была начата новая) UI не трогает — им владеет последняя запись;
/// * ответ `get_settings` применяется к ключу, только если с момента его запуска по этому ключу не
///   стартовала новая запись и ключ не был занят записью в полёте.
struct QuickCaptureSettingsModel {
    struct WriteTicket: Sendable {
        let key: QuickCaptureSettingKey
        let value: QuickCaptureSettingValue
        let token: Int
        /// Что показывал контрол до клика (если известно): запасной вариант отката без подтверждённого значения.
        let previous: QuickCaptureSettingValue?
    }

    struct ReadTicket: Sendable {
        fileprivate let epochs: [QuickCaptureSettingKey: Int]
    }

    enum WriteResolution: Equatable {
        /// Запись подтверждена backend'ом.
        case committed
        /// Запись не прошла, но позже начата более новая: UI не трогаем, итог решит она.
        case supersededFailure
        /// Последняя запись не прошла: вернуть контрол к `restoreTo` (nil — вернуть нечего).
        case latestFailure(restoreTo: QuickCaptureSettingValue?)
    }

    private(set) var confirmed: [QuickCaptureSettingKey: QuickCaptureSettingValue] = [:]
    private var displayed: [QuickCaptureSettingKey: QuickCaptureSettingValue] = [:]
    private var epoch: [QuickCaptureSettingKey: Int] = [:]
    private var inFlight: [QuickCaptureSettingKey: Int] = [:]
    private var committedToken: [QuickCaptureSettingKey: Int] = [:]

    mutating func beginWrite(_ key: QuickCaptureSettingKey, value: QuickCaptureSettingValue) -> WriteTicket {
        let token = (epoch[key] ?? 0) + 1
        epoch[key] = token
        inFlight[key, default: 0] += 1
        let previous = displayed[key] ?? value.invertedFlag
        displayed[key] = value
        return WriteTicket(key: key, value: value, token: token, previous: previous)
    }

    func isLatest(_ ticket: WriteTicket) -> Bool {
        epoch[ticket.key] == ticket.token
    }

    mutating func finishWrite(_ ticket: WriteTicket, saved: Bool) -> WriteResolution {
        inFlight[ticket.key] = max(0, (inFlight[ticket.key] ?? 0) - 1)
        if saved {
            // Подтверждённым считаем значение самой поздней из подтверждённых записей.
            if ticket.token >= (committedToken[ticket.key] ?? 0) {
                committedToken[ticket.key] = ticket.token
                confirmed[ticket.key] = ticket.value
            }
            return .committed
        }
        guard isLatest(ticket) else { return .supersededFailure }
        let target = confirmed[ticket.key] ?? ticket.previous
        if let target { displayed[ticket.key] = target }
        return .latestFailure(restoreTo: target)
    }

    /// Снимок для чтения: только ключи, не занятые записью в полёте, с их текущим поколением.
    func beginRead() -> ReadTicket {
        var epochs: [QuickCaptureSettingKey: Int] = [:]
        for key in QuickCaptureSettingKey.allCases where (inFlight[key] ?? 0) == 0 {
            epochs[key] = epoch[key] ?? 0
        }
        return ReadTicket(epochs: epochs)
    }

    /// `true` — значение прочитанного ответа можно показывать (и считать подтверждённым).
    mutating func acceptRead(_ key: QuickCaptureSettingKey, value: QuickCaptureSettingValue,
                             ticket: ReadTicket) -> Bool {
        guard let startedAt = ticket.epochs[key],
              (epoch[key] ?? 0) == startedAt,
              (inFlight[key] ?? 0) == 0 else { return false }
        confirmed[key] = value
        displayed[key] = value
        return true
    }
}

/// Сериализует IO Quick Capture и применяет итог к контролам только по правилам модели.
/// Запись и чтение идут через ОДНУ последовательную очередь: на параллельной глобальной два быстрых клика
/// могли дойти до backend в обратном порядке, а `get_settings` — обогнать ещё не закоммиченную запись.
@MainActor
final class QuickCaptureSettingsSync {
    typealias IPCCall = @Sendable (_ method: String, _ params: [String: Any]) throws -> [String: Any]

    static let failureMessage = "Настройку не удалось сохранить"
    static let failureRestoredMessage = "Настройку не удалось сохранить — возвращено прежнее значение"

    private var model = QuickCaptureSettingsModel()
    private let call: IPCCall
    private let applyToUI: @MainActor (QuickCaptureSettingKey, QuickCaptureSettingValue) -> Void
    private let showToast: @MainActor (String) -> Void
    private let queue: DispatchQueue

    init(
        call: @escaping IPCCall,
        applyToUI: @escaping @MainActor (QuickCaptureSettingKey, QuickCaptureSettingValue) -> Void,
        showToast: @escaping @MainActor (String) -> Void,
        queue: DispatchQueue = DispatchQueue(label: "krab.quickCaptureSettingsIO", qos: .userInitiated)
    ) {
        self.call = call
        self.applyToUI = applyToUI
        self.showToast = showToast
        self.queue = queue
    }

    /// Подтверждённое backend'ом значение ключа (nil — ещё не известно). Для тестов и диагностики.
    func confirmedValue(_ key: QuickCaptureSettingKey) -> QuickCaptureSettingValue? {
        model.confirmed[key]
    }

    /// Записывает ключ. `onSuccess` — побочный эффект, допустимый только после подтверждённой записи.
    func write(_ key: QuickCaptureSettingKey, _ value: QuickCaptureSettingValue,
               onSuccess: (@MainActor () -> Void)? = nil) {
        let ticket = model.beginWrite(key, value: value)
        let call = self.call
        queue.async { [weak self] in
            var saved = false
            do {
                _ = try call("set_settings", [ticket.key.rawValue: ticket.value.wireValue])
                saved = true
            } catch {
                // Только тип ошибки: описание IPC-ошибки в лог не пишем.
                NSLog("[Agent] set_settings(quick_capture) failed (%@)", String(describing: type(of: error)))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.finishWrite(ticket, saved: saved, onSuccess: onSuccess)
            }
        }
    }

    /// Читает `get_settings` и применяет значения только к ключам, по которым ответ не устарел.
    /// Недоступный backend — ничего не меняем (контролы нельзя сверить, откат делает `finishWrite`).
    func refresh() {
        let ticket = model.beginRead()
        let call = self.call
        queue.async { [weak self] in
            guard let response = try? call("get_settings", [:]),
                  let result = response["result"] as? [String: Any] else { return }
            var parsed: [QuickCaptureSettingKey: QuickCaptureSettingValue] = [:]
            for key in QuickCaptureSettingKey.allCases {
                if let value = QuickCaptureSettingValue.parse(key, from: result[key.rawValue]) {
                    parsed[key] = value
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyRead(parsed, ticket: ticket)
            }
        }
    }

    private func finishWrite(_ ticket: QuickCaptureSettingsModel.WriteTicket, saved: Bool,
                             onSuccess: (@MainActor () -> Void)?) {
        switch model.finishWrite(ticket, saved: saved) {
        case .committed:
            onSuccess?()
        case .supersededFailure:
            showToast(Self.failureMessage)
        case .latestFailure(let restoreTo):
            if let restoreTo {
                showToast(Self.failureRestoredMessage)
                applyToUI(ticket.key, restoreTo)
            } else {
                showToast(Self.failureMessage)
            }
            // Исход мог быть неопределённым (таймаут при реально применённой записи): сверяемся с backend'ом.
            refresh()
        }
    }

    private func applyRead(_ parsed: [QuickCaptureSettingKey: QuickCaptureSettingValue],
                           ticket: QuickCaptureSettingsModel.ReadTicket) {
        for key in QuickCaptureSettingKey.allCases {
            guard let value = parsed[key] else { continue }
            if model.acceptRead(key, value: value, ticket: ticket) {
                applyToUI(key, value)
            }
        }
    }
}
