/*
 Текстовые сниппеты — секция настроек.
 */

import AppKit
import Foundation

// MARK: - Помощники доступности для списков и форм настроек (карточка A3)

/// Метки VoiceOver и возврат фокуса для карточек настроек со списками
/// (сниппеты, вебхуки, расписание, словарь STT, семантический поиск).
@MainActor
enum SettingsA11y {
    /// Метка (и необязательная подсказка) контролу. Метки задаём явно: подпись строки
    /// настроек — отдельный `NSTextField`, к полю она не привязана.
    static func describe(_ view: NSView, label: String, help: String? = nil) {
        view.setAccessibilityLabel(label)
        if let help { view.setAccessibilityHelp(help) }
    }

    /// Обрезает пользовательский текст для метки: длинный триггер не растягивает фразу VoiceOver.
    nonisolated static func shortened(_ text: String, limit: Int = 40) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }

    /// Делает вьюху одним элементом VoiceOver с готовой фразой (без обхода вложенных лейблов).
    static func makeLeafElement(_ view: NSView, label: String, role: NSAccessibility.Role = .staticText) {
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(role)
        view.setAccessibilityLabel(label)
        view.setAccessibilityChildren([])
    }

    /// Озвучивает короткое сообщение VoiceOver (итог операции, которая не меняет фокус).
    static func announce(_ text: String) {
        guard !text.isEmpty else { return }
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }

    /// `true`, если клавиатурный фокус сейчас внутри одной из вьюх (в том числе в редакторе поля).
    static func focusIsInside(_ views: [NSView]) -> Bool {
        guard let window = views.compactMap({ $0.window }).first else { return false }
        var responder: NSResponder? = window.firstResponder
        // Редактор поля — отдельный NSText; его владелец — само поле.
        if let text = responder as? NSText, text.isFieldEditor, let owner = text.delegate as? NSView {
            responder = owner
        }
        guard let view = responder as? NSView else { return false }
        return views.contains { view === $0 || view.isDescendant(of: $0) }
    }

    /// Возвращает фокус на поле ввода, если перестройка списка убрала вьюху с фокусом
    /// (иначе VoiceOver и клавиатура «выпадают» на окно). Каретка — в конец текста, без выделения.
    @discardableResult
    static func restoreFocus(_ lost: Bool, to target: NSView?) -> Bool {
        guard lost, let target, let window = target.window else { return false }
        let accepted = window.makeFirstResponder(target)
        // Поле берёт фокус с выделением всего текста — следующий символ стёр бы его.
        // Каретку ставим в конец.
        if accepted, let field = target as? NSTextField, let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        }
        return accepted
    }
}

/// Тексты меток VoiceOver для строк списка сниппетов. Только триггер: текст подстановки
/// может содержать личные данные и в метку не попадает.
enum TextSnippetA11y {
    static func deleteLabel(trigger: String) -> String {
        let name = SettingsA11y.shortened(trigger)
        return name.isEmpty ? "Удалить сниппет" : "Удалить сниппет «\(name)»"
    }

    static func triggerLabel(trigger: String) -> String {
        let name = SettingsA11y.shortened(trigger)
        return name.isEmpty ? "Триггер сниппета" : "Триггер: \(name)"
    }
}

// MARK: - Associated-object ключи

private enum TextSnippetsAssocKeys {
    nonisolated(unsafe) static var enabledToggle: UInt8 = 0
    nonisolated(unsafe) static var cdEnabledToggle: UInt8 = 0
    nonisolated(unsafe) static var snippetsCard: UInt8 = 0
    nonisolated(unsafe) static var cdSnippetsCard: UInt8 = 0
    
    nonisolated(unsafe) static var addTriggerField: UInt8 = 0
    nonisolated(unsafe) static var addTextField: UInt8 = 0
    nonisolated(unsafe) static var cdAddTriggerField: UInt8 = 0
    nonisolated(unsafe) static var cdAddTextField: UInt8 = 0
}

// MARK: - HistoryPanelController+TextSnippets

extension HistoryPanelController {

    // MARK: - Gemini variant

