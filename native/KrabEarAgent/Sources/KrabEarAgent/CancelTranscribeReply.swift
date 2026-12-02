import Foundation

/*
 Разбор ответа `cancel_transcribe_job`. Чистый тип без UI и IPC.

 Backend отвечает конвертом `ok: true` с `result: {"cancelled": Bool}` — отказ в отмене
 (задача уже завершена или неизвестна backend) ошибкой транспорта не становится, поэтому
 без чтения `cancelled` отмена выглядела бы принятой.
*/

enum CancelTranscribeReply: Equatable {
    /// `cancelled: true` — backend поставил флаг отмены.
    case accepted
    /// `cancelled: false` — задача уже завершена или неизвестна backend.
    case refused
    /// Поля `cancelled` в ответе нет: исход неизвестен.
    case unknown

    static func decode(_ response: [String: Any]?) -> CancelTranscribeReply {
        guard let result = response?["result"] as? [String: Any],
              let cancelled = result["cancelled"] as? Bool else { return .unknown }
        return cancelled ? .accepted : .refused
    }

    /// Причина для пользователя; `nil` — отмена подтверждена.
    var unconfirmedDetail: String? {
        switch self {
        case .accepted: return nil
        case .refused: return "задача уже завершена или неизвестна backend"
        case .unknown: return "ответ backend не содержит подтверждения"
        }
    }

    static func unconfirmedText(detail: String) -> String {
        "Отмена задачи на backend не подтверждена: \(detail)"
    }

    /// Строка статуса импорта, пока отмена не подтверждена.
    static let unconfirmedStatusText = "Импорт: отмена не подтверждена — задача может выполниться до конца"
    /// Строка статуса, когда запрос отмены не дошёл или backend ответил ошибкой.
    static let failedStatusText = "Импорт: не удалось отменить задачу на backend — она завершится сама"
}
