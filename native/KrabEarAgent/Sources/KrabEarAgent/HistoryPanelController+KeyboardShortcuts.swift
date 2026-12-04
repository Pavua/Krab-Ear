/*
 HistoryPanelController+KeyboardShortcuts.swift

 Глобальные keyboard shortcuts для главного окна (когда оно key window).
 Setup через NSEvent.addLocalMonitorForEvents — monitor освобождается в
 windowWillClose/deinit (см. HistoryPanelController.swift cleanup на line 468).

 Список shortcuts — синхронизировать с buildKeyboardShortcutsHelpText().
 Любое добавление новой клавиши: 2 места — switch case + help text + (опционально)
 readme в USER_MANUAL.md.

 Splited из HistoryPanelController.swift в этот extension чтобы уменьшить
 main file size (был 2534 строк → ~2440 после split).
*/

import AppKit

extension HistoryPanelController {

    /// Вызывается из applyVisualTheme. Устанавливает global key event monitor
    /// который перехватывает Cmd+1/2/3/4/F/R/D/E/I/?, Esc когда window —
    /// key window. Возвращает `nil` чтобы consume event и не пропустить дальше.
    /// ⌃⌘S: показать/свернуть боковую панель прежнего вида. `true` — сочетание обработано.
    /// При новом каркасе боковой панели в окне нет: сочетание не перехватываем.
    func handleSidebarShortcut() -> Bool {
        guard !isGlassFocusShellInstalled else { return false }
        panelShell.toggleSidebarMode()
        return true
    }

    func setupKeyboardShortcuts() {
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window?.isKeyWindow == true else { return event }

            // Ctrl+⌘S — показать/свернуть боковую панель (стандартное сочетание macOS).
            if event.modifierFlags.contains([.command, .control]),
               event.charactersIgnoringModifiers?.lowercased() == "s" {
                return self.handleSidebarShortcut() ? nil : event
            }

            if event.modifierFlags.contains(.command) {
                // ⌘1…⌘8: цифра = позиция раздела в PanelTab.ordered (боковая панель).
                if let tab = PanelTab.forShortcutDigit(event.charactersIgnoringModifiers) {
                    self.selectPanelTab(tab)
                    return nil
                }
                switch event.charactersIgnoringModifiers {
                case "f":
                    self.selectPanelTab(.history)
                    self.window?.makeFirstResponder(self.searchField)
                    return nil
                case "r":
                    self.loadInitial()
                    return nil
                case "d":
                    self.onDiagnostics()
                    return nil
                case "e":
                    self.onExportSrt()
                    return nil
                case "m":
                    // ⌘M упомянут в keyboardShortcutsHelpText() как "Экспорт Markdown"
                    // но handler был отсутствовал на main — discrepancy fixed в этом PR.
                    self.onExportHistory()
                    return nil
                case "i":
                    self.onStorageInfo()
                    return nil
                case "/", "?":
                    self.showKeyboardShortcutsHelp()
                    return nil
                default:
                    break
                }
            }

            // Escape — закрыть панель
            if event.keyCode == Keycode.escape.rawValue {
                self.cancelMigrationEventWatch()
                self.invalidateDictationStateRequests()
                self.window?.orderOut(nil)
                return nil
            }

            return event
        }
    }

    /// Показывает NSAlert с списком всех доступных shortcuts.
    /// Также exposed для testing через `keyboardShortcutsHelpText()` pure helper.
    @MainActor
    func showKeyboardShortcutsHelp() {
        let alert = NSAlert()
        alert.messageText = "Горячие клавиши"
        alert.informativeText = HistoryPanelController.keyboardShortcutsHelpText(
            glassFocusShellInstalled: isGlassFocusShellInstalled)
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        presentAlertSheet(alert, for: self.window) { _ in }
    }

    /// Pure helper — список shortcuts как текст для alert / docs / тестов.
    /// `nonisolated static` — тестируется без instance.
    /// При новом каркасе боковой панели нет (см. `handleSidebarShortcut`), и ⌃⌘S не перечисляется.
    nonisolated static func keyboardShortcutsHelpText(glassFocusShellInstalled: Bool = false) -> String {
        let common = """
        ⌘1  Диктовка
        ⌘2  Live перевод
        ⌘3  История
        ⌘4  Разговор с AI
        ⌘5  Автозвонки
        ⌘6  Диагностика
        ⌘7  Архив
        ⌘8  Настройки
        ⌘F  Поиск
        ⌘R  Обновить
        ⌘D  Диагностика
        ⌘E  Экспорт SRT
        ⌘M  Экспорт Markdown
        ⌘I  Хранилище
        Esc  Закрыть
        ⌘/  Эта справка
        """
        return glassFocusShellInstalled ? common : common + "\nCtrl+⌘S  Боковая панель"
    }
}
