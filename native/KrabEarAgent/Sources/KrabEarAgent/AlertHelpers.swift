/*
 AlertHelpers.swift
 Async-безопасные обёртки над NSAlert, исключающие блокирующий runModal()
 на главном потоке (→ AppHang, Sentry KRAB-EAR-AGENT-E).

 Правило: если есть window → beginSheetModal (неблокирующий).
          если window == nil → логируем и возвращаем nil/false (bail).
          runModal() без window создаёт отдельное modal run loop → NSApp hang.
*/

import AppKit
import Foundation

// MARK: - Шов показа sheet (тесты подменяют, прод — AppKit)

/// Кто показывает sheet. Прод — `AppKitAlertSheetPresenter` (`beginSheetModal`).
/// Тесты ставят тихую реализацию: sheet на скрытом окне заставляет AppKit
/// вывести окно на экран, и прогон тестов открывал окна перед владельцем.
/// `completion(nil)` — диалог не показан (как ветка «нет окна»).
@MainActor
protocol AlertSheetPresenting: AnyObject, Sendable {
    func presentAlert(_ alert: NSAlert, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void)
    func presentPanel(_ panel: NSSavePanel, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void)
    /// Своё окно (отчёт, шаг мастера) как sheet поверх `parent`.
    func presentWindowSheet(_ sheet: NSWindow, for parent: NSWindow,
                            completion: @escaping (NSApplication.ModalResponse?) -> Void)
}

@MainActor
final class AppKitAlertSheetPresenter: AlertSheetPresenting {
    func presentAlert(_ alert: NSAlert, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        alert.beginSheetModal(for: window) { completion($0) }
    }

    func presentPanel(_ panel: NSSavePanel, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        panel.beginSheetModal(for: window) { completion($0) }
    }

    func presentWindowSheet(_ sheet: NSWindow, for parent: NSWindow,
                            completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        parent.beginSheet(sheet) { completion($0) }
    }
}

@MainActor
enum AlertSheetPresentation {
    /// Текущий показчик. Менять только в тестах (и возвращать прежний).
    static var presenter: AlertSheetPresenting = AppKitAlertSheetPresenter()
}

// MARK: - Информационный алерт (без возвращаемого значения)

/// Показывает информационный алерт как sheet для `window`.
/// Если `window == nil` — тихо логирует сообщение вместо вызова runModal().
@MainActor
func showInfoSheet(window: NSWindow?, title: String, body: String) {
    guard let window else {
        // Без окна runModal() заблокирует main thread → AppHang.
        // Записываем в лог, не показываем модал.
        NSLog("[KrabEar] showInfoSheet bail (no window): %@ — %@", title, body)
        return
    }
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = body
    alert.addButton(withTitle: "OK")
    AlertSheetPresentation.presenter.presentAlert(alert, for: window) { _ in }
}

// MARK: - Input alert с текстовым полем

/// Async-версия диалога ввода с NSTextField.
/// Возвращает введённую строку или nil если пользователь нажал "Отмена" / окно недоступно.
@MainActor
func showInputSheet(
    window: NSWindow?,
    title: String,
    message: String,
    placeholder: String = "",
    confirmTitle: String = "OK",
    cancelTitle: String = "Отмена"
) async -> String? {
    guard let window else {
        NSLog("[KrabEar] showInputSheet bail (no window): %@", title)
        return nil
    }
    return await withCheckedContinuation { continuation in
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: cancelTitle)

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = placeholder
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        AlertSheetPresentation.presenter.presentAlert(alert, for: window) { response in
            if response == .alertFirstButtonReturn {
                continuation.resume(returning: field.stringValue)
            } else {
                continuation.resume(returning: nil)
            }
        }
    }
}

// MARK: - Универсальные completion-based sheet-обёртки (замена runModal())

/// Показывает уже сконфигурированный `NSAlert` (с любым набором кнопок и
/// accessoryView) как sheet и вызывает `completion` с ответом пользователя.
/// Прямая замена блокирующего `alert.runModal()`: на macOS Sequoia модальный
/// run loop без родительского окна вешает main thread (AppHang, KRAB-EAR-AGENT-E/H).
/// `window == nil` → лог + `completion(nil)` (bail, диалог не показывается).
@MainActor
func presentAlertSheet(
    _ alert: NSAlert,
    for window: NSWindow?,
    completion: @escaping (NSApplication.ModalResponse?) -> Void
) {
    guard let window else {
        NSLog("[KrabEar] presentAlertSheet bail (no window): %@", alert.messageText)
        completion(nil)
        return
    }
    AlertSheetPresentation.presenter.presentAlert(alert, for: window, completion: completion)
}

/// То же для `NSSavePanel` (и `NSOpenPanel`, который её наследует) — замена
/// блокирующего `panel.runModal()`. `.OK` приходит в `completion` как обычно.
@MainActor
func presentPanelSheet(
    _ panel: NSSavePanel,
    for window: NSWindow?,
    completion: @escaping (NSApplication.ModalResponse?) -> Void
) {
    guard let window else {
        NSLog("[KrabEar] presentPanelSheet bail (no window): %@", panel.title)
        completion(nil)
        return
    }
    AlertSheetPresentation.presenter.presentPanel(panel, for: window, completion: completion)
}
