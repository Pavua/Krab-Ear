import AppKit

extension HistoryPanelController {
    /// Подписки живут вместе с контроллером, в том числе пока окно закрыто:
    /// действие из тоста должно снова открыть настройки.
    func observeSettingsFocus() {
        stopObservingSettingsFocus()
        let generation = UUID()
        settingsFocusGeneration = generation
        for (name, isHFToken) in [(Notification.Name.focusHFTokenSetting, true), (.focusHotkeyTab, false)] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.settingsFocusGeneration == generation else { return }
                    self.revealSettingsControl(hfToken: isHFToken)
                }
            }
            settingsFocusObservers.append(observer)
        }
    }

    /// Инвалидируем и уже поставленную в очередь доставку, а не только новые post.
    func stopObservingSettingsFocus() {
        settingsFocusGeneration = nil
        for observer in settingsFocusObservers { NotificationCenter.default.removeObserver(observer) }
        settingsFocusObservers.removeAll()
    }

    private func revealSettingsControl(hfToken: Bool) {
        showPanel()
        selectPanelTab(.settings)
        settingsTabView.select(hfToken ? .developer : .dictation)
        let sectionIDs = hfToken ? ["all_settings_table", "cd_all_settings_table"]
            : ["dictation_hotkeys", "cd_hotkeys"]
        // Скрытое содержимое NSStackView может быть отсоединено: цепочка
        // control.superview до раскрытия не обязана доходить до секции.
        guard let section = activeSettingsStack.arrangedSubviews
            .compactMap({ $0 as? CollapsibleSectionView })
            .first(where: { sectionIDs.contains($0.sectionId) }) else { return }
        section.setExpanded(true, animated: false)
        settingsTabView.layoutSubtreeIfNeeded()
        let control: NSView = hfToken ? hfTokenField : hotkeySelector
        control.scrollToVisible(control.bounds)
        window?.makeFirstResponder(control)
    }

    /// Пустой редактор для НОВОГО токена: REDACTED и текущий секрет в поле не попадают.
    /// Один и тот же контрол переносится в активный вариант «Всех настроек».
    func buildHFTokenEditor() -> NSView {
        hfTokenField.placeholderString = "Новый токен Hugging Face"
        hfTokenField.setAccessibilityLabel("Токен Hugging Face")
        hfTokenField.identifier = NSUserInterfaceItemIdentifier("hf_token")
        hfTokenField.target = self
        hfTokenField.action = #selector(onHFTokenCommitted(_:))
        hfTokenSaveButton.target = self
        hfTokenSaveButton.action = #selector(onHFTokenCommitted(_:))
        let row = NSStackView(views: [hfTokenField, hfTokenSaveButton])
        row.orientation = .horizontal
        row.spacing = KrabEarTheme.Metrics.standard
        hfTokenField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hfTokenStatusLabel.font = KrabEarTheme.Typography.caption
        let editor = NSStackView(views: [row, hfTokenStatusLabel])
        editor.orientation = .vertical
        editor.alignment = .leading
        editor.spacing = KrabEarTheme.Metrics.tight
        row.widthAnchor.constraint(equalTo: editor.widthAnchor).isActive = true
        return editor
    }

    @objc func onHFTokenCommitted(_ sender: Any?) {
        guard !hfTokenSavePending else { return }
        let token = hfTokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token != "REDACTED" else {
            hfTokenStatusLabel.stringValue = "Введите новый токен Hugging Face"
            return
        }
        let submittedDraft = hfTokenField.stringValue
        hfTokenSavePending = true
        hfTokenSaveButton.isEnabled = false
        hfTokenStatusLabel.stringValue = "Сохраняю токен…"
        applySettingsPatchConfirmed(["hf_token": token]) { [weak self] saved in
            guard let self else { return }
            self.hfTokenSavePending = false
            self.hfTokenSaveButton.isEnabled = true
            // false включает неизвестный исход (запись прошла, но свежий read-back
            // не получен), поэтому не утверждаем, что токен остался несохранённым.
            guard saved else {
                self.hfTokenStatusLabel.stringValue = "Бэкенд не подтвердил сохранение токена"
                return
            }
            // Запоздалое подтверждение не стирает следующий черновик и явно
            // относится к предыдущему вводу, если владелец уже начал новый.
            if self.hfTokenField.stringValue == submittedDraft {
                self.hfTokenField.stringValue = ""
                self.hfTokenStatusLabel.stringValue = "Токен Hugging Face сохранён"
            } else {
                self.hfTokenStatusLabel.stringValue = "Предыдущий токен сохранён; новый ввод ещё не сохранён"
            }
        }
    }
}
