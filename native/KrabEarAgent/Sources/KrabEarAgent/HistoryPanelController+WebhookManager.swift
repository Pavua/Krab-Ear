/*
 * Webhooks (WebhookManager) — секция настроек.
 *
 * IPC-контракты (сверено буква-в-букву с backend/webhook_manager.py):
 *   - register_webhook {"url": String, "events": [String], "secret": String}
 *       -> {"webhook_id": "<uuid>"} или {"ok": false, "reason": "webhook_limit_reached"}
 *   - unregister_webhook {"webhook_id": String}
 *       -> {"removed": Bool}
 *   - list_webhooks {}
 *       -> {"webhooks": [{"webhook_id": String, "url": String, "events": [String], "has_secret": Bool, "enabled": Bool, "created_at": String, "deliveries": Int, "failures": Int, "last_status": Int?}]}
 *
 * Правила AGENT-3: IPC строго вне main (последовательная очередь `WebhookIOState`),
 * мутации UI — строго в DispatchQueue.main.
 *
 * Волна K5c (WT-02, WT-03): register/unregister/list идут по одной последовательной очереди;
 * токен поколения на каждый запрос списка — запоздалый ответ не перезаписывает свежий список;
 * после успешной регистрации поле очищается, только если пользователь не успел его изменить
 * (иначе стёрли бы новый черновик, включая секрет).
 */

import AppKit
import Foundation

// MARK: - Associated-object ключи

enum WebhookManagerAssocKeys {
    nonisolated(unsafe) static var ioState: UInt8 = 0
    nonisolated(unsafe) static var sectionCard: UInt8 = 0
    nonisolated(unsafe) static var urlField: UInt8 = 0
    nonisolated(unsafe) static var eventsField: UInt8 = 0
    nonisolated(unsafe) static var secretField: UInt8 = 0
}

// MARK: - Очередь, поколения и швы для тестов (K5c)

/// Очередь и поколение карточки вебхуков одного контроллера.
final class WebhookIOState: @unchecked Sendable {
    /// register/unregister/list идут строго в порядке постановки (IPCClient открывает сокет на вызов).
    let queue = DispatchQueue(label: "krab.webhookManagerIO", qos: .userInitiated)
    /// Поколение запросов списка: актуален только последний начатый (WT-03).
    let listGate = RequestGenerationGate()

    private let lock = NSLock()
    private var injectedCall: SettingsListIPCCall?
    private var injectedToast: SettingsToastSink?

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
}

/// Тексты меток VoiceOver для карточки вебхуков. В метках — только хост адреса:
/// путь и query URL вебхука нередко несут токен, секрет подписи не показывается никогда.
enum WebhookA11y {
    static let secretBadgeLabel = "Подпись HMAC: секрет задан"

    /// Хост адреса вебхука либо nil, если адрес не разобрался.
    static func host(of url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hostName = URLComponents(string: trimmed)?.host, !hostName.isEmpty else { return nil }
        return hostName
    }

    static func deleteLabel(url: String) -> String {
        guard let hostName = host(of: url) else { return "Удалить webhook" }
        return "Удалить webhook \(hostName)"
    }

    /// Статус последней доставки словами: цвет бейджа (зелёный/красный) VoiceOver не передаёт.
    static func statusLabel(lastStatus: Int?) -> String {
        guard let status = lastStatus else { return "Последняя доставка: ещё не было" }
        let verdict = (200...299).contains(status) ? "успешно" : "ошибка"
        return "Статус последней доставки: \(status), \(verdict)"
    }
}

private let webhookIOCreationLock = NSLock()

extension HistoryPanelController {

    /// Состояние IO карточки вебхуков; создаётся лениво при первом обращении.
    var webhookIO: WebhookIOState {
        webhookIOCreationLock.lock()
        defer { webhookIOCreationLock.unlock() }
        if let existing = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.ioState) as? WebhookIOState {
            return existing
        }
        let created = WebhookIOState()
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.ioState, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    /// Строит секцию «Webhooks» для Gemini-дизайна (settingsBar).
    // MARK: - Helpers

