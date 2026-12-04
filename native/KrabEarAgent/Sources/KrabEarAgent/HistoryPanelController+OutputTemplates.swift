/*
 Шаблоны вывода — секция настроек.

 IPC-контракты (все существуют в бэкенде, TemplateManager):
   - get_templates {}                           → result.templates ([{name, text, category?, ...}])
   - add_template {name, text, category?}       → result.template ({name, text, category, ...})
   - remove_template {name}                     → result.removed (Bool), result.name (String)
   - apply_template {name, variables?}          → result.text (String), result.name (String)

 Архитектура:
   - buildOutputTemplatesSection()   — секция для Gemini-дизайна (settingsBar).
   - cdBuildOutputTemplatesSection() — секция для Claude Design (settingsBarCD).
   - fetchAndRebuildOutputTemplatesCard(isClaudeDesign:) — загрузка с бэкенда, перестройка карточки.
   - onAddOutputTemplate(_:)         — обработчик кнопки «Добавить».
   - onRemoveOutputTemplate(_:)      — обработчик кнопки удаления (SF Symbol xmark.circle).
   - onApplyOutputTemplate(_:)       — применить → скопировать в буфер обмена + BackendToast.

 Правила AGENT-3 (AppHang-класс): IPC строго вне main (последовательные очереди
 `OutputTemplatesIOState`), мутации UI — строго в DispatchQueue.main.
 Никакого runModal() — вставка/удаление не требуют подтверждения.

 Волна K5c (WT-01…WT-07):
   - IPC карточки идёт по последовательной очереди — порядок кликов = порядок на backend;
   - токен поколения на каждый запрос списка (на вариант карточки) и на «Применить → буфер»:
     запоздалый ответ не перезаписывает свежий список, буфер обмена и не показывает тост;
   - ошибка чтения ≠ «Шаблонов нет»: отдельное состояние «Список шаблонов недоступен» с «Повторить»;
   - ошибки add/remove/apply не молчат (BackendToast), поля при ошибке не очищаются;
   - после успеха поле очищается, только если пользователь не успел его изменить;
   - результат записи в NSPasteboard проверяется: «Скопировано» только при успехе.
*/

import AppKit
import Foundation

// MARK: - Associated-object ключи

/// Идентификатор временных строк карточки («Загрузка…», «недоступен»): по ним отличаем
/// «список ещё не показан» от «список уже на экране».
private let outputTemplatesPlaceholderRawID = "krab.outputTemplates.placeholder"

private enum OutputTemplatesAssocKeys {
    nonisolated(unsafe) static var ioState: UInt8 = 0
    nonisolated(unsafe) static var templateCard: UInt8 = 0
    nonisolated(unsafe) static var cdTemplateCard: UInt8 = 0
    nonisolated(unsafe) static var nameField: UInt8 = 0
    nonisolated(unsafe) static var cdNameField: UInt8 = 0
    nonisolated(unsafe) static var textField: UInt8 = 0
    nonisolated(unsafe) static var cdTextField: UInt8 = 0
}

// MARK: - Очереди, поколения и швы для тестов (K5c)

/// Приёмник тостов. Шов для тестов: по умолчанию — общий `BackendToast`.
typealias SettingsToastSink = @MainActor @Sendable (_ message: String, _ duration: TimeInterval) -> Void

/// Запись текста в буфер обмена; `false` — NSPasteboard отказал. Шов для тестов.
typealias OutputTemplatesClipboardWriter = @MainActor @Sendable (_ text: String) -> Bool

/// Чистый разбор ответов backend (без UI), чтобы различать «пусто» и «не удалось прочитать».
enum OutputTemplatesParsing {
    /// `nil` — ответ непригоден (нет `result.templates` нужного типа); `[]` — честный пустой список.
    static func templates(from response: [String: Any]) -> [[String: Any]]? {
        guard let result = response["result"] as? [String: Any],
              let list = result["templates"] as? [[String: Any]] else { return nil }
        return list
    }

