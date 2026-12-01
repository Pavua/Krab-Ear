/*
 ErrorActionHandler — декодирует krab_error SSE-события, вызывает ToastPresenting,
 диспатчит actionable tap в backend через IPC.

 Связи модуля:
 1) main+Errors.swift: создаёт экземпляр и хранит через associated object.
 2) Task 11 ErrorToastPresenter: реализует ToastPresenting → показывает UI.
 3) Task 13: SSE подписка wire.
 4) IPCClient: handle_error_action + side_effect dispatch.
*/

import Foundation
import AppKit
import os

// MARK: - KrabErrorPayload

/// Wire format matching backend KrabError.model_dump(mode="json").
/// Field names match Python Pydantic model field names exactly.
struct KrabErrorPayload: Codable, Sendable {
    let severity: String
    let component: String
    let code: String
    let message_user: String
    let message_debug: String
    let timestamp: String
    let context: [String: AnyCodable]
    let actionable: Bool
    let action_id: String?

    init(
        severity: String,
        component: String,
        code: String,
        message_user: String,
        message_debug: String,
        timestamp: String,
        context: [String: AnyCodable] = [:],
        actionable: Bool = false,
        action_id: String? = nil
    ) {
        self.severity = severity
        self.component = component
        self.code = code
        self.message_user = message_user
        self.message_debug = message_debug
        self.timestamp = timestamp
        self.context = context
        self.actionable = actionable
        self.action_id = action_id
    }
}

// MARK: - AnyCodable

/// Decodes arbitrary JSON values from KrabError.context dict.
/// Supports Bool, Int, Double, String, Array, Dict, and null.
struct AnyCodable: Codable, Sendable {
    let value: any Sendable

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = NSNull(); return }
        if let v = try? c.decode(Bool.self) { value = v; return }
        if let v = try? c.decode(Int.self) { value = v; return }
        if let v = try? c.decode(Double.self) { value = v; return }
        if let v = try? c.decode(String.self) { value = v; return }
        if let v = try? c.decode([AnyCodable].self) {
            value = v.map { $0.value } as [any Sendable]
            return
        }
        if let v = try? c.decode([String: AnyCodable].self) {
            value = v.mapValues { $0.value } as [String: any Sendable]
            return
        }
        value = NSNull()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch value {
        case let v as Bool: try c.encode(v)
        case let v as Int: try c.encode(v)
        case let v as Double: try c.encode(v)
        case let v as String: try c.encode(v)
        case is NSNull: try c.encodeNil()
        default: try c.encodeNil()
        }
    }

    init(value: some Sendable) {
        self.value = value
    }
}

// MARK: - ToastPresenting

/// Protocol для презентации ошибок в UI. Реализуется в Task 11 (ErrorToastPresenter).
@MainActor
protocol ToastPresenting: AnyObject {
    func present(error: KrabErrorPayload)
}

// MARK: - NotificationCenter extensions

extension Notification.Name {
    /// Fired when backend returns side_effect = "swift_focus_hf_token".
    /// Слушатели (Settings panel) должны сфокусировать поле HF token.
    static let focusHFTokenSetting = Notification.Name("KrabEar.focusHFTokenSetting")

    /// Fired when backend returns side_effect = "swift_focus_hotkey_tab".
    /// Слушатели (Settings panel) должны открыть Hotkey tab.
    static let focusHotkeyTab = Notification.Name("KrabEar.focusHotkeyTab")
}

/// Успешный IPC-конверт сам по себе не подтверждает выполнение действия.
enum ErrorActionOutcome: Equatable {
    case executed(sideEffect: String?)
    case refused(reason: String?)
    case malformed

    static func parse(_ response: [String: Any]) -> ErrorActionOutcome {
        guard let result = response["result"] as? [String: Any],
              let executed = IPCWire.strictBool(result["executed"]) else { return .malformed }
        if executed {
            return .executed(sideEffect: result["side_effect"] as? String)
        }
        return .refused(reason: result["reason"] as? String)
    }
}

// MARK: - ErrorActionHandler