    @MainActor
    func makeWebhookUrlField() -> NSTextField {
        let urlField = NSTextField(frame: .zero)
        urlField.placeholderString = "URL (напр. https://...)"
        urlField.font = KrabEarTheme.Typography.body
        urlField.bezelStyle = .roundedBezel
        urlField.isBordered = true
        urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        configureWebhookUrlFieldA11y(urlField)
        return urlField
    }

    /// Метка и Return для поля URL (общие для Gemini- и CD-вариантов).
    @MainActor
    private func configureWebhookUrlFieldA11y(_ field: NSTextField) {
        SettingsA11y.describe(field, label: "URL webhook")
        field.target = self
        field.action = #selector(onWebhookFieldReturn(_:))
    }

    @MainActor
    func makeWebhookSubmitButton() -> ThemePrimaryButton {
        let submitButton = ThemePrimaryButton(title: "Добавить webhook", target: self, action: #selector(onRegisterWebhook(_:)))
        submitButton.setContentHuggingPriority(.required, for: .horizontal)
        return submitButton
    }

    @MainActor
    func makeWebhookEventsField() -> NSTextField {
        let eventsField = NSTextField(frame: .zero)
        eventsField.placeholderString = "События (через запятую, пусто = все)"
        eventsField.font = KrabEarTheme.Typography.body
        eventsField.bezelStyle = .roundedBezel
        eventsField.isBordered = true
        eventsField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        eventsField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        SettingsA11y.describe(eventsField, label: "События webhook", help: "Через запятую; пусто — все события.")
        eventsField.target = self
        eventsField.action = #selector(onWebhookFieldReturn(_:))
        return eventsField
    }

    @MainActor
    func makeWebhookSecretField() -> NSSecureTextField {
        let secretField = NSSecureTextField(frame: .zero)
        secretField.placeholderString = "Секрет (опционально, мин. 16 символов)"
        secretField.font = KrabEarTheme.Typography.body
        secretField.bezelStyle = .roundedBezel
        secretField.isBordered = true
        secretField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        secretField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        // Значение поля в метку не попадает: секрет VoiceOver не озвучивает.
        SettingsA11y.describe(secretField, label: "Секрет webhook", help: "Необязательно, минимум 16 символов.")
        secretField.target = self
        secretField.action = #selector(onWebhookFieldReturn(_:))
        return secretField
    }

    func buildWebhookManagerSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "webhook_manager",
            title: "Webhooks",
            isExpanded: false,
            iconSymbol: "network"
        )

        let card = ThemeCardView()

        // 1. Форма добавления

        // URL Field
        let urlField = NSTextField(frame: .zero)
        urlField.placeholderString = "https://example.com/hook"
        urlField.font = KrabEarTheme.Typography.body
        urlField.bezelStyle = .roundedBezel
        urlField.isBordered = true
        urlField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        configureWebhookUrlFieldA11y(urlField)
        
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.urlField, urlField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Events Field
        let eventsField = makeWebhookEventsField()
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.eventsField, eventsField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Secret Field
        let secretField = makeWebhookSecretField()
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.secretField, secretField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Submit Button
        let submitButton = ThemePrimaryButton(title: "Зарегистрировать", target: self, action: #selector(onRegisterWebhook(_:)))
        submitButton.setContentHuggingPriority(.required, for: .horizontal)

        // Compositing form
        let formRow1 = makeSettingRow(label: "URL", control: urlField)
        let formRow2 = makeSettingRow(label: "События", control: eventsField)
        let formRow3 = makeSettingRow(label: "Секрет", control: secretField)
        
        let submitRow = NSStackView(views: [submitButton])
        submitRow.orientation = .horizontal
        submitRow.alignment = .trailing
        submitRow.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        
        let formStack = NSStackView(views: [formRow1, formRow2, formRow3, submitRow])
        formStack.orientation = .vertical
        formStack.spacing = KrabEarTheme.Metrics.tight
        formStack.alignment = .leading

        let mainRow = makeSettingRow(
            label: "Новый Webhook",
            description: "Укажите URL для получения событий.",
            control: formStack
        )

        // Загрузочная карточка
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = KrabEarTheme.Typography.caption
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary

        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.sectionCard, card, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        card.contentStackView.addArrangedSubview(mainRow)
        card.contentStackView.addArrangedSubview(webhookMakeSeparator())
        card.contentStackView.addArrangedSubview(loadingLabel)

        section.contentStackView.addArrangedSubview(card)

        // Первоначальная загрузка списка
        fetchAndRebuildWebhookCard()

        return section
    }