    @MainActor
    func buildTextSnippetsSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "dictation_text_snippets",
            title: "Текстовые сниппеты",
            isExpanded: false,
            iconSymbol: "text.quote"
        )

        let card = ThemeCardView()

        // Тоггл «Включить текстовые сниппеты»
        let enabledToggle = NSButton(checkboxWithTitle: "", target: self, action: #selector(onTextSnippetsEnabledChanged))
        enabledToggle.state = AgentSettings.default.textSnippetsEnabled ? .on : .off
        // Заголовок чекбокса пустой: без явной метки VoiceOver читает безымянный флажок.
        SettingsA11y.describe(
            enabledToggle,
            label: "Включить текстовые сниппеты",
            help: "Триггеры для быстрой вставки заготовленных текстов."
        )
        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.enabledToggle, enabledToggle, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let enabledRow = makeSettingRow(
            label: "Включить текстовые сниппеты",
            description: "Триггеры для быстрой вставки заготовленных текстов. Скажите \"вставь <триггер>\".",
            control: enabledToggle
        )

        // Строка добавления
        let addTriggerField = NSTextField(frame: .zero)
        addTriggerField.placeholderString = "Триггер (напр. моя почта)"
        addTriggerField.font = KrabEarTheme.Typography.body
        addTriggerField.bezelStyle = .roundedBezel
        addTriggerField.isBordered = true
        addTriggerField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        SettingsA11y.describe(addTriggerField, label: "Триггер нового сниппета")
        // Return: из триггера — в поле текста, из текста — добавить сниппет.
        addTriggerField.target = self
        addTriggerField.action = #selector(onTextSnippetFieldReturn(_:))
        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.addTriggerField, addTriggerField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let addTextField = NSTextField(frame: .zero)
        addTextField.placeholderString = "Текст (напр. user@example.com)"
        addTextField.font = KrabEarTheme.Typography.body
        addTextField.bezelStyle = .roundedBezel
        addTextField.isBordered = true
        addTextField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        SettingsA11y.describe(addTextField, label: "Текст нового сниппета")
        addTextField.target = self
        addTextField.action = #selector(onTextSnippetFieldReturn(_:))
        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.addTextField, addTextField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let addButton = ThemePrimaryButton(title: "Добавить", target: self, action: #selector(onAddTextSnippet(_:)))
        SettingsA11y.describe(addButton, label: "Добавить сниппет")

        let addStack = NSStackView(views: [addTriggerField, addTextField, addButton])
        addStack.orientation = .horizontal
        addStack.spacing = KrabEarTheme.Metrics.tight
        addStack.alignment = .centerY

        let addRow = makeSettingRow(
            label: "Новый сниппет",
            control: addStack
        )

        // Карточка со списком
        let snipCard = ThemeCardView()
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = KrabEarTheme.Typography.caption
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        snipCard.contentStackView.addArrangedSubview(loadingLabel)

        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.snippetsCard, snipCard, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let listSubhead = makeSubhead("СУЩЕСТВУЮЩИЕ СНИППЕТЫ")

        card.contentStackView.addArrangedSubview(enabledRow)
        card.contentStackView.addArrangedSubview(sttVocabMakeSeparator())
        card.contentStackView.addArrangedSubview(addRow)

        section.contentStackView.addArrangedSubview(card)
        section.contentStackView.addArrangedSubview(listSubhead)
        section.contentStackView.addArrangedSubview(snipCard)

        fetchAndRebuildTextSnippetsList(isClaudeDesign: false)

        return section
    }

    // MARK: - Claude Design variant

    @MainActor
    func cdBuildTextSnippetsSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_text_snippets",
            title: "Текстовые сниппеты",
            isExpanded: false
        )

        let card = CDSettingsCardView()

        let enabledToggle = NSButton(checkboxWithTitle: "Включить", target: self, action: #selector(onTextSnippetsEnabledChangedCD))
        enabledToggle.state = AgentSettings.default.textSnippetsEnabled ? .on : .off
        enabledToggle.toolTip = "Триггеры для быстрой вставки заготовленных текстов. Скажите \"вставь <триггер>\"."
        SettingsA11y.describe(
            enabledToggle,
            label: "Включить текстовые сниппеты",
            help: "Триггеры для быстрой вставки заготовленных текстов."
        )
        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.cdEnabledToggle, enabledToggle, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let enabledRow = cdMakeRow(label: "Сниппеты", control: enabledToggle)

        // Добавление
        let addTriggerField = NSTextField(frame: .zero)
        addTriggerField.placeholderString = "Триггер…"
        addTriggerField.font = .systemFont(ofSize: 12, weight: .regular)
        addTriggerField.bezelStyle = .roundedBezel
        addTriggerField.isBordered = true
        addTriggerField.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        SettingsA11y.describe(addTriggerField, label: "Триггер нового сниппета")
        addTriggerField.target = self
        addTriggerField.action = #selector(onTextSnippetFieldReturn(_:))
        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTriggerField, addTriggerField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let addTextField = NSTextField(frame: .zero)
        addTextField.placeholderString = "Текст…"
        addTextField.font = .systemFont(ofSize: 12, weight: .regular)
        addTextField.bezelStyle = .roundedBezel
        addTextField.isBordered = true
        addTextField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        SettingsA11y.describe(addTextField, label: "Текст нового сниппета")
        addTextField.target = self
        addTextField.action = #selector(onTextSnippetFieldReturn(_:))
        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTextField, addTextField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let addButton = NSButton(title: "Добавить", target: self, action: #selector(onAddTextSnippetCD(_:)))
        addButton.bezelStyle = .rounded
        SettingsA11y.describe(addButton, label: "Добавить сниппет")

        let addStack = NSStackView(views: [addTriggerField, addTextField, addButton])
        addStack.orientation = .horizontal
        addStack.spacing = KrabEarTheme.Metrics.tight
        addStack.alignment = .centerY

        let addRow = cdMakeRow(label: "Добавить", control: addStack)

        let snipCard = CDSettingsCardView()
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = .systemFont(ofSize: 12, weight: .regular)
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        snipCard.contentStackView.addArrangedSubview(loadingLabel)

        objc_setAssociatedObject(self, &TextSnippetsAssocKeys.cdSnippetsCard, snipCard, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        card.contentStackView.addArrangedSubview(enabledRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(addRow)

        section.contentStackView.addArrangedSubview(card)
        section.contentStackView.addArrangedSubview(snipCard)

        fetchAndRebuildTextSnippetsList(isClaudeDesign: true)

        return section
    }

    // MARK: - Toggle Actions

    @objc func onTextSnippetsEnabledChanged() {
        guard !isSyncingSettings else { return }
        guard let toggle = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.enabledToggle) as? NSButton else { return }
        applySettingsPatch(["text_snippets_enabled": toggle.state == .on])
    }

    @objc func onTextSnippetsEnabledChangedCD() {
        guard !isSyncingSettings else { return }
        guard let toggle = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdEnabledToggle) as? NSButton else { return }
        applySettingsPatch(["text_snippets_enabled": toggle.state == .on])
    }

    @MainActor
    func syncTextSnippetsToggles(enabled: Bool) {
        if let t = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.enabledToggle) as? NSButton {
            t.state = enabled ? .on : .off
        }
        if let t = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdEnabledToggle) as? NSButton {
            t.state = enabled ? .on : .off
        }
    }

    // MARK: - Add/Remove Actions

    @objc func onAddTextSnippet(_ sender: NSButton) {
        guard let triggerField = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.addTriggerField) as? NSTextField,
              let textField = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.addTextField) as? NSTextField else { return }
        addSnippetIPC(trigger: triggerField.stringValue, text: textField.stringValue, isClaudeDesign: false)
    }

    @objc func onAddTextSnippetCD(_ sender: NSButton) {
        guard let triggerField = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTriggerField) as? NSTextField,
              let textField = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTextField) as? NSTextField else { return }
        addSnippetIPC(trigger: triggerField.stringValue, text: textField.stringValue, isClaudeDesign: true)
    }

    /// Поле добавления сниппета нужного варианта карточки (`trigger` — поле триггера, иначе поле текста).
    private func snippetAddField(trigger: Bool, isClaudeDesign: Bool) -> NSTextField? {
        switch (isClaudeDesign, trigger) {
        case (false, true): return objc_getAssociatedObject(self, &TextSnippetsAssocKeys.addTriggerField) as? NSTextField
        case (false, false): return objc_getAssociatedObject(self, &TextSnippetsAssocKeys.addTextField) as? NSTextField
        case (true, true): return objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTriggerField) as? NSTextField
        case (true, false): return objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTextField) as? NSTextField
        }
    }

    /// Return в поле добавления: из триггера фокус уходит в поле текста, из текста — добавление.
    /// Вариант карточки (Gemini/CD) определяется по тому, какому набору принадлежит поле.
    @objc func onTextSnippetFieldReturn(_ sender: NSTextField) {
        let isCD = sender === snippetAddField(trigger: true, isClaudeDesign: true)
            || sender === snippetAddField(trigger: false, isClaudeDesign: true)
        guard let triggerField = snippetAddField(trigger: true, isClaudeDesign: isCD),
              let textField = snippetAddField(trigger: false, isClaudeDesign: isCD) else { return }
        if sender === triggerField {
            sender.window?.makeFirstResponder(textField)
        } else {
            addSnippetIPC(trigger: triggerField.stringValue, text: textField.stringValue, isClaudeDesign: isCD)
        }
    }

    @objc func onRemoveTextSnippet(_ sender: NSButton) {
        guard let trigger = sender.identifier?.rawValue, !trigger.isEmpty else { return }
        removeSnippetIPC(trigger: trigger, isClaudeDesign: false)
    }

    @objc func onRemoveTextSnippetCD(_ sender: NSButton) {
        guard let trigger = sender.identifier?.rawValue, !trigger.isEmpty else { return }
        removeSnippetIPC(trigger: trigger, isClaudeDesign: true)
    }

    // MARK: - IPC

    private func addSnippetIPC(trigger: String, text: String, isClaudeDesign: Bool) {
        // SN-08: текст подстановки уходит как введён; обрезается только триггер.
        guard let input = TextSnippetInput.normalize(trigger: trigger, text: text) else { return }

        let io = settingsListIO
        let call = io.ipcCall(ipcClient)
        // SN-03: общая последовательная очередь — add/remove/list идут в порядке кликов.
        io.snippetsQueue.async { [weak self] in
            guard let self else { return }
            var saved = false
            do {
                _ = try call("add_text_snippet", ["trigger": input.trigger, "expansion": input.expansion])
                saved = true
            } catch {
                // KEM08-07: в лог — только тип ошибки; описание IPC-ошибки может
                // содержать триггер/текст сниппета (пользовательские данные).
                NSLog("[Agent] add_text_snippet failed (%@)", String(describing: type(of: error)))
            }
            DispatchQueue.main.async {
                guard saved else {
                    // KEM08-02: при неудаче поля НЕ очищаем — пользователь не теряет текст.
                    BackendToast.shared.show("Не удалось сохранить сниппет — текст оставлен в полях", duration: 4.0)
                    return
                }
                self.clearSnippetFields(
                    isClaudeDesign: isClaudeDesign,
                    submittedTrigger: trigger,
                    submittedText: text
                )
                self.refocusSnippetTriggerAfterAdd(isClaudeDesign: isClaudeDesign)
                self.fetchAndRebuildTextSnippetsList(isClaudeDesign: isClaudeDesign)
            }
        }
    }

    /// После добавления фокус остаётся в строке «Новый сниппет»: в поле текста (путь Return) или
    /// на кнопке «Добавить» (мышь; кнопка без Full Keyboard Access фокус не берёт) — возвращаем
    /// его на поле триггера, чтобы следующий сниппет вводился сразу. Только если ОБА поля
    /// реально очищены: пустота уже гарантирует, что черновик K5a (изменённый во время IPC)
    /// не затронут и не выделяется. Если фокус уже в триггере или пользователь ушёл за пределы
    /// строки добавления, фокус не трогаем. Каретка ставится без выделения (см. `restoreFocus`).
    @MainActor
    func refocusSnippetTriggerAfterAdd(isClaudeDesign: Bool) {
        guard let triggerField = snippetAddField(trigger: true, isClaudeDesign: isClaudeDesign),
              let textField = snippetAddField(trigger: false, isClaudeDesign: isClaudeDesign),
              let addRow = triggerField.superview,
              triggerField.stringValue.isEmpty, textField.stringValue.isEmpty,
              !SettingsA11y.focusIsInside([triggerField]) else { return }
        SettingsA11y.restoreFocus(SettingsA11y.focusIsInside([addRow]), to: triggerField)
    }

    /// Очищает поля добавления только после подтверждённой записи и только если
    /// пользователь не успел изменить их, пока шёл IPC (иначе стёрли бы новый черновик).
    @MainActor
    private func clearSnippetFields(isClaudeDesign: Bool, submittedTrigger: String, submittedText: String) {
        if isClaudeDesign {
            if let tf = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTriggerField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: tf.stringValue, submitted: submittedTrigger) { tf.stringValue = "" }
            if let tf = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdAddTextField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: tf.stringValue, submitted: submittedText) { tf.stringValue = "" }
        } else {
            if let tf = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.addTriggerField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: tf.stringValue, submitted: submittedTrigger) { tf.stringValue = "" }
            if let tf = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.addTextField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: tf.stringValue, submitted: submittedText) { tf.stringValue = "" }
        }
    }

    private func removeSnippetIPC(trigger: String, isClaudeDesign: Bool) {
        let io = settingsListIO
        let call = io.ipcCall(ipcClient)
        // SN-03: та же последовательная очередь, что и у add/list.
        io.snippetsQueue.async { [weak self] in
            guard let self else { return }
            var removed = true
            do {
                _ = try call("remove_text_snippet", ["trigger": trigger])
            } catch {
                removed = false
                // KEM08-07: тип ошибки, без описания (может содержать триггер).
                NSLog("[Agent] remove_text_snippet failed (%@)", String(describing: type(of: error)))
            }
            DispatchQueue.main.async {
                if !removed {
                    BackendToast.shared.show("Не удалось удалить сниппет", duration: 3.0)
                }
                self.fetchAndRebuildTextSnippetsList(isClaudeDesign: isClaudeDesign)
            }
        }
    }

    func fetchAndRebuildTextSnippetsList(isClaudeDesign: Bool) {
        let io = settingsListIO
        let call = io.ipcCall(ipcClient)
        // SN-04: токен поколения берётся в момент запроса; результат применяется, только если
        // позже не начался более новый запрос списка этого варианта карточки.
        let gate = io.snippetsGate(isClaudeDesign: isClaudeDesign)
        let token = gate.begin()
        io.snippetsQueue.async { [weak self] in
            guard let self else { return }

            // KEM08-06: ошибка чтения ≠ «нет сниппетов». Раньше catch давал [] и UI
            // показывал «Нет сниппетов» поверх живых данных; теперь список при
            // ошибке не трогаем (nil), а пользователю сообщаем о недоступности.
            var loaded: [[String: Any]]?
            do {
                let resp = try call("list_text_snippets", [:])
                if let result = resp["result"] as? [String: Any],
                   let list = result["snippets"] as? [[String: Any]] {
                    loaded = list
                }
            } catch {
                loaded = nil
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // SN-04: запоздалый ответ (и запоздалая ошибка) не перезаписывает свежий список.
                guard gate.isCurrent(token) else { return }
                guard let snippets = loaded else {
                    self.markSnippetsListUnavailableIfStillLoading(isClaudeDesign: isClaudeDesign)
                    BackendToast.shared.show("Не удалось загрузить список сниппетов", duration: 3.0)
                    return
                }
                if isClaudeDesign {
                    self.rebuildCDTextSnippetsList(snippets: snippets)
                } else {
                    self.rebuildGeminiTextSnippetsList(snippets: snippets)
                }
            }
        }
    }

    /// Если карточка ещё показывает только «Загрузка…» (первая загрузка не удалась) —
    /// заменяем её честной надписью; готовый список (с данными) не трогаем.
    @MainActor
    private func markSnippetsListUnavailableIfStillLoading(isClaudeDesign: Bool) {
        let obj = isClaudeDesign
            ? objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdSnippetsCard)
            : objc_getAssociatedObject(self, &TextSnippetsAssocKeys.snippetsCard)
        let stack = (obj as? ThemeCardView)?.contentStackView ?? (obj as? CDSettingsCardView)?.contentStackView
        guard let stack, stack.arrangedSubviews.count == 1,
              let label = stack.arrangedSubviews.first as? NSTextField,
              label.stringValue == "Загрузка…" else { return }
        label.stringValue = "Список сниппетов недоступен"
    }

    // MARK: - Rebuild Lists

    @MainActor
    private func rebuildGeminiTextSnippetsList(snippets: [[String: Any]]) {
        guard let card = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.snippetsCard) as? ThemeCardView else { return }

        // Строка с фокусом (кнопка «Удалить») исчезнет — фокус вернём на поле триггера.
        let focusLost = SettingsA11y.focusIsInside(card.contentStackView.arrangedSubviews)
        defer {
            SettingsA11y.restoreFocus(focusLost, to: snippetAddField(trigger: true, isClaudeDesign: false))
        }

        for v in card.contentStackView.arrangedSubviews {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        guard !snippets.isEmpty else {
            let unavailable = NSTextField(labelWithString: "Нет сниппетов")
            unavailable.font = KrabEarTheme.Typography.caption
            unavailable.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(unavailable)
            return
        }

        for snip in snippets {
            let trigger = snip["trigger"] as? String ?? ""
            let text = snip["expansion"] as? String ?? ""

            let triggerLabel = NSTextField(labelWithString: "[\(trigger)]")
            triggerLabel.font = KrabEarTheme.Typography.body
            triggerLabel.textColor = KrabEarTheme.Colors.textPrimary
            
            let textLabel = NSTextField(labelWithString: text)
            textLabel.font = KrabEarTheme.Typography.body
            textLabel.textColor = KrabEarTheme.Colors.textSecondary
            textLabel.lineBreakMode = .byTruncatingTail
            textLabel.maximumNumberOfLines = 1
            
            let delButton = ThemeSecondaryButton(title: "Удалить", target: self, action: #selector(onRemoveTextSnippet(_:)))
            delButton.identifier = NSUserInterfaceItemIdentifier(trigger)
            SettingsA11y.describe(delButton, label: TextSnippetA11y.deleteLabel(trigger: trigger))
            triggerLabel.setAccessibilityLabel(TextSnippetA11y.triggerLabel(trigger: trigger))

            let stack = NSStackView(views: [triggerLabel, textLabel, delButton])
            stack.orientation = .horizontal
            stack.spacing = KrabEarTheme.Metrics.tight
            stack.alignment = .centerY
            
            triggerLabel.setContentHuggingPriority(.required, for: .horizontal)
            delButton.setContentHuggingPriority(.required, for: .horizontal)
            textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            card.contentStackView.addArrangedSubview(stack)
        }
    }

    @MainActor
    private func rebuildCDTextSnippetsList(snippets: [[String: Any]]) {
        guard let card = objc_getAssociatedObject(self, &TextSnippetsAssocKeys.cdSnippetsCard) as? CDSettingsCardView else { return }

        let focusLost = SettingsA11y.focusIsInside(card.contentStackView.arrangedSubviews)
        defer {
            SettingsA11y.restoreFocus(focusLost, to: snippetAddField(trigger: true, isClaudeDesign: true))
        }

        for v in card.contentStackView.arrangedSubviews {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        guard !snippets.isEmpty else {
            let unavailable = NSTextField(labelWithString: "Нет сниппетов")
            unavailable.font = .systemFont(ofSize: 12, weight: .regular)
            unavailable.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(unavailable)
            return
        }

        for (idx, snip) in snippets.enumerated() {
            if idx > 0 {
                card.contentStackView.addArrangedSubview(cdMakeSeparator())
            }

            let trigger = snip["trigger"] as? String ?? ""
            let text = snip["expansion"] as? String ?? ""

            let triggerLabel = NSTextField(labelWithString: "[\(trigger)]")
            triggerLabel.font = .systemFont(ofSize: 12, weight: .bold)
            triggerLabel.textColor = KrabEarTheme.Colors.textPrimary
            
            let textLabel = NSTextField(labelWithString: text)
            textLabel.font = .systemFont(ofSize: 12, weight: .regular)
            textLabel.textColor = KrabEarTheme.Colors.textSecondary
            textLabel.lineBreakMode = .byTruncatingTail
            textLabel.maximumNumberOfLines = 1
            
            let delButton = NSButton(title: "Удалить", target: self, action: #selector(onRemoveTextSnippetCD(_:)))
            delButton.bezelStyle = .rounded
            delButton.identifier = NSUserInterfaceItemIdentifier(trigger)
            SettingsA11y.describe(delButton, label: TextSnippetA11y.deleteLabel(trigger: trigger))
            triggerLabel.setAccessibilityLabel(TextSnippetA11y.triggerLabel(trigger: trigger))

            let stack = NSStackView(views: [triggerLabel, textLabel, delButton])
            stack.orientation = .horizontal
            stack.spacing = KrabEarTheme.Metrics.tight
            stack.alignment = .centerY
            
            triggerLabel.setContentHuggingPriority(.required, for: .horizontal)
            delButton.setContentHuggingPriority(.required, for: .horizontal)
            textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            card.contentStackView.addArrangedSubview(stack)
        }
    }
}
