/*
 Онбординг Krab Ear по критичным системным правам и автозапуску.

 Связи модуля:
 1) AutostartManaging: включает/отключает launchd автозапуск; тесты используют spy.
 2) AgentSettings: сохраняет факт завершения онбординга.
*/

import AppKit
import Foundation

/// Пошаговый onboarding по правам и автозапуску.
@MainActor
final class PermissionWizard {
    func runIfNeeded(
        settings: AgentSettings,
        persistSettings: ([String: Any]) -> Void,
        launchAgentManager: any AutostartManaging
    ) -> AgentSettings {
        guard !settings.onboardingCompleted else {
            return settings
        }

        var updated = settings

        showPermissionsStep(
            title: "Krab Ear: доступ к микрофону",
            body: "Разрешите доступ к микрофону для записи и транскрибации.",
            openURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )

        showPermissionsStep(
            title: "Krab Ear: Accessibility",
            body: "Разрешите Accessibility для горячей клавиши и вставки текста.",
            openURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )

        showPermissionsStep(
            title: "Krab Ear: Input Monitoring",
            body: "Разрешите Input Monitoring для обработки глобального hotkey.",
            openURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        )

        showDiagnosticsStep()

        let autostartAlert = NSAlert()
        autostartAlert.messageText = "Включить автозапуск Krab Ear после входа в систему?"
        autostartAlert.informativeText = "Можно изменить позже в настройках агента."
        autostartAlert.addButton(withTitle: "Включить")
        autostartAlert.addButton(withTitle: "Пока нет")

        let response = autostartAlert.runModal()
        let shouldEnableAutostart = response == .alertFirstButtonReturn
        let applied = launchAgentManager.setAutostart(enabled: shouldEnableAutostart)
        // Ложный успех: раньше в настройки писалось желаемое значение, даже если launchd/запись
        // plist провалились, — меню и настройки показывали «включено» без автозапуска.
        updated.autoStartEnabled = Self.settledAutostart(
            requested: shouldEnableAutostart, applied: applied,
            actual: launchAgentManager.isAutostartEnabled())
        if !applied {
            showAutostartFailure(requested: shouldEnableAutostart, nowEnabled: updated.autoStartEnabled)
        }
        updated.onboardingCompleted = true
        persistSettings(updated.toPayload())
        return updated
    }

    /// Единый путь «применить выбор автозапуска и сохранить настройку» для QuickStart:
    /// флаг `auto_start_enabled` пишется ТОЛЬКО как подтверждённый результат либо фактическое
    /// состояние, а провал сообщается владельцу. Без окон — тестируется spy-менеджером.
    /// Возвращает итоговое (сохранённое) значение.
    @discardableResult
    static func applyAutostartChoice(
        requested: Bool,
        launchAgentManager: any AutostartManaging,
        persist: (Bool) -> Void,
        onFailed: (_ requested: Bool, _ nowEnabled: Bool) -> Void
    ) -> Bool {
        let applied = launchAgentManager.setAutostart(enabled: requested)
        let settled = settledAutostart(
            requested: requested, applied: applied, actual: launchAgentManager.isAutostartEnabled())
        persist(settled)
        if !applied { onFailed(requested, settled) }
        return settled
    }

    /// Итоговое значение флага: желаемое только при подтверждённом результате, иначе — ФАКТИЧЕСКОЕ
    /// состояние автозапуска (например, прежний рабочий plist при повторном онбординге).
    nonisolated static func settledAutostart(
        requested: Bool, applied: Bool, actual: @autoclosure () -> Bool
    ) -> Bool {
        applied ? requested : actual()
    }

    /// Текст честно описывает факт (`nowEnabled`), а не намерение.
    nonisolated static func autostartFailureText(requested: Bool, nowEnabled: Bool) -> (title: String, body: String) {
        switch (requested, nowEnabled) {
        case (true, false):
            return ("Автозапуск не включён",
                    "Не удалось записать или загрузить launchd-агент. Автозапуск выключен; повторите позже в настройках агента.")
        case (true, true):
            return ("Автозапуск не обновлён",
                    "Не удалось обновить launchd-агент; прежний автозапуск остаётся включённым. Повторите позже в настройках агента.")
        case (false, true):
            return ("Автозапуск не выключен",
                    "Не удалось удалить launchd-агент. Автозапуск остаётся включённым; повторите позже в настройках агента.")
        case (false, false):
            return ("Автозапуск выключен не полностью",
                    "Основной launchd-агент удалён, но старый (com.krabear.agent) удалить не удалось. Повторите позже в настройках агента.")
        }
    }

    private func showAutostartFailure(requested: Bool, nowEnabled: Bool) {
        let text = Self.autostartFailureText(requested: requested, nowEnabled: nowEnabled)
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.body
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    private func showPermissionsStep(title: String, body: String, openURL: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: "Открыть настройки")
        alert.addButton(withTitle: "Пропустить")

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else {
            return
        }

        if let url = URL(string: openURL) {
            NSWorkspace.shared.open(url)
        }
    }

    private func showDiagnosticsStep() {
        let alert = NSAlert()
        alert.messageText = "Проверка готовности (Onboarding 2.0)"
        alert.informativeText = """
        Нажмите тест-кнопку:
        • Проверить микрофон — откроет раздел Privacy > Microphone.
        • Проверить вставку — откроет Privacy > Accessibility.
        После проверки закройте окно и продолжите.
        """
        alert.addButton(withTitle: "Проверить микрофон")
        alert.addButton(withTitle: "Проверить вставку")
        alert.addButton(withTitle: "Продолжить")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            showDiagnosticsStep()
            return
        }
        if response == .alertSecondButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            showDiagnosticsStep()
        }
    }

    // MARK: - Тест-хук

    /// Применить финальные мутации настроек без показа UI-диалогов.
    /// Используется только из тестового таргета.
    @MainActor
    func applyCompletionState(
        to settings: AgentSettings,
        autostart: Bool,
        persistSettings: ([String: Any]) -> Void,
        launchAgentManager: any AutostartManaging
    ) -> AgentSettings {
        var updated = settings
        let applied = launchAgentManager.setAutostart(enabled: autostart)
        updated.autoStartEnabled = Self.settledAutostart(
            requested: autostart, applied: applied, actual: launchAgentManager.isAutostartEnabled())
        updated.onboardingCompleted = true
        persistSettings(updated.toPayload())
        return updated
    }
}