    // MARK: - Загрузка списка

    /// WT-03: токен поколения берётся в момент запроса; результат применяется, только если позже
    /// не начался более новый запрос списка. Звать с main.
    func fetchAndRebuildWebhookCard() {
        let io = webhookIO
        let call = io.ipcCall(ipcClient)
        let token = io.listGate.begin()
        io.queue.async {
            let webhooks: [[String: Any]]?
            do {
                let resp = try call("list_webhooks", [:])
                let result = resp["result"] as? [String: Any]
                webhooks = result?["webhooks"] as? [[String: Any]]
            } catch {
                webhooks = nil
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Запоздалый ответ (и запоздалая ошибка «недоступен») не перезаписывает свежий список.
                guard io.listGate.isCurrent(token) else { return }
                self.rebuildWebhookCard(webhooks: webhooks)
            }
        }
    }

    @MainActor
    private func rebuildWebhookCard(webhooks: [[String: Any]]?) {
        guard let card = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.sectionCard) as? NSView else { return }

        let isCD = card is CDSettingsCardView
        let stack = (card as? ThemeCardView)?.contentStackView ?? (card as? CDSettingsCardView)?.contentStackView
        guard let contentStack = stack else { return }
        let arrangedViews = contentStack.arrangedSubviews
        // Строка списка с фокусом (кнопка удаления) исчезнет — фокус вернём на поле URL.
        let focusLost = SettingsA11y.focusIsInside(Array(arrangedViews.dropFirst(2)))
        defer {
            SettingsA11y.restoreFocus(
                focusLost,
                to: objc_getAssociatedObject(self, &WebhookManagerAssocKeys.urlField) as? NSView
            )
        }
        // Сохраняем первые 2 вьюхи (форму добавления и разделитель)
        for v in arrangedViews.dropFirst(2) {
            contentStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let subhead: NSTextField
        if isCD {
            subhead = NSTextField(labelWithString: "ЗАРЕГИСТРИРОВАННЫЕ WEBHOOKS")
            subhead.font = KrabEarTheme.Typography.caption
            subhead.textColor = KrabEarTheme.Colors.textSecondary
            subhead.isEditable = false
            subhead.isBordered = false
            subhead.drawsBackground = false
            // Трекинг прописных букв согласно токенам типографики Claude Design
            let attrs: [NSAttributedString.Key: Any] = [
                .kern: 0.5 as NSNumber,
                .font: KrabEarTheme.Typography.caption,
                .foregroundColor: KrabEarTheme.Colors.textSecondary,
            ]
            subhead.attributedStringValue = NSAttributedString(string: "ЗАРЕГИСТРИРОВАННЫЕ WEBHOOKS", attributes: attrs)
        } else {
            subhead = makeSubhead("ЗАРЕГИСТРИРОВАННЫЕ WEBHOOKS")
        }
        contentStack.addArrangedSubview(subhead)
        if isCD {
            contentStack.setCustomSpacing(KrabEarTheme.Metrics.tight, after: subhead)
        }

        if webhooks?.isEmpty != false {
            let empty = NSTextField(labelWithString: webhooks == nil
                ? "Список вебхуков недоступен" : "Нет зарегистрированных вебхуков")
            empty.font = KrabEarTheme.Typography.caption
            empty.textColor = KrabEarTheme.Colors.textSecondary
            empty.isEditable = false
            empty.isBordered = false
            empty.drawsBackground = false
            contentStack.addArrangedSubview(empty)
        } else if let webhooks {
            for (index, webhook) in webhooks.enumerated() {
                guard let id = webhook["webhook_id"] as? String,
                      let url = webhook["url"] as? String else { continue }
                
                let events = webhook["events"] as? [String] ?? []
                let hasSecret = webhook["has_secret"] as? Bool ?? false
                let deliveries = webhook["deliveries"] as? Int ?? 0
                let failures = webhook["failures"] as? Int ?? 0
                let lastStatus = webhook["last_status"] as? Int
                
                if isCD && index > 0 {
                    contentStack.addArrangedSubview(cdMakeSeparator())
                }
                
                let row = makeWebhookRow(
                    id: id,
                    url: url,
                    events: events,
                    hasSecret: hasSecret,
                    deliveries: deliveries,
                    failures: failures,
                    lastStatus: lastStatus,
                    isCD: isCD
                )
                contentStack.addArrangedSubview(row)
            }
        }
    }

