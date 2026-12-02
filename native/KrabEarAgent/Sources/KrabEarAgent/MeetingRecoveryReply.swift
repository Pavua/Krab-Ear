/*
 MeetingRecoveryReply — разбор признаков незавершённого отката встречи в ответах backend.

 Если старт встречи сорвался и компенсацию подтвердить не удалось, backend держит
 сессию только как «ручку» для повтора: транскрипт не идёт, а снимок всё равно
 несёт `active: true` (чтобы осталась кнопка остановки). Контракт —
 docs/IPC_API_REFERENCE.md, `get_meeting_live_state` / `meeting_stop`.
 Чистая логика без UI и IPC.
*/

import Foundation

enum MeetingRecoveryReply {
    static let pendingErrorCode = "meeting_recovery_pending"

    /// Снимок `get_meeting_live_state`: встреча не запущена, ждёт завершения отката.
    static func isStartRecoveryPending(_ state: [String: Any]) -> Bool {
        (state["active"] as? Bool) == true && (state["recovery_pending"] as? Bool) == true
    }

    enum Stop: Equatable {
        /// Ответ не про восстановление — действует обычная обработка остановки.
        case unrelated
        /// `ok: false`: откат всё ещё не завершён, финализации не будет.
        case stillPending
        /// Откат повышения диктовки выполнен: встречи не было, отчёта не будет.
        case rolledBack
    }

    /// Разбор `result` ответа `meeting_stop` (конверт IPC при этом `ok: true`).
    static func stop(_ result: [String: Any]?) -> Stop {
        guard let result else { return .unrelated }
        if (result["ok"] as? Bool) == false,
           (result["error"] as? String) == pendingErrorCode {
            return .stillPending
        }
        if (result["ok"] as? Bool) == true,
           (result["recovered"] as? String) == "owner_rollback" {
            return .rolledBack
        }
        return .unrelated
    }
}
