// main+Bookmarks.swift — Recording bookmarks hotkey (Cmd+Shift+B)
// Регистрирует глобальный NSEvent-монитор.
// При нажатии Cmd+Shift+B во время активной записи создаёт закладку через IPC.

import AppKit
import Foundation

extension AgentAppDelegate {

    // MARK: - Hotkey registration

    /// Регистрирует глобальный монитор клавиатуры для Cmd+Shift+B.
    func startBookmarkHotkeyMonitor() {
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            // keyCode 11 = 'b'; проверяем Cmd+Shift модификаторы
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard event.keyCode == 11,
                  mods == [.command, .shift] else { return }
            DispatchQueue.main.async {
                self.handleBookmarkHotkey()
            }
        }
    }

    // MARK: - Hotkey handler

    @MainActor
    func handleBookmarkHotkey() {
        guard isRecording else {
            logger.info("Bookmark hotkey нажат вне записи — игнорируем")
            return
        }
        createBookmarkDuringRecording()
    }

    // MARK: - Bookmark creation

    func createBookmarkDuringRecording() {
        // Offload both IPC calls off the main thread to prevent >2s AppHang
        // (AGENT-3 pattern: sync callWithRecovery on main thread blocks runloop).
        // Wave 188 fix: mirror the Task.detached pattern from main+HotkeyRecording.swift.
        let ipc = self.ipcClient
        let log = self.logger
        // K7/BM-03: поколение записи фиксируем в момент нажатия (на MainActor), а не
        // после отложенного get_recording_state — иначе закладка могла уйти в запись B.
        let pressedToken = self.activeGenerationToken
        Task.detached { [weak self] in
            let outcome = await AgentAppDelegate.performBookmarkCreation(
                ipc: ipc, pressedGenerationToken: pressedToken
            )
            switch outcome {
            case .created(let offsetSec, let sessionId):
                log.info("Закладка создана в \(offsetSec)s (session: \(sessionId))")
                if let self = self {
                    await MainActor.run {
                        let offsetFormatted = AgentAppDelegate.formatOffsetSec(offsetSec)
                        self.showTemporaryBookmarkMessage(offsetFormatted)
                    }
                }
            case .notRecording:
                log.warn("Закладка не создана: запись уже остановлена")
                await self?.showBookmarkRefusal("📌 нет записи")
            case .generationChanged:
                log.warn("Закладка не создана: запись сменилась после нажатия")
                await self?.showBookmarkRefusal("📌 запись сменилась")
            case .invalidState(let reason):
                log.warn("Закладка не создана: некорректное состояние записи (\(reason))")
            case .failed(let reason):
                log.warn("Закладка не создана: \(reason)")
            }
        }
    }

    /// Исход попытки создать закладку.
    enum BookmarkCreationOutcome: Equatable, Sendable {
        case created(offsetSec: Double, sessionId: String)
        /// На момент ответа backend запись уже не идёт — «__live__»-закладку не создаём.
        case notRecording
        /// generation_token ответа не совпал с захваченным при нажатии.
        case generationChanged
        /// Ответ get_recording_state неполный/некорректный.
        case invalidState(String)
        /// Ошибка IPC или отказ backend.
        case failed(String)
    }

    /// Решение по привязке закладки (чистая логика, без IPC).
    enum BookmarkAnchor: Equatable, Sendable {
        case anchor(sessionId: String, offsetSec: Double)
        case refuse(BookmarkCreationOutcome)
    }

    /// Разбирает ответ `get_recording_state` и сверяет его с поколением, захваченным
    /// при нажатии хоткея. Поля — буква-в-букву по `handle_get_recording_state`
    /// (recording_core_service.py): is_recording, generation_token, session_id, elapsed_sec.
    /// Токен при нажатии неизвестен (nil) — тогда сверить нечего, достаточно is_recording.
    nonisolated static func resolveBookmarkAnchor(
        state: [String: Any],
        pressedGenerationToken: String?
    ) -> BookmarkAnchor {
        let result = (state["result"] as? [String: Any]) ?? state
        // Отсутствие флага — fail-closed: backend всегда его отдаёт.
        guard let isRecording = result["is_recording"] as? Bool else {
            return .refuse(.invalidState("нет is_recording"))
        }
        guard isRecording else { return .refuse(.notRecording) }
        if let pressed = pressedGenerationToken, !pressed.isEmpty {
            let current = result["generation_token"] as? String
            guard current == pressed else { return .refuse(.generationChanged) }
        }
        // «__live__» от самого backend при идущей записи — штатный плейсхолдер;
        // отсутствие session_id — нет: подставлять его самим нельзя.
        guard let sessionId = result["session_id"] as? String, !sessionId.isEmpty else {
            return .refuse(.invalidState("нет session_id"))
        }
        guard let offsetSec = result["elapsed_sec"] as? Double,
              offsetSec.isFinite, offsetSec >= 0 else {
            return .refuse(.invalidState("нет elapsed_sec"))
        }
        return .anchor(sessionId: sessionId, offsetSec: offsetSec)
    }

    /// Оба IPC-вызова закладки (get_recording_state → add_bookmark) вне main-потока.
    nonisolated static func performBookmarkCreation(
        ipc: IPCClient,
        pressedGenerationToken: String?
    ) async -> BookmarkCreationOutcome {
        // 1. Текущее состояние записи (session_id + elapsed_sec + generation_token)
        guard let stateData = try? await ipc.callAsync(method: "get_recording_state", params: [:]) else {
            return .failed("не удалось получить состояние записи")
        }
        let sessionId: String
        let offsetSec: Double
        switch resolveBookmarkAnchor(state: stateData, pressedGenerationToken: pressedGenerationToken) {
        case .refuse(let outcome):
            return outcome
        case .anchor(let sid, let off):
            sessionId = sid
            offsetSec = off
        }

        // 2. Создаём закладку
        let bookmarkParams: [String: Any] = [
            "session_id": sessionId,
            "offset_sec": offsetSec,
            "note": "",
        ]
        guard let bookmarkResponse = try? await ipc.callAsync(method: "add_bookmark", params: bookmarkParams) else {
            return .failed("ошибка создания закладки")
        }
        // Бэкенд отвечает {"ok": false, "reason": ...} при privacy/лимите — это НЕ успех:
        // без проверки «📌» показывался бы, хотя закладка не создана.
        if case .refused(let reason) = classifyBookmarkResponse(bookmarkResponse) {
            return .failed("отклонена бэкендом: \(reason)")
        }
        return .created(offsetSec: offsetSec, sessionId: sessionId)
    }

    // MARK: - Helpers

    /// Исход ответа `add_bookmark`.
    enum BookmarkResponse: Equatable, Sendable {
        case success
        case refused(String)
    }

    /// Разбирает ответ `add_bookmark` (плоский или в конверте `result`).
    /// Успех — только непустой `bookmark` и `ok != false`; всё остальное — отказ с причиной.
    nonisolated static func classifyBookmarkResponse(_ response: Any?) -> BookmarkResponse {
        guard let envelope = response as? [String: Any] else {
            return .refused("invalid_response")
        }
        let payload = (envelope["result"] as? [String: Any]) ?? envelope
        if let ok = payload["ok"] as? Bool, ok == false {
            return .refused((payload["reason"] as? String) ?? "refused")
        }
        if let bookmark = payload["bookmark"] as? [String: Any], !bookmark.isEmpty {
            return .success
        }
        return .refused((payload["reason"] as? String) ?? "invalid_response")
    }

    /// Форматирует секунды как "M:SS" или "H:MM:SS".
    static func formatOffsetSec(_ sec: Double) -> String {
        let total = Int(sec)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Temporary status message

    /// Длительность показа «📌 M:SS» в menu bar.
    static let bookmarkMessageDuration: TimeInterval = 2.0

    @MainActor
    func showTemporaryBookmarkMessage(_ offsetFormatted: String) {
        let message = "📌 \(offsetFormatted)"
        // Токен владения (TemporaryStatusTitle.swift): без «оригинала» — по таймеру
        // заголовок пересобирается из актуального состояния.
        if !showTemporaryStatusTitle(message, duration: Self.bookmarkMessageDuration) {
            logger.info("Закладка: \(message)")
        }
    }

    /// Честный отказ в menu bar (закладка не создана, запись сменилась/остановлена).
    @MainActor
    func showBookmarkRefusal(_ message: String) {
        if !showTemporaryStatusTitle(message, duration: Self.bookmarkMessageDuration) {
            logger.info("Закладка: \(message)")
        }
    }
}
