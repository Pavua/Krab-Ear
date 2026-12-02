/*
 Приватность и данные: секция настроек со сводкой приватности/безопасности.
 Показывает режим приватности, шифрование истории, объём хранилища, политику
 авто-очистки/purge и счётчик событий аудита приватности. Два живых контрола
 (2026-08-22, возврат privacy-UI после волны dead-swift-methods-b):
   - тумблер «Режим приватности» (единственная точка включения privacy mode из UI —
     секция Phase D.5 с прежним тумблером с рождения не вставлялась в таб);
   - кнопка «Журнал аудита» → PrivacyAuditViewerWindowController (просмотр без
     очистки: clear_privacy_audit_log удалён из IPC-диспетча, W957 SECURITY).
 Остальное — только чтение, никаких транскриптов/словарей/спикеров (их нет в payload).

 IPC-контракт (только счётчики/флаги/размеры — никакого текста транскриптов):
   - get_privacy_dashboard {}
       → result {
           ok Bool,
           privacy_mode Bool|null,
           encryption_enabled Bool|null,
           storage {item_count Int, history_bytes Int, history_file_size_mb Double,
                    transcripts_count Int, transcripts_size_mb Double,
                    total_bytes Int, total_data_mb Double},
           retention {auto_purge_enabled Bool, auto_purge_retention_days Int},
           audit {total_events Int, last_event_ts String|Double|null,
                  by_type {action→count}},
           purge_available Bool
         }

 Читаются ТОЛЬКО перечисленные числовые/булевы поля. Содержимое истории
 (текст/словарь/спикеры) НЕ запрашивается и НЕ отображается.

 Архитектура (зеркало HistoryPanelController+Calibration.swift):
   - buildPrivacyDashboardSection() — Gemini-вариант (settingsBar, ThemeCardView).
   - cdBuildPrivacyDashboardSection() — Claude Design (settingsBarCD, CDSettingsCardView).
   - fetchAndRebuildPrivacyDashboardCard(isClaudeDesign:) — грузит IPC off-main,
     перестраивает карточку.
   - onRefreshPrivacyDashboard(_:) — перезагружает обе карточки.

 Правила AGENT-3 (AppHang-класс): IPC строго в DispatchQueue.global,
 мутации UI — строго в DispatchQueue.main.
 Глифы: только ASCII + установленные SF Symbols (lock.shield/lock.fill/lock.open/
 externaldrive/clock.arrow.circlepath/checkmark.seal.fill) + установленные
 пунктуационные символы (· …), уже использующиеся в проекте.
*/

import AppKit
import Foundation

// MARK: - Associated-object ключи

private enum PrivacyDashboardAssocKeys {
    nonisolated(unsafe) static var card: UInt8 = 0
    nonisolated(unsafe) static var cdCard: UInt8 = 0
    nonisolated(unsafe) static var auditViewer: UInt8 = 0
}

// MARK: - Модель приватности (internal, single-source)

struct PrivacyDashboardData {
    let privacyMode: Bool?
    let encryptionEnabled: Bool?
    // storage
    // G3-P04-13: отсутствующее поле = nil («Неизвестно»), а не подтверждённый 0/false.
    let itemCount: Int?
    let transcriptsCount: Int?
    let totalDataMb: Double?
    // retention
    let autoPurgeEnabled: Bool?
    let autoPurgeRetentionDays: Int?
    // audit
    let auditTotalEvents: Int?
    let auditLastEventTs: String?
    let purgeAvailable: Bool
    /// Из `get_settings`; nil — неизвестно (старый backend или сбой чтения).
    var policyStatus: PrivacyPolicyStatus?