    @MainActor
    private func makeWebhookRow(id: String, url: String, events: [String], hasSecret: Bool, deliveries: Int, failures: Int, lastStatus: Int?, isCD: Bool = false) -> NSView {
        let urlLabel = NSTextField(labelWithString: url)
        // В режиме Claude Design используем размер Typography.body с начертанием medium
        urlLabel.font = isCD
            ? .systemFont(ofSize: KrabEarTheme.Typography.body.pointSize, weight: .medium)
            : NSFont.systemFont(ofSize: 13, weight: .medium)
        urlLabel.textColor = KrabEarTheme.Colors.textPrimary
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.isEditable = false
        urlLabel.isBordered = false
        urlLabel.drawsBackground = false
        urlLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var subtitleParts: [String] = []
        if events.isEmpty {
            subtitleParts.append("События: все")
        } else {
            subtitleParts.append("События: \(events.joined(separator: ", "))")
        }
        subtitleParts.append("Доставлено: \(deliveries), Ошибок: \(failures)")
        
        let descLabel = NSTextField(labelWithString: subtitleParts.joined(separator: " · "))
        descLabel.font = KrabEarTheme.Typography.caption
        descLabel.textColor = KrabEarTheme.Colors.textSecondary
        descLabel.lineBreakMode = .byTruncatingTail
        descLabel.isEditable = false
        descLabel.isBordered = false
        descLabel.drawsBackground = false
        descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        
        let textStack = NSStackView(views: [urlLabel, descLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var badges: [NSView] = []
        if hasSecret {
            let badge = isCD
                ? cdMakeBadge(text: "Секрет", color: KrabEarTheme.Colors.accent)
                : makeBadge(text: "Секрет", color: KrabEarTheme.Colors.accent, tooltip: "Используется HMAC подпись", symbol: "lock.fill")
            SettingsA11y.makeLeafElement(badge, label: WebhookA11y.secretBadgeLabel)
            badges.append(badge)
        }

        let statusText: String
        let statusColor: NSColor
        if let status = lastStatus {
            statusText = String(status)
            statusColor = (200...299).contains(status) ? KrabEarTheme.Colors.success : KrabEarTheme.Colors.error
        } else {
            statusText = "—"
            statusColor = KrabEarTheme.Colors.textSecondary
        }
        
        let statusBadge = isCD
            ? cdMakeBadge(text: statusText, color: statusColor)
            : makeBadge(text: statusText, color: statusColor, tooltip: "HTTP-статус последней доставки", symbol: nil)
        // Цвет статуса дублируем словами для VoiceOver.
        SettingsA11y.makeLeafElement(statusBadge, label: WebhookA11y.statusLabel(lastStatus: lastStatus))
        badges.append(statusBadge)

        let deleteButton = NSButton(frame: .zero)
        deleteButton.bezelStyle = .inline
        deleteButton.isBordered = false
        if let img = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Удалить") {
            deleteButton.image = img
            deleteButton.imageScaling = .scaleProportionallyDown
            deleteButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        }
        deleteButton.contentTintColor = KrabEarTheme.Colors.error
        deleteButton.toolTip = "Удалить webhook"
        // Контекст строки: без хоста список одинаковых «Удалить webhook» неразличим.
        deleteButton.setAccessibilityLabel(WebhookA11y.deleteLabel(url: url))
        deleteButton.identifier = NSUserInterfaceItemIdentifier(id)
        deleteButton.target = self
        deleteButton.action = #selector(onUnregisterWebhook(_:))
        deleteButton.setContentHuggingPriority(.required, for: .horizontal)

        let badgesStack = NSStackView(views: badges)
        badgesStack.orientation = .horizontal
        badgesStack.spacing = KrabEarTheme.Metrics.tight
        badgesStack.alignment = .centerY

        let trailingStack = NSStackView(views: [badgesStack, deleteButton])
        trailingStack.orientation = .horizontal
        trailingStack.spacing = KrabEarTheme.Metrics.standard
        trailingStack.alignment = .centerY
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [textStack, trailingStack])
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = KrabEarTheme.Metrics.standard
        row.edgeInsets = isCD
            ? NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
            : NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        return row
    }