    /// Строгий разбор `result.removed`: `nil`, если поле отсутствует или не JSON-boolean.
    static func removed(from response: [String: Any]) -> Bool? {
        IPCWire.strictBool((response["result"] as? [String: Any])?["removed"])
    }
}

/// Очереди и поколения карточки «Шаблоны вывода» одного контроллера.
final class OutputTemplatesIOState: @unchecked Sendable {
    /// get/add/remove шаблонов идут строго в порядке постановки (IPCClient открывает сокет на вызов).
    let queue = DispatchQueue(label: "krab.outputTemplatesIO", qos: .userInitiated)
    /// «Применить → буфер» идёт в порядке кликов, но не стоит за мутациями списка.
    let applyQueue = DispatchQueue(label: "krab.outputTemplatesApplyIO", qos: .userInitiated)
    /// Поколение «Применить»: актуален только последний клик (WT-05).
    let applyGate = RequestGenerationGate()

    private let geminiListGate = RequestGenerationGate()
    private let claudeDesignListGate = RequestGenerationGate()

    private let lock = NSLock()
    private var injectedCall: SettingsListIPCCall?
    private var injectedToast: SettingsToastSink?
    private var injectedClipboard: OutputTemplatesClipboardWriter?

    /// Подмена IPC в тестах (в проде всегда nil).
    var callOverride: SettingsListIPCCall? {
        get { lock.lock(); defer { lock.unlock() }; return injectedCall }
        set { lock.lock(); defer { lock.unlock() }; injectedCall = newValue }
    }

    /// Подмена тоста в тестах (в проде всегда nil).
    var toastOverride: SettingsToastSink? {
        get { lock.lock(); defer { lock.unlock() }; return injectedToast }
        set { lock.lock(); defer { lock.unlock() }; injectedToast = newValue }
    }

    /// Подмена записи в буфер в тестах (в проде всегда nil).
    var clipboardOverride: OutputTemplatesClipboardWriter? {
        get { lock.lock(); defer { lock.unlock() }; return injectedClipboard }
        set { lock.lock(); defer { lock.unlock() }; injectedClipboard = newValue }
    }

    func listGate(isClaudeDesign: Bool) -> RequestGenerationGate {
        isClaudeDesign ? claudeDesignListGate : geminiListGate
    }

    /// IPC-вызов для фоновой очереди: подменённый (тесты) либо реальный клиент.
    func ipcCall(_ client: IPCClient) -> SettingsListIPCCall {
        if let injected = callOverride { return injected }
        return { method, params in try client.call(method: method, params: params) }
    }

    @MainActor
    func showToast(_ message: String, duration: TimeInterval) {
        if let sink = toastOverride {
            sink(message, duration)
        } else {
            BackendToast.shared.show(message, duration: duration)
        }
    }

    /// Пишет текст в буфер; `false` — запись не удалась (буфер к этому моменту уже очищен).
    @MainActor
    func writeClipboard(_ text: String) -> Bool {
        if let writer = clipboardOverride { return writer(text) }
        let pb = NSPasteboard.general
        InputAutomationQueue.shared.invalidatePending()
        pb.clearContents()
        return pb.setString(text, forType: .string)
    }
}

private let outputTemplatesIOCreationLock = NSLock()

// MARK: - HistoryPanelController+OutputTemplates

extension HistoryPanelController {

    /// Состояние IO карточки шаблонов; создаётся лениво при первом обращении.
    var outputTemplatesIO: OutputTemplatesIOState {
        outputTemplatesIOCreationLock.lock()
        defer { outputTemplatesIOCreationLock.unlock() }
        if let existing = objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.ioState) as? OutputTemplatesIOState {
            return existing
        }
        let created = OutputTemplatesIOState()
        objc_setAssociatedObject(self, &OutputTemplatesAssocKeys.ioState, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    // MARK: - Gemini variant: секция для settingsBar

    /// Строит секцию «Шаблоны вывода» для Gemini-дизайна (settingsBar).
    @MainActor
    func buildOutputTemplatesSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "output_templates",
            title: "Шаблоны вывода",
            isExpanded: false,
            iconSymbol: "doc.text"
        )

        let card = ThemeCardView()