/// Получает krab_error SSE-события, делегирует показ toast-у и диспатчит
/// action taps обратно в backend.
///
/// - Thread model: `@MainActor`; IPC вызовы уходят на background через `callAsync`.
/// - Создаётся в `main+Errors.swift`, хранится через associated object.
@MainActor
final class ErrorActionHandler {
    private let logger = Logger(subsystem: "com.antigravity.krab-ear", category: "ErrorActionHandler")
    private let ipcClient: IPCClient
    private let toastPresenter: any ToastPresenting

    init(ipcClient: IPCClient, toastPresenter: any ToastPresenting) {
        self.ipcClient = ipcClient
        self.toastPresenter = toastPresenter
    }

    // MARK: - Event handling

    /// Вызывается при получении krab_error SSE-события.
    /// Логирует и делегирует показ toast presenter'у.
    func handleErrorEvent(_ payload: KrabErrorPayload) async {
        logger.info(
            "krab_error received: code=\(payload.code, privacy: .public) severity=\(payload.severity, privacy: .public)"
        )
        toastPresenter.present(error: payload)
    }

    // MARK: - Raw SSE data handling

    /// Декодирует JSON строку krab_error SSE события и вызывает handleErrorEvent.
    /// Вызывается из ErrorSSEBox (main+Errors.swift).
    func handleRawSSEData(_ jsonStr: String) {
        guard let data = jsonStr.data(using: .utf8) else { return }
        do {
            let payload = try JSONDecoder().decode(KrabErrorPayload.self, from: data)
            Task { @MainActor in
                await self.handleErrorEvent(payload)
            }
        } catch {
            logger.error("krab_error decode failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Action tap dispatch

    /// Вызывается когда пользователь нажал action button в toast.
    /// Отправляет `handle_error_action` в backend и обрабатывает side_effect.
    func handleActionTap(actionId: String) async {
        do {
            let response = try await ipcClient.callAsync(
                method: "handle_error_action",
                params: ["action_id": actionId],
                timeoutSec: IPCClient.quickTimeoutSec
            )
            logger.info("action \(actionId, privacy: .public) response received")
            Self.handleActionResponse(response, toastPresenter: toastPresenter)
        } catch {
            logger.error(
                "action \(actionId, privacy: .public) failed"
            )
            // Пользователь нажал кнопку и должен увидеть, что действие не сработало.
            toastPresenter.present(error: Self.actionFailurePayload(error))
        }
    }

    static func actionFailurePayload(_ error: Error) -> KrabErrorPayload {
        let reason = String(error.localizedDescription.prefix(140))
        return KrabErrorPayload(
            severity: "warn",
            component: "ui",
            code: "ui.error_action_failed",
            message_user: "Не удалось выполнить действие: \(reason)",
            message_debug: error.localizedDescription,
            timestamp: ISO8601DateFormatter().string(from: Date())
        )
    }

    /// Общая обработка ответа для кнопок тоста и «Диагностики».
    static func handleActionResponse(_ response: [String: Any], toastPresenter: (any ToastPresenting)?) {
        switch ErrorActionOutcome.parse(response) {
        case .executed(let sideEffect):
            handleSideEffect(sideEffect)
        case .refused(let reason):
            toastPresenter?.present(error: actionNotExecutedPayload(reason: reason))
        case .malformed:
            toastPresenter?.present(error: actionNotExecutedPayload(reason: "ответ backend непонятен"))
        }
    }

    private static func actionNotExecutedPayload(reason: String?) -> KrabErrorPayload {
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let userReason = trimmedReason.isEmpty ? "причина не указана" : String(trimmedReason.prefix(140))
        return KrabErrorPayload(
            severity: "warn",
            component: "ui",
            code: "ui.error_action_not_executed",
            message_user: "Действие не выполнено: \(userReason)",
            message_debug: "Действие backend не подтверждено",
            timestamp: ISO8601DateFormatter().string(from: Date())
        )
    }

    // MARK: - Side effect dispatch

    /// Вызывается только после строгого подтверждения `executed:true`.
    /// Постит соответствующий NotificationCenter event для Settings panel.
    private static func handleSideEffect(_ sideEffect: String?) {
        guard let sideEffect else { return }

        switch sideEffect {
        case "swift_focus_hf_token":
            NotificationCenter.default.post(name: .focusHFTokenSetting, object: nil)
        case "swift_focus_hotkey_tab":
            NotificationCenter.default.post(name: .focusHotkeyTab, object: nil)
        default:
            break
        }
    }
}