    init?(result: [String: Any]) {
        guard confirmedPrivacyFlag(result["ok"]) == true else { return nil }
        privacyMode = confirmedPrivacyFlag(result["privacy_mode"])
        encryptionEnabled = confirmedPrivacyFlag(result["encryption_enabled"])
        // G3-MEM-07 (M07-09): privacyMode/encryptionEnabled уже Bool? — «не задано» при
        // отсутствии/некорректности flag'а (не подтверждённый false). См. M07-09 в KARTA.
        let storage = result["storage"] as? [String: Any]
        let retention = result["retention"] as? [String: Any]
        let audit = result["audit"] as? [String: Any]
        itemCount = storage?["item_count"] as? Int
        transcriptsCount = storage?["transcripts_count"] as? Int
        totalDataMb = HistoryPanelController.pdOptionalDouble(storage?["total_data_mb"])
        autoPurgeEnabled = retention?["auto_purge_enabled"] as? Bool
        autoPurgeRetentionDays = retention?["auto_purge_retention_days"] as? Int
        auditTotalEvents = audit?["total_events"] as? Int
        auditLastEventTs = HistoryPanelController.pdTimestamp(audit?["last_event_ts"])
        purgeAvailable = result["purge_available"] as? Bool ?? false
    }
}

// MARK: - Состояние policy приватности (get_settings)

/// UNKNOWN-policy: `get_settings` отдаёт `privacy_mode_enabled=true` и, начиная с ремонта
/// 02.12, причину и возможность ремонта. Без баннера владелец видел «ВКЛ», выключить не мог
/// (частичный `set_settings` отклоняется) и причину не видел.
struct PrivacyPolicyStatus: Equatable {
    let isUnknown: Bool
    let reason: String?
    let repairable: Bool

    /// nil — поле не пришло (старый backend): баннер не показываем, поведение прежнее.
    init?(settings: [String: Any]) {
        guard let state = settings["privacy_policy_state"] as? String else { return nil }
        isUnknown = state != "known"
        reason = settings["privacy_policy_reason"] as? String
        repairable = isUnknown && IPCWire.strictBool(settings["privacy_policy_repairable"]) == true
    }

    static let bannerText = "Состояние приватности не подтверждено: тексты скрыты. Переключатель недоступен до восстановления."
    static let repairTitle = "Восстановить (приватность ВКЛ)"

    /// Локальные причины агента (не из backend): ответ не получен (запись могла пройти)
    /// и явная ошибка backend (исключение после частичной работы тоже возможно).
    static let outcomeUnknownReason = "agent_outcome_unknown"
    static let backendErrorReason = "agent_backend_error"

    /// Итог `repair_privacy_policy` для владельца: только по ответу, без ложного успеха.
    static func outcomeText(_ result: [String: Any]?) -> String {
        // Строгий JSON bool: число 1 из чужого/битого ответа не считается успехом.
        guard let result, let ok = IPCWire.strictBool(result["ok"]) else {
            return "Не удалось восстановить: ответ backend непонятен."
        }
        if ok {
            if IPCWire.strictBool(result["already_known"]) == true { return "Состояние приватности уже подтверждено." }
            let done = "Состояние приватности восстановлено: приватность включена."
            // Настройки уже записаны, но итоговая запись аудита не подтверждена — не обычный успех.
            if IPCWire.strictBool(result["completion_audit"]) != true {
                return done + " Журнал аудита не подтвердил запись о завершении."
            }
            return done
        }
        switch result["reason"] as? String {
        case "encryption_unavailable":
            return "Не удалось восстановить: ключ шифрования истории недоступен."
        case "audit_unconfirmed":
            return "Не удалось восстановить: журнал аудита не подтвердил запись. Настройки не изменены."
        case "not_repairable":
            return "Восстановление недоступно: файл настроек нельзя безопасно прочитать."
        case "encryption_state_unknown":
            return "Не удалось восстановить: не удалось проверить ключ шифрования истории. Настройки не изменены."
        case "backups_unreadable":
            return "Не удалось восстановить: резервные копии настроек не читаются. Настройки не изменены."
        case outcomeUnknownReason:
            return "Исход восстановления неизвестен: ответ не получен. Проверяю состояние приватности."
        case backendErrorReason:
            return "Не удалось восстановить: backend вернул ошибку. Проверяю состояние приватности."
        default:
            return "Не удалось восстановить состояние приватности."
        }
    }
}

// MARK: - HistoryPanelController+PrivacyDashboard

extension HistoryPanelController {

    // MARK: - Gemini variant: секция для settingsBar