    // MARK: - Обработчики действий

    /// Сообщение тоста: текст и длительность.
    private struct WebhookToastMessage: Sendable {
        let text: String
        let duration: TimeInterval
    }

    @objc func onRegisterWebhook(_ sender: Any) {
        guard let urlField = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.urlField) as? NSTextField,
              let eventsField = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.eventsField) as? NSTextField,
              let secretField = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.secretField) as? NSSecureTextField else { return }

        // Снимок введённого как есть — для сверки перед очисткой (WT-02).
        let submittedUrl = urlField.stringValue
        let submittedEvents = eventsField.stringValue
        let submittedSecret = secretField.stringValue

        let url = submittedUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty {
            showInfoAlert(title: "Регистрация Webhook", body: "URL не может быть пустым.")
            return
        }

        let eventsStr = submittedEvents.trimmingCharacters(in: .whitespacesAndNewlines)
        var events: [String] = []
        if !eventsStr.isEmpty {
            events = eventsStr.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let registeredEvents = events

        let secret = submittedSecret

        let io = webhookIO
        let call = io.ipcCall(ipcClient)
        io.queue.async {
            // nil — успех; иначе тост с причиной (поля при ошибке не очищаем).
            var failure: WebhookToastMessage?
            do {
                let resp = try call("register_webhook", [
                    "url": url,
                    "events": registeredEvents,
                    "secret": secret
                ])

                let result = resp["result"] as? [String: Any] ?? resp

                if let ok = result["ok"] as? Bool, !ok {
                    if let reason = result["reason"] as? String, reason == "webhook_limit_reached" {
                        failure = WebhookToastMessage(text: "Достигнут лимит webhook-ов", duration: 4.0)
                    } else {
                        let errorMessage = (resp["error"] as? [String: Any])?["message"] as? String ?? "Неизвестная ошибка"
                        failure = WebhookToastMessage(text: "Ошибка: \(errorMessage)", duration: 4.0)
                    }
                } else if let id = result["webhook_id"] as? String,
                          !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Успех.
                } else {
                    failure = WebhookToastMessage(text: "Регистрация вебхука не подтверждена", duration: 4.0)
                }
            } catch {
                failure = WebhookToastMessage(text: "Ошибка IPC: \(error.localizedDescription)", duration: 4.0)
            }
            let outcome = failure

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let outcome {
                    io.showToast(outcome.text, duration: outcome.duration)
                    return
                }
                // Успех: поле очищается, только если пользователь не успел его изменить, пока шёл IPC.
                self.clearWebhookFields(
                    submittedUrl: submittedUrl,
                    submittedEvents: submittedEvents,
                    submittedSecret: submittedSecret
                )
                io.showToast("Webhook зарегистрирован", duration: 2.0)
                self.fetchAndRebuildWebhookCard()
            }
        }
    }

    /// WT-02: очистка полей формы после успешной регистрации; изменённое пользователем поле
    /// (в том числе секрет) не трогаем.
    @MainActor
    private func clearWebhookFields(submittedUrl: String, submittedEvents: String, submittedSecret: String) {
        if let f = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.urlField) as? NSTextField,
           DraftFieldClearing.shouldClear(current: f.stringValue, submitted: submittedUrl) { f.stringValue = "" }
        if let f = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.eventsField) as? NSTextField,
           DraftFieldClearing.shouldClear(current: f.stringValue, submitted: submittedEvents) { f.stringValue = "" }
        if let f = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.secretField) as? NSTextField,
           DraftFieldClearing.shouldClear(current: f.stringValue, submitted: submittedSecret) { f.stringValue = "" }
    }

    /// Return в поле формы: URL → События → Секрет, из секрета — регистрация.
    @objc func onWebhookFieldReturn(_ sender: NSTextField) {
        let urlField = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.urlField) as? NSTextField
        let eventsField = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.eventsField) as? NSTextField
        let secretField = objc_getAssociatedObject(self, &WebhookManagerAssocKeys.secretField) as? NSTextField
        if sender === urlField {
            sender.window?.makeFirstResponder(eventsField)
        } else if sender === eventsField {
            sender.window?.makeFirstResponder(secretField)
        } else {
            onRegisterWebhook(sender)
        }
    }

    @objc func onUnregisterWebhook(_ sender: NSButton) {
        guard let webhookId = sender.identifier?.rawValue, !webhookId.isEmpty else { return }

        let io = webhookIO
        let call = io.ipcCall(ipcClient)
        // Та же последовательная очередь, что у register/list: порядок кликов = порядок на backend.
        io.queue.async {
            let message: WebhookToastMessage
            do {
                let resp = try call("unregister_webhook", ["webhook_id": webhookId])

                // Проверяем removed в result или корне
                let removedInRoot = resp["removed"] as? Bool
                let resultObj = resp["result"] as? [String: Any]
                let removedInResult = resultObj?["removed"] as? Bool

                if let isRemoved = removedInRoot ?? removedInResult, isRemoved {
                    message = WebhookToastMessage(text: "Webhook удалён", duration: 2.0)
                } else {
                    let errorMessage = (resp["error"] as? [String: Any])?["message"] as? String ?? "Не удалось удалить webhook"
                    message = WebhookToastMessage(text: "Ошибка удаления: \(errorMessage)", duration: 4.0)
                }
            } catch {
                message = WebhookToastMessage(text: "Ошибка IPC: \(error.localizedDescription)", duration: 4.0)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                io.showToast(message.text, duration: message.duration)
                self.fetchAndRebuildWebhookCard()
            }
        }
    }

    @MainActor
    private func webhookMakeSeparator() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        return separator
    }

    // MARK: - CD Builders

    @MainActor
    func cdBuildWebhookManagerSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_webhook_manager",
            title: "Webhooks",
            isExpanded: false
        )
        let card = CDSettingsCardView()
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.sectionCard, card, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let urlField = makeWebhookUrlField()
        let eventsField = makeWebhookEventsField()
        let secretField = makeWebhookSecretField()
        let submitButton = makeWebhookSubmitButton()
        
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.urlField, urlField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.eventsField, eventsField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(self, &WebhookManagerAssocKeys.secretField, secretField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        
        let urlRow = cdMakeRow(label: "URL", control: urlField)
        let eventsRow = cdMakeRow(label: "События", control: eventsField)
        let secretRow = cdMakeRow(label: "Секрет", control: secretField)

        let submitRow = NSStackView(views: [submitButton])
        submitRow.orientation = .horizontal
        submitRow.alignment = .trailing
        submitRow.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)

        let formStack = NSStackView(views: [
            urlRow,
            cdMakeSeparator(),
            eventsRow,
            cdMakeSeparator(),
            secretRow,
            cdMakeSeparator(),
            submitRow,
        ])
        formStack.orientation = .vertical
        formStack.spacing = KrabEarTheme.Metrics.tight
        formStack.alignment = .leading
        
        card.contentStackView.addArrangedSubview(formStack)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        
        section.contentStackView.addArrangedSubview(card)
        
        fetchAndRebuildWebhookCard()
        
        return section
    }

}