        // Строка «Название»: NSTextField для имени шаблона.
        let nameField = NSTextField(frame: .zero)
        nameField.placeholderString = "Название шаблона…"
        nameField.font = KrabEarTheme.Typography.body
        nameField.bezelStyle = .roundedBezel
        nameField.isBordered = true
        nameField.focusRingType = .default
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        objc_setAssociatedObject(
            self,
            &OutputTemplatesAssocKeys.nameField,
            nameField,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        // Строка «Текст»: NSTextField для текста шаблона (однострочная, Enter→добавить).
        let textField = NSTextField(frame: .zero)
        textField.placeholderString = "Текст шаблона (поддерживает {переменные})…"
        textField.font = KrabEarTheme.Typography.body
        textField.bezelStyle = .roundedBezel
        textField.isBordered = true
        textField.focusRingType = .default
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        textField.target = self
        textField.action = #selector(onAddOutputTemplateFromField(_:))

        objc_setAssociatedObject(
            self,
            &OutputTemplatesAssocKeys.textField,
            textField,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        let addButton = ThemePrimaryButton(title: "Добавить", target: self, action: #selector(onAddOutputTemplate(_:)))
        addButton.setContentHuggingPriority(.required, for: .horizontal)
        addButton.setAccessibilityLabel("Добавить шаблон вывода")

        let nameRow = makeSettingRow(
            label: "Название",
            description: nil,
            control: nameField
        )

        let textAndButton = NSStackView(views: [textField, addButton])
        textAndButton.orientation = .horizontal
        textAndButton.spacing = KrabEarTheme.Metrics.tight
        textAndButton.alignment = .centerY

        let textRow = makeSettingRow(
            label: "Текст",
            description: "Используйте {переменная} для подстановки. «Применить» скопирует результат в буфер.",
            control: textAndButton
        )

        // Загрузочная карточка — наполняется асинхронно.
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = KrabEarTheme.Typography.caption
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        loadingLabel.identifier = NSUserInterfaceItemIdentifier(outputTemplatesPlaceholderRawID)

        objc_setAssociatedObject(
            self,
            &OutputTemplatesAssocKeys.templateCard,
            card,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        card.contentStackView.addArrangedSubview(nameRow)
        card.contentStackView.addArrangedSubview(textRow)
        card.contentStackView.addArrangedSubview(outputTemplatesMakeSeparator())
        card.contentStackView.addArrangedSubview(loadingLabel)

        section.contentStackView.addArrangedSubview(card)

        // Запускаем загрузку шаблонов с бэкенда (off-main, AGENT-3).
        fetchAndRebuildOutputTemplatesCard(isClaudeDesign: false)

        return section
    }

    // MARK: - Claude Design variant: секция для settingsBarCD

    /// Строит секцию «Шаблоны вывода» для Claude Design (settingsBarCD).
    @MainActor
    func cdBuildOutputTemplatesSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_output_templates",
            title: "Шаблоны вывода",
            isExpanded: false
        )

        let card = CDSettingsCardView()

        // Поле «Название».
        let nameField = NSTextField(frame: .zero)
        nameField.placeholderString = "Название…"
        nameField.font = .systemFont(ofSize: 12, weight: .regular)
        nameField.bezelStyle = .roundedBezel
        nameField.isBordered = true
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true

        objc_setAssociatedObject(
            self,
            &OutputTemplatesAssocKeys.cdNameField,
            nameField,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        // Поле «Текст» + кнопка «Добавить».
        let textField = NSTextField(frame: .zero)
        textField.placeholderString = "Текст шаблона…"
        textField.font = .systemFont(ofSize: 12, weight: .regular)
        textField.bezelStyle = .roundedBezel
        textField.isBordered = true
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        textField.target = self
        textField.action = #selector(onAddOutputTemplateFromFieldCD(_:))

        objc_setAssociatedObject(
            self,
            &OutputTemplatesAssocKeys.cdTextField,
            textField,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        let addButton = NSButton(title: "Добавить", target: self, action: #selector(onAddOutputTemplateCD(_:)))
        addButton.bezelStyle = .rounded
        addButton.setContentHuggingPriority(.required, for: .horizontal)
        addButton.setAccessibilityLabel("Добавить шаблон вывода")

        let nameRow = cdMakeRow(label: "Название", control: nameField)

        let textAndButton = NSStackView(views: [textField, addButton])
        textAndButton.orientation = .horizontal
        textAndButton.spacing = KrabEarTheme.Metrics.tight
        textAndButton.alignment = .centerY

        let textRow = cdMakeRow(label: "Текст", control: textAndButton)

        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = .systemFont(ofSize: 12, weight: .regular)
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        loadingLabel.identifier = NSUserInterfaceItemIdentifier(outputTemplatesPlaceholderRawID)

        objc_setAssociatedObject(
            self,
            &OutputTemplatesAssocKeys.cdTemplateCard,
            card,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        card.contentStackView.addArrangedSubview(nameRow)
        card.contentStackView.addArrangedSubview(textRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(loadingLabel)

        section.contentStackView.addArrangedSubview(card)

        fetchAndRebuildOutputTemplatesCard(isClaudeDesign: true)

        return section
    }

    // MARK: - Загрузка данных с бэкенда

    /// Запрашивает get_templates строго off-main (AGENT-3).
    /// Перестраивает нужную карточку на main thread.
    ///
    /// WT-03: токен поколения берётся в момент запроса; результат применяется, только если позже
    /// не начался более новый запрос списка этого варианта карточки. Звать с main.
    func fetchAndRebuildOutputTemplatesCard(isClaudeDesign: Bool, showRefreshError: Bool = true) {
        let io = outputTemplatesIO
        let call = io.ipcCall(ipcClient)
        let gate = io.listGate(isClaudeDesign: isClaudeDesign)
        let token = gate.begin()
        io.queue.async {
            // WT-04: ошибка чтения и непригодный ответ — это nil, а не пустой список.
            let templates: [[String: Any]]?
            do {
                let resp = try call("get_templates", [:])
                templates = OutputTemplatesParsing.templates(from: resp)
            } catch {
                templates = nil
                NSLog("[Agent] get_templates failed (%@)", String(describing: type(of: error)))
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // WT-03: запоздалый ответ (и запоздалая ошибка) не перезаписывает свежий список.
                guard gate.isCurrent(token) else { return }
                self.applyLoadedOutputTemplates(
                    templates, isClaudeDesign: isClaudeDesign, showRefreshError: showRefreshError
                )
            }
        }
    }

    /// Применяет результат чтения списка. Ошибка чтения при уже показанном списке оставляет его
    /// как есть (с тостом); «Шаблонов нет» рисуется только для честного пустого списка.
    @MainActor
    private func applyLoadedOutputTemplates(
        _ templates: [[String: Any]]?, isClaudeDesign: Bool, showRefreshError: Bool
    ) {
        if let templates {
            if isClaudeDesign {
                rebuildCDOutputTemplatesCard(templates: templates)
            } else {
                rebuildGeminiOutputTemplatesCard(templates: templates)
            }
            return
        }
        if outputTemplatesListIsShown(isClaudeDesign: isClaudeDesign) {
            if showRefreshError {
                outputTemplatesIO.showToast("Не удалось обновить список шаблонов", duration: 3.0)
            }
            return
        }
        showOutputTemplatesUnavailable(isClaudeDesign: isClaudeDesign)
    }

    @MainActor
    private func outputTemplatesContentStack(isClaudeDesign: Bool) -> NSStackView? {
        let obj = isClaudeDesign
            ? objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.cdTemplateCard)
            : objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.templateCard)
        return (obj as? ThemeCardView)?.contentStackView ?? (obj as? CDSettingsCardView)?.contentStackView
    }

    /// `true`, если в карточке уже есть настоящий список (а не «Загрузка…»/«недоступен»).
    @MainActor
    private func outputTemplatesListIsShown(isClaudeDesign: Bool) -> Bool {
        guard let stack = outputTemplatesContentStack(isClaudeDesign: isClaudeDesign) else { return false }
        let tail = stack.arrangedSubviews.dropFirst(3)
        return !tail.isEmpty && !tail.allSatisfy { $0.identifier?.rawValue == outputTemplatesPlaceholderRawID }
    }

    /// WT-04: честное состояние «список не прочитан» вместо ложного «Шаблонов нет».
    @MainActor
    private func showOutputTemplatesUnavailable(isClaudeDesign: Bool) {
        guard let stack = outputTemplatesContentStack(isClaudeDesign: isClaudeDesign) else { return }
        for v in Array(stack.arrangedSubviews.dropFirst(3)) {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let label = NSTextField(labelWithString: "Список шаблонов недоступен")
        label.font = isClaudeDesign
            ? NSFont.systemFont(ofSize: 12, weight: .regular)
            : KrabEarTheme.Typography.caption
        label.textColor = KrabEarTheme.Colors.textSecondary

        let retry = NSButton(title: "Повторить", target: self, action: #selector(onRetryOutputTemplates(_:)))
        retry.bezelStyle = .rounded
        retry.identifier = NSUserInterfaceItemIdentifier(isClaudeDesign ? "cd" : "gemini")
        retry.setAccessibilityLabel("Повторить загрузку шаблонов вывода")

        let row = NSStackView(views: [label, retry])
        row.orientation = .horizontal
        row.spacing = KrabEarTheme.Metrics.tight
        row.alignment = .centerY
        row.identifier = NSUserInterfaceItemIdentifier(outputTemplatesPlaceholderRawID)
        stack.addArrangedSubview(row)
    }

    /// Кнопка «Повторить» состояния «Список шаблонов недоступен».
    @objc func onRetryOutputTemplates(_ sender: NSButton) {
        fetchAndRebuildOutputTemplatesCard(isClaudeDesign: sender.identifier?.rawValue == "cd")
    }

    // MARK: - Перестройка карточки (Gemini)

    @MainActor
    private func rebuildGeminiOutputTemplatesCard(templates: [[String: Any]]) {
        guard let card = objc_getAssociatedObject(
            self, &OutputTemplatesAssocKeys.templateCard
        ) as? ThemeCardView else { return }

        // Первые 3 — nameRow + textRow + separator — сохраняем; остальные удаляем.
        let arrangedViews = card.contentStackView.arrangedSubviews
        for v in arrangedViews.dropFirst(3) {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        if templates.isEmpty {
            let empty = NSTextField(labelWithString: "Шаблонов нет")
            empty.font = KrabEarTheme.Typography.caption
            empty.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(empty)
        } else {
            for tmpl in templates {
                guard let name = tmpl["name"] as? String else { continue }
                let text = tmpl["text"] as? String ?? ""
                let row = makeGeminiTemplateRow(name: name, text: text)
                card.contentStackView.addArrangedSubview(row)
            }
        }
    }

    // MARK: - Перестройка карточки (Claude Design)

    @MainActor
    private func rebuildCDOutputTemplatesCard(templates: [[String: Any]]) {
        guard let card = objc_getAssociatedObject(
            self, &OutputTemplatesAssocKeys.cdTemplateCard
        ) as? CDSettingsCardView else { return }

        // Первые 3 — nameRow + textRow + separator — сохраняем; остальные удаляем.
        let arrangedViews = card.contentStackView.arrangedSubviews
        for v in arrangedViews.dropFirst(3) {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        if templates.isEmpty {
            let empty = NSTextField(labelWithString: "Шаблонов нет")
            empty.font = .systemFont(ofSize: 12, weight: .regular)
            empty.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(empty)
        } else {
            for tmpl in templates {
                guard let name = tmpl["name"] as? String else { continue }
                let text = tmpl["text"] as? String ?? ""
                let row = makeCDTemplateRow(name: name, text: text)
                card.contentStackView.addArrangedSubview(row)
            }
        }
    }

    // MARK: - Строки для Gemini-дизайна

    @MainActor
    private func makeGeminiTemplateRow(name: String, text: String) -> NSView {
        // Название (жирное) + превью текста (серое, усечённое).
        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = KrabEarTheme.Typography.body
        nameLabel.textColor = KrabEarTheme.Colors.textPrimary
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)

        let preview = String(text.prefix(40)) + (text.count > 40 ? "…" : "")
        let previewLabel = NSTextField(labelWithString: preview)
        previewLabel.font = KrabEarTheme.Typography.caption
        previewLabel.textColor = KrabEarTheme.Colors.textSecondary
        previewLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewLabel.lineBreakMode = .byTruncatingTail

        let labelsStack = NSStackView(views: [nameLabel, previewLabel])
        labelsStack.orientation = .horizontal
        labelsStack.spacing = KrabEarTheme.Metrics.tight
        labelsStack.alignment = .centerY
        labelsStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // Кнопка «Применить → буфер».
        let applyButton = NSButton(frame: .zero)
        applyButton.bezelStyle = .inline
        applyButton.isBordered = false
        if let img = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Применить") {
            applyButton.image = img
            applyButton.imageScaling = .scaleProportionallyDown
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            applyButton.symbolConfiguration = cfg
        }
        applyButton.contentTintColor = KrabEarTheme.Colors.accent
        applyButton.toolTip = "Применить «\(name)» → скопировать в буфер"
        applyButton.setAccessibilityLabel("Применить шаблон «\(name)» и скопировать в буфер")
        applyButton.identifier = NSUserInterfaceItemIdentifier(name)
        applyButton.target = self
        applyButton.action = #selector(onApplyOutputTemplate(_:))
        applyButton.setContentHuggingPriority(.required, for: .horizontal)

        // Кнопка удаления.
        let removeButton = NSButton(frame: .zero)
        removeButton.bezelStyle = .inline
        removeButton.isBordered = false
        if let img = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Удалить") {
            removeButton.image = img
            removeButton.imageScaling = .scaleProportionallyDown
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            removeButton.symbolConfiguration = cfg
        }
        removeButton.contentTintColor = KrabEarTheme.Colors.textDisabled
        removeButton.toolTip = "Удалить шаблон «\(name)»"
        removeButton.setAccessibilityLabel("Удалить шаблон «\(name)»")
        removeButton.identifier = NSUserInterfaceItemIdentifier(name)
        removeButton.target = self
        removeButton.action = #selector(onRemoveOutputTemplate(_:))
        removeButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [labelsStack, applyButton, removeButton])
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = KrabEarTheme.Metrics.tight
        row.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
        return row
    }

    // MARK: - Строки для Claude Design

    @MainActor
    private func makeCDTemplateRow(name: String, text: String) -> NSView {
        // Кнопка «Применить → буфер».
        let applyButton = NSButton(frame: .zero)
        applyButton.bezelStyle = .inline
        applyButton.isBordered = false
        if let img = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Применить") {
            applyButton.image = img
            applyButton.imageScaling = .scaleProportionallyDown
            applyButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        }
        applyButton.contentTintColor = KrabEarTheme.Colors.accent
        applyButton.toolTip = "Применить «\(name)» → скопировать в буфер"
        applyButton.setAccessibilityLabel("Применить шаблон «\(name)» и скопировать в буфер")
        applyButton.identifier = NSUserInterfaceItemIdentifier(name)
        applyButton.target = self
        applyButton.action = #selector(onApplyOutputTemplateCD(_:))
        applyButton.setContentHuggingPriority(.required, for: .horizontal)

        // Кнопка удаления.
        let removeButton = NSButton(frame: .zero)
        removeButton.bezelStyle = .inline
        removeButton.isBordered = false
        if let img = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Удалить") {
            removeButton.image = img
            removeButton.imageScaling = .scaleProportionallyDown
            removeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        }
        removeButton.contentTintColor = KrabEarTheme.Colors.textDisabled
        removeButton.toolTip = "Удалить «\(name)»"
        removeButton.setAccessibilityLabel("Удалить шаблон «\(name)»")
        removeButton.identifier = NSUserInterfaceItemIdentifier(name)
        removeButton.target = self
        removeButton.action = #selector(onRemoveOutputTemplateCD(_:))
        removeButton.setContentHuggingPriority(.required, for: .horizontal)

        let controlStack = NSStackView(views: [applyButton, removeButton])
        controlStack.orientation = .horizontal
        controlStack.spacing = KrabEarTheme.Metrics.tight
        controlStack.alignment = .centerY

        // Превью ограничено 30 символами.
        let preview = String(text.prefix(30)) + (text.count > 30 ? "…" : "")
        let displayLabel = "\(name)  \(preview)"
        return cdMakeRow(label: displayLabel, control: controlStack)
    }

    // MARK: - Обработчики кнопок (Gemini)

    /// Обработчик Enter-в-поле-текста (Gemini variant).
    @objc func onAddOutputTemplateFromField(_ sender: NSTextField) {
        addTemplateFromFields(isClaudeDesign: false)
    }

    /// Обработчик кнопки «Добавить» (Gemini variant).
    @objc func onAddOutputTemplate(_ sender: Any) {
        addTemplateFromFields(isClaudeDesign: false)
    }

    /// Обработчик кнопки удаления (Gemini variant).
    @objc func onRemoveOutputTemplate(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
        removeTemplate(name)
    }

    /// Обработчик кнопки «Применить → буфер» (Gemini variant).
    @objc func onApplyOutputTemplate(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
        applyTemplateToPasteboard(name, isClaudeDesign: false)
    }

    // MARK: - Обработчики кнопок (Claude Design)

    @objc func onAddOutputTemplateFromFieldCD(_ sender: NSTextField) {
        addTemplateFromFields(isClaudeDesign: true)
    }

    @objc func onAddOutputTemplateCD(_ sender: Any) {
        addTemplateFromFields(isClaudeDesign: true)
    }

    @objc func onRemoveOutputTemplateCD(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
        removeTemplate(name)
    }

    @objc func onApplyOutputTemplateCD(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
        applyTemplateToPasteboard(name, isClaudeDesign: true)
    }

    // MARK: - Общая логика (off-main IPC)

    /// Добавляет шаблон через IPC строго off-main (AGENT-3).
    /// После успеха: очищает неизменённые поля ввода, перестраивает карточку.
    /// При ошибке (WT-01) показывает причину тостом и оставляет поля нетронутыми.
    private func addTemplateFromFields(isClaudeDesign: Bool) {
        let rawName: String
        let rawText: String

        if isClaudeDesign {
            guard let nf = objc_getAssociatedObject(
                self, &OutputTemplatesAssocKeys.cdNameField
            ) as? NSTextField,
                  let tf = objc_getAssociatedObject(
                      self, &OutputTemplatesAssocKeys.cdTextField
                  ) as? NSTextField else { return }
            rawName = nf.stringValue
            rawText = tf.stringValue
        } else {
            guard let nf = objc_getAssociatedObject(
                self, &OutputTemplatesAssocKeys.nameField
            ) as? NSTextField,
                  let tf = objc_getAssociatedObject(
                      self, &OutputTemplatesAssocKeys.textField
                  ) as? NSTextField else { return }
            rawName = nf.stringValue
            rawText = tf.stringValue
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !name.isEmpty, !text.isEmpty else { return }

        let io = outputTemplatesIO
        let call = io.ipcCall(ipcClient)
        // Снимок введённого — для сверки перед очисткой (WT-02).
        let submittedName = rawName
        let submittedText = rawText
        io.queue.async {
            var failureReason: String?
            do {
                _ = try call("add_template", ["name": name, "text": text])
            } catch {
                failureReason = error.localizedDescription
                // В лог — только тип ошибки: описание может содержать имя/текст шаблона.
                NSLog("[Agent] add_template failed (%@)", String(describing: type(of: error)))
            }
            let failure = failureReason

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let failure {
                    // WT-01: поля НЕ очищаем — пользователь не теряет введённое.
                    io.showToast("Не удалось добавить шаблон: \(failure)", duration: 4.0)
                    return
                }
                self.clearTemplateFields(
                    isClaudeDesign: isClaudeDesign,
                    submittedName: submittedName,
                    submittedText: submittedText
                )
                // Перезагружаем обе карточки — бэкенд source of truth.
                self.fetchAndRebuildOutputTemplatesCard(isClaudeDesign: false)
                self.fetchAndRebuildOutputTemplatesCard(isClaudeDesign: true)
            }
        }
    }

    /// WT-02: поле очищается только если пользователь не успел его изменить, пока шёл IPC
    /// (иначе стёрли бы новый черновик).
    @MainActor
    private func clearTemplateFields(isClaudeDesign: Bool, submittedName: String, submittedText: String) {
        if isClaudeDesign {
            if let nf = objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.cdNameField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: nf.stringValue, submitted: submittedName) { nf.stringValue = "" }
            if let tf = objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.cdTextField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: tf.stringValue, submitted: submittedText) { tf.stringValue = "" }
        } else {
            if let nf = objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.nameField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: nf.stringValue, submitted: submittedName) { nf.stringValue = "" }
            if let tf = objc_getAssociatedObject(self, &OutputTemplatesAssocKeys.textField) as? NSTextField,
               DraftFieldClearing.shouldClear(current: tf.stringValue, submitted: submittedText) { tf.stringValue = "" }
        }
    }

    /// Удаляет шаблон через IPC строго off-main (AGENT-3).
    /// После неопределённого результата перечитывает список, чтобы отразить возможную запись.
    private func removeTemplate(_ name: String) {
        let io = outputTemplatesIO
        let call = io.ipcCall(ipcClient)
        io.queue.async {
            let removed: Bool?
            do {
                let resp = try call("remove_template", ["name": name])
                removed = OutputTemplatesParsing.removed(from: resp)
            } catch {
                removed = nil
                NSLog("[Agent] remove_template failed (%@)", String(describing: type(of: error)))
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch removed {
                case .some(true): break
                case .some(false):
                    io.showToast("Шаблон «\(name)» не найден", duration: 3.0)
                case .none:
                    io.showToast("Не удалось подтвердить удаление шаблона «\(name)»", duration: 3.0)
                }
                // Ошибка сверки не должна затереть предупреждение о неизвестном результате.
                for isClaudeDesign in [false, true] {
                    self.fetchAndRebuildOutputTemplatesCard(
                        isClaudeDesign: isClaudeDesign, showRefreshError: removed != nil
                    )
                }
            }
        }
    }

    /// Применяет шаблон через IPC и копирует результат в NSPasteboard (AGENT-3: off-main IPC).
    ///
    /// WT-05: токен поколения берётся на клике; запоздалый ответ прежнего клика не пишет в буфер,
    /// не инвалидирует автоматизацию ввода и не показывает тост.
    /// WT-06: «Скопировано» — только если NSPasteboard принял запись.
    private func applyTemplateToPasteboard(_ name: String, isClaudeDesign: Bool) {
        let io = outputTemplatesIO
        let call = io.ipcCall(ipcClient)
        let token = io.applyGate.begin()
        io.applyQueue.async {
            var rendered = ""
            var failed = false
            do {
                let resp = try call("apply_template", ["name": name])
                let result = resp["result"] as? [String: Any]
                rendered = result?["text"] as? String ?? ""
            } catch {
                failed = true
                NSLog("[Agent] apply_template failed (%@)", String(describing: type(of: error)))
            }
            let finalRendered = rendered
            let finalFailed = failed

            DispatchQueue.main.async {
                guard io.applyGate.isCurrent(token) else { return }
                if finalFailed {
                    io.showToast("Ошибка применения шаблона «\(name)»", duration: 3.0)
                    return
                }
                guard !finalRendered.isEmpty else {
                    io.showToast("Шаблон «\(name)» вернул пустой результат", duration: 3.0)
                    return
                }
                if io.writeClipboard(finalRendered) {
                    io.showToast("Скопировано", duration: 2.0)
                } else {
                    io.showToast("Не удалось записать в буфер обмена", duration: 3.0)
                }
            }
        }
    }

    // MARK: - Вспомогательный separator

    /// NSBox separator — только для этого extension.
    @MainActor
    private func outputTemplatesMakeSeparator() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        return separator
    }
}