    /// Строит секцию «Приватность и данные» (Gemini-дизайн, settingsBar).
    /// Внутренняя карточка наполняется асинхронно при первом показе (off-main).
    @MainActor
    func buildPrivacyDashboardSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "privacy_dashboard",
            title: "Приватность и данные",
            isExpanded: false,
            iconSymbol: "lock.shield"
        )

        let card = ThemeCardView()
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = KrabEarTheme.Typography.caption
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        card.contentStackView.addArrangedSubview(loadingLabel)

        objc_setAssociatedObject(
            self,
            &PrivacyDashboardAssocKeys.card,
            card,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        section.contentStackView.addArrangedSubview(card)

        // Загрузка данных (off-main, AGENT-3).
        fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)

        return section
    }

    // MARK: - Claude Design variant: секция для settingsBarCD

    /// Строит секцию «Приватность и данные» (Claude Design, settingsBarCD).
    @MainActor
    func cdBuildPrivacyDashboardSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_privacy_dashboard",
            title: "Приватность и данные",
            isExpanded: false
        )

        let card = CDSettingsCardView()
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = .systemFont(ofSize: 12, weight: .regular)
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        card.contentStackView.addArrangedSubview(loadingLabel)

        objc_setAssociatedObject(
            self,
            &PrivacyDashboardAssocKeys.cdCard,
            card,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        section.contentStackView.addArrangedSubview(card)
        fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: true)

        return section
    }

    // MARK: - Загрузка данных с бэкенда

    /// Запрашивает get_privacy_dashboard строго off-main (AGENT-3),
    /// обновляет карточку на main.
    ///
    /// PD-02: у запроса свой токен поколения (отдельно для Gemini- и CD-карточки). Ответ
    /// применяется, только если после него не начался более новый запрос: запоздалый
    /// старый ответ, в том числе ошибка (`nil`), не перезаписывает свежее состояние.
    func fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: Bool) {
        let state = panelRequestState
        let call = state.ipcCall(ipcClient)
        let gate = state.privacyGate(isClaudeDesign: isClaudeDesign)
        let token = gate.begin()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var data: PrivacyDashboardData?
            do {
                let resp = try call("get_privacy_dashboard", [:])
                let result = resp["result"] as? [String: Any] ?? [:]

                data = PrivacyDashboardData(result: result)
                if data != nil, let settings = try? call("get_settings", [:])["result"] as? [String: Any] {
                    data?.policyStatus = PrivacyPolicyStatus(settings: settings)
                }
            } catch {
                data = nil
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, gate.isCurrent(token) else { return }
                if let fresh = data { state.lastPrivacyData = fresh }
                if isClaudeDesign {
                    self.rebuildCDPrivacyDashboardCard(data: data)
                } else {
                    self.rebuildGeminiPrivacyDashboardCard(data: data)
                }
            }
        }
    }

    /// Перерисовывает обе карточки из последней применённой сводки (без нового запроса):
    /// начало и конец записи privacy mode меняют только вид переключателя и бейджа.
    @MainActor
    private func rerenderPrivacyDashboardCardsFromLastData() {
        guard let last = panelRequestState.lastPrivacyData else { return }
        rebuildGeminiPrivacyDashboardCard(data: last)
        rebuildCDPrivacyDashboardCard(data: last)
    }

    // MARK: - Перестройка карточки (Gemini)

    @MainActor
    private func rebuildGeminiPrivacyDashboardCard(data: PrivacyDashboardData?) {
        guard let card = objc_getAssociatedObject(
            self, &PrivacyDashboardAssocKeys.card
        ) as? ThemeCardView else { return }

        for v in card.contentStackView.arrangedSubviews {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        guard let data else {
            let fallback = NSTextField(labelWithString: "Нет данных — бэкенд недоступен")
            fallback.font = KrabEarTheme.Typography.caption
            fallback.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(fallback)
            // Кнопки остаются: без них «нет данных» — терминальное состояние,
            // повторить запрос можно только пересоздав панель.
            card.contentStackView.addArrangedSubview(pdButtonRow())
            return
        }

        if let banner = pdPolicyBanner(data.policyStatus) {
            card.contentStackView.addArrangedSubview(banner)
            card.contentStackView.addArrangedSubview(pdSeparator())
        }

        // Режим приватности — живой тумблер (единственная точка включения из UI).
        // PD-02: пока запись не подтверждена, переключатель «не подтверждён» и недоступен,
        // а бейдж не показывает старое «Вкл»/«Выкл».
        let privacyWriting = panelRequestState.privacyWritesInFlight > 0
        let privacyToggle = pdPrivacyToggleForCard(data: data, writing: privacyWriting)
        let privacyBadge: NSView = privacyWriting
            ? pdValueLabel(Self.pdPrivacyWritingText)
            : pdToggleBadge(
                on: displayPrivacy(data.privacyMode),
                onSymbol: "lock.fill",
                offSymbol: "lock.open"
            )
        card.contentStackView.addArrangedSubview(
            makeSettingRow(
                label: "Режим приватности",
                control: privacyToggle,
                badge: privacyBadge
            )
        )
        card.contentStackView.addArrangedSubview(pdSeparator())

        // Шифрование истории.
        card.contentStackView.addArrangedSubview(
            makeSettingRow(
                label: "Шифрование истории",
                control: pdValueLabel(pdOnOff(data.encryptionEnabled)),
                badge: pdToggleBadge(
                    on: data.encryptionEnabled,
                    onSymbol: "checkmark.seal.fill",
                    offSymbol: nil
                )
            )
        )
        card.contentStackView.addArrangedSubview(pdSeparator())

        // Хранилище.
        card.contentStackView.addArrangedSubview(
            makeSettingRow(label: "Объём данных", control: pdValueLabel(Self.pdMbText(data.totalDataMb)))
        )
        card.contentStackView.addArrangedSubview(pdSeparator())
        card.contentStackView.addArrangedSubview(
            makeSettingRow(label: "Записей в истории", control: pdValueLabel(Self.pdCountText(data.itemCount)))
        )
        card.contentStackView.addArrangedSubview(pdSeparator())
        card.contentStackView.addArrangedSubview(
            makeSettingRow(label: "Файлов транскриптов", control: pdValueLabel(Self.pdCountText(data.transcriptsCount)))
        )
        card.contentStackView.addArrangedSubview(pdSeparator())

        // Авто-purge.
        card.contentStackView.addArrangedSubview(
            makeSettingRow(
                label: "Авто-удаление (purge)",
                control: pdValueLabel(Self.pdRetentionText(
                    enabled: data.autoPurgeEnabled, days: data.autoPurgeRetentionDays))
            )
        )
        card.contentStackView.addArrangedSubview(pdSeparator())

        // Аудит приватности.
        card.contentStackView.addArrangedSubview(
            makeSettingRow(label: "Событий аудита", control: pdValueLabel(Self.pdCountText(data.auditTotalEvents)))
        )
        if let ts = data.auditLastEventTs, !ts.isEmpty {
            card.contentStackView.addArrangedSubview(pdSeparator())
            card.contentStackView.addArrangedSubview(
                makeSettingRow(label: "Последнее событие", control: pdValueLabel(ts))
            )
        }

        // Кнопка обновления.
        card.contentStackView.addArrangedSubview(pdButtonRow())
    }

    // MARK: - Перестройка карточки (Claude Design)

    @MainActor
    private func rebuildCDPrivacyDashboardCard(data: PrivacyDashboardData?) {
        guard let card = objc_getAssociatedObject(
            self, &PrivacyDashboardAssocKeys.cdCard
        ) as? CDSettingsCardView else { return }

        for v in card.contentStackView.arrangedSubviews {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        guard let data else {
            let fallback = NSTextField(labelWithString: "Нет данных — бэкенд недоступен")
            fallback.font = .systemFont(ofSize: 12, weight: .regular)
            fallback.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(fallback)
            // Сиблинг Gemini-ветки: кнопка «Обновить» — единственный выход отсюда.
            card.contentStackView.addArrangedSubview(pdButtonRow())
            return
        }

        if let banner = pdPolicyBanner(data.policyStatus) {
            card.contentStackView.addArrangedSubview(banner)
            card.contentStackView.addArrangedSubview(pdSeparator())
        }

        card.contentStackView.addArrangedSubview(
            cdMakeRow(
                label: "Режим приватности",
                control: pdPrivacyToggleForCard(
                    data: data,
                    writing: panelRequestState.privacyWritesInFlight > 0
                )
            )
        )
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Шифрование истории", control: pdValueLabel(pdOnOff(data.encryptionEnabled)))
        )
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Объём данных", control: pdValueLabel(Self.pdMbText(data.totalDataMb)))
        )
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Записей в истории", control: pdValueLabel(Self.pdCountText(data.itemCount)))
        )
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Файлов транскриптов", control: pdValueLabel(Self.pdCountText(data.transcriptsCount)))
        )
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Авто-удаление (purge)", control: pdValueLabel(Self.pdRetentionText(
                enabled: data.autoPurgeEnabled, days: data.autoPurgeRetentionDays)))
        )
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Событий аудита", control: pdValueLabel(Self.pdCountText(data.auditTotalEvents)))
        )
        if let ts = data.auditLastEventTs, !ts.isEmpty {
            card.contentStackView.addArrangedSubview(cdMakeSeparator())
            card.contentStackView.addArrangedSubview(
                cdMakeRow(label: "Последнее событие", control: pdValueLabel(ts))
            )
        }

        card.contentStackView.addArrangedSubview(pdButtonRow())
    }

    // MARK: - Кнопки секции

    @MainActor
    private func pdButtonRow() -> NSView {
        let refreshButton = ThemeSecondaryButton(
            title: "Обновить",
            target: self,
            action: #selector(onRefreshPrivacyDashboard(_:))
        )
        refreshButton.setAccessibilityLabel("Обновить сводку приватности и данных")

        let auditButton = ThemeSecondaryButton(
            title: "Журнал аудита",
            target: self,
            action: #selector(onShowPrivacyAuditLog(_:))
        )
        auditButton.setAccessibilityLabel(
            "Открыть журнал событий приватности: заблокированные Sentry-отчёты, "
                + "принудительный offline-перевод, включения и выключения режима."
        )

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = KrabEarTheme.Metrics.standard
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.addArrangedSubview(refreshButton)
        stack.addArrangedSubview(auditButton)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setAccessibilityElement(false)
        stack.addArrangedSubview(spacer)
        return stack
    }

    // MARK: - Живой тумблер privacy mode

    /// Незавершённую локальную запись можно снять явной записью OFF, в том
    /// числе когда backend пока возвращает предыдущее значение false.
    private func displayPrivacy(_ value: Bool?) -> Bool? {
        guard let value else { return nil }
        return value || ((NSApp.delegate as? AgentAppDelegate)?.hasUnconfirmedPrivacyWrite == true)
    }

    /// Свежий switch на каждый rebuild карточки; состояние берётся из payload.
    @MainActor
    static func pdPrivacyModeToggle(on: Bool?, target: HistoryPanelController?) -> NSButton {
        let toggle = NSButton(checkboxWithTitle: "", target: target,
                              action: #selector(onPrivacyModeToggled(_:)))
        toggle.setButtonType(.switch)
        toggle.allowsMixedState = on == nil
        toggle.state = on.map { $0 ? .on : .off } ?? .mixed
        toggle.isEnabled = on != nil
        if on == nil { toggle.toolTip = "Состояние не подтверждено" }
        toggle.setAccessibilityLabel(
            "Режим приватности: отключает Sentry telemetry и принудительно "
                + "переводит перевод в offline-режим. LM Studio (127.0.0.1) остаётся разрешённым."
        )
        return toggle
    }

    /// Подпись бейджа и подсказка, пока запись privacy mode ещё не подтверждена.
    nonisolated static let pdPrivacyWritingText = "Не подтверждено"
    nonisolated static let pdPrivacyWritingTooltip = "Идёт запись настройки, ждём подтверждения"

    /// Переключатель для карточки: при незавершённой записи — «не подтверждён» и недоступен
    /// (rebuild по «Обновить» или по запоздалому GET не отдаёт активный контрол посреди записи).
    @MainActor
    private func pdPrivacyToggleForCard(data: PrivacyDashboardData, writing: Bool) -> NSButton {
        if writing {
            let toggle = Self.pdPrivacyModeToggle(on: nil, target: self)
            toggle.toolTip = Self.pdPrivacyWritingTooltip
            return toggle
        }
        let toggle = Self.pdPrivacyModeToggle(on: displayPrivacy(data.privacyMode), target: self)
        if data.policyStatus?.isUnknown == true {
            // Частичный set_settings при UNKNOWN backend отклонит: ведём к баннеру.
            toggle.isEnabled = false
            toggle.toolTip = PrivacyPolicyStatus.bannerText
        }
        return toggle
    }

    // MARK: - Ремонт UNKNOWN-policy

    /// Баннер «не подтверждено» + кнопка ремонта (если backend считает ремонт возможным).
    @MainActor
    func pdPolicyBanner(_ status: PrivacyPolicyStatus?) -> NSView? {
        guard let status, status.isUnknown else { return nil }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        let label = NSTextField(wrappingLabelWithString: PrivacyPolicyStatus.bannerText)
        label.font = KrabEarTheme.Typography.body
        label.textColor = KrabEarTheme.Colors.warningText
        label.setAccessibilityIdentifier("privacyPolicyUnknownBanner")
        stack.addArrangedSubview(label)
        if status.repairable {
            let button = NSButton(
                title: PrivacyPolicyStatus.repairTitle, target: self,
                action: #selector(onRepairPrivacyPolicy(_:)))
            button.bezelStyle = .rounded
            button.setAccessibilityIdentifier("privacyPolicyRepairButton")
            button.setAccessibilityHelp("Создаёт подтверждённые настройки приватности. Приватность будет включена; выключить её можно переключателем.")
            stack.addArrangedSubview(button)
        }
        return stack
    }

    @objc func onRepairPrivacyPolicy(_ sender: NSButton) {
        // Повторное нажатие на время подтверждения и запроса не шлёт второй ремонт.
        sender.isEnabled = false
        let alert = NSAlert()
        alert.messageText = "Восстановить состояние приватности?"
        alert.informativeText = "Будут созданы подтверждённые настройки с включённой приватностью. "
            + "Прочие настройки возьмутся из последней целой резервной копии, если она есть. "
            + "Выключить приватность потом можно обычным переключателем."
        alert.addButton(withTitle: "Восстановить")
        alert.addButton(withTitle: "Отмена")
        presentAlertSheet(alert, for: self.window) { [weak self, weak sender] response in
            guard let self, response == .alertFirstButtonReturn else {
                sender?.isEnabled = true
                return
            }
            self.performPrivacyPolicyRepair(button: sender)
        }
    }

    @MainActor
    func performPrivacyPolicyRepair(button: NSButton? = nil) {
        let call = panelRequestState.ipcCall(ipcClient)
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak button] in
            var result: [String: Any]?
            do {
                result = try call("repair_privacy_policy", ["confirm": true])["result"] as? [String: Any]
            } catch IPCError.backendError {
                result = ["ok": false, "reason": PrivacyPolicyStatus.backendErrorReason]
            } catch {
                // Таймаут/обрыв: запрос мог дойти и выполниться — не «не удалось».
                result = ["ok": false, "reason": PrivacyPolicyStatus.outcomeUnknownReason]
            }
            let outcome = result
            DispatchQueue.main.async { [weak self, weak button] in
                button?.isEnabled = true
                guard let self else { return }
                // Итог — в окне-подтверждении (его читает VoiceOver), без дубля объявлением.
                let text = PrivacyPolicyStatus.outcomeText(outcome)
                let done = NSAlert()
                done.messageText = text
                presentAlertSheet(done, for: self.window) { _ in }
                // Перечитать: баннер/тумблер — только по фактическому состоянию backend.
                self.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)
                self.fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: true)
            }
        }
    }

    // MARK: - Handlers

    /// Перечитывает сводку приватности для обеих карточек.
    @objc func onRefreshPrivacyDashboard(_ sender: NSButton) {
        fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)
        fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: true)
    }

    /// Переключает privacy mode из секции «Приватность и данные».
    @objc func onPrivacyModeToggled(_ sender: NSButton) {
        let enabled = sender.state == .on
        sender.isEnabled = false
        guard let delegate = NSApp.delegate as? AgentAppDelegate else {
            sender.isEnabled = true
            return
        }
        sender.allowsMixedState = true
        sender.state = .mixed
        privacyWriteBegan()
        let operation = delegate.performSettingsMutation("set_settings", params: ["privacy_mode_enabled": enabled])
        Task { @MainActor [weak self] in
            let saved = await operation.value
            guard let self else { return }
            self.privacyWriteFinished(saved: saved)
        }
    }

    /// PD-02: запись privacy mode началась. Обе карточки сразу показывают «не подтверждено»
    /// (переключатель .mixed и недоступен, бейдж без старого «Вкл»); последующие rebuild во
    /// время записи этого не сбрасывают.
    @MainActor
    func privacyWriteBegan() {
        panelRequestState.privacyWritesInFlight += 1
        rerenderPrivacyDashboardCardsFromLastData()
    }

    /// PD-02: запись завершилась (подтверждена или нет). Счётчик снимается ДО повторного
    /// запроса, поэтому свежий GET рисует подтверждённое состояние, а запоздалые GET, начатые
    /// раньше, отбрасываются поколением.
    @MainActor
    func privacyWriteFinished(saved: Bool) {
        let state = panelRequestState
        state.privacyWritesInFlight = max(0, state.privacyWritesInFlight - 1)
        if !saved {
            showInfoAlert(title: "Приватность", body: "Не удалось подтвердить изменение настроек.")
        }
        fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: false)
        fetchAndRebuildPrivacyDashboardCard(isClaudeDesign: true)
    }

    /// Открывает Privacy Audit viewer (просмотр журнала, без очистки — W957).
    @objc func onShowPrivacyAuditLog(_ sender: NSButton) {
        let viewer = PrivacyAuditViewerWindowController(ipcClient: ipcClient)
        // Держим сильную ссылку, пока окно открыто.
        objc_setAssociatedObject(
            self,
            &PrivacyDashboardAssocKeys.auditViewer,
            viewer,
            .OBJC_ASSOCIATION_RETAIN
        )
        viewer.showAndLoad()
    }

    // MARK: - Вспомогательные элементы (только для этого extension)

    /// Значение справа в строке: tabular, основной цвет.
    @MainActor
    private func pdValueLabel(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = KrabEarTheme.Typography.captionMedium.tabular()
        label.textColor = KrabEarTheme.Colors.textPrimary
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    /// Вкл/Выкл подпись.
    private func pdOnOff(_ on: Bool?) -> String {
        guard let on else { return "Неизвестно" }
        return on ? "Вкл" : "Выкл"
    }

    /// Объём в МБ с одним знаком; nil = «Неизвестно» (G3-P04-13).
    nonisolated static func pdMbText(_ mb: Double?) -> String {
        guard let mb else { return "Неизвестно" }
        return String(format: "%.1f МБ", mb)
    }

    nonisolated static func pdCountText(_ value: Int?) -> String {
        guard let value else { return "Неизвестно" }
        return "\(value)"
    }

    /// Подпись политики хранения: "Вкл · N дн.", "Выкл" или «Неизвестно».
    nonisolated static func pdRetentionText(enabled: Bool?, days: Int?) -> String {
        guard let enabled else { return "Неизвестно" }
        guard enabled else { return "Выкл" }
        if let days, days > 0 {
            return "Вкл · \(days) дн."
        }
        return "Вкл"
    }

    /// Double из числового значения payload; JSON bool (CFBoolean) числом не считается.
    nonisolated static func pdOptionalDouble(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    /// Цветной бейдж для булева флага (зелёный когда защита включена).
    @MainActor
    private func pdToggleBadge(on: Bool?, onSymbol: String?, offSymbol: String?) -> NSView {
        guard let on else { return pdValueLabel(pdOnOff(nil)) }
        if on {
            return makeBadge(
                text: "Вкл",
                color: KrabEarTheme.Colors.success,
                tooltip: nil,
                symbol: onSymbol
            )
        }
        return makeBadge(
            text: "Выкл",
            color: KrabEarTheme.Colors.textDisabled,
            tooltip: nil,
            symbol: offSymbol
        )
    }

    /// NSBox separator (аналог приватного makeSeparator()).
    @MainActor
    private func pdSeparator() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        return separator
    }

    // MARK: - Парсинг payload (static, без MainActor)

    /// Нормализует last_event_ts: может прийти строкой, числом (epoch) или null.
    nonisolated static func pdTimestamp(_ value: Any?) -> String? {
        if let s = value as? String {
            return s.isEmpty ? nil : s
        }
        if let d = value as? Double {
            let date = Date(timeIntervalSince1970: d)
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            return fmt.string(from: date)
        }
        if let i = value as? Int {
            let date = Date(timeIntervalSince1970: Double(i))
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            return fmt.string(from: date)
        }
        return nil
    }
}
