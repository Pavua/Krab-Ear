/*
 HistoryPanelController+AllSettings — секция «Все настройки».

 Требование владельца: всё, что настраивается, должно настраиваться из панели.
 Замер 02.09.2026 показал, что из 258 живых настроек панель редактирует 86 —
 остальные 162 существуют только в settings.json. Строить 162 контрола руками
 бессмысленно: настройки прибавляются быстрее, чем секции, и следующий
 `overlay_follow_cursor` появился бы тем же способом.

 Поэтому таблица строится ИЗ ОТВЕТА `get_settings`: новая настройка бэкенда
 появляется здесь сама, без правки Swift. Тип значения выбирает редактор —
 переключатель для булева, поле для числа и строки.

 🔴 Секреты (`*_key`, `*_token`, `*_password`, `*_dsn`, `*_secret`) показываются
 как «задано / не задано» и НИКОГДА не печатаются: `get_settings` отдаёт их
 значением `REDACTED`, и запись этой строки обратно затёрла бы живой ключ.
 Защита есть и на стороне бэкенда (он выбрасывает `REDACTED` из входящих
 params), но показывать звёздочки честнее, чем делать вид, что значение перед
 глазами.

 Секция сознательно свёрнута по умолчанию и наполняется при первом раскрытии:
 258 строк — заметная работа для AppKit, платить за неё при каждом открытии
 панели незачем.
 */

import AppKit

private enum AllSettingsAssocKeys {
    nonisolated(unsafe) static var searchField: UInt8 = 0
    nonisolated(unsafe) static var rowsStack: UInt8 = 0
    nonisolated(unsafe) static var rowIndex: UInt8 = 0
    nonisolated(unsafe) static var statusLabel: UInt8 = 0
    nonisolated(unsafe) static var loaded: UInt8 = 0
    nonisolated(unsafe) static var statusGeneration: UInt8 = 0
}

/// Одна строка таблицы: ключ, его view и текст для поиска.
private final class AllSettingsRow {
    let key: String
    let view: NSView
    let haystack: String
    var separator: NSView?
    init(key: String, view: NSView, haystack: String, separator: NSView? = nil) {
        self.key = key
        self.view = view
        self.haystack = haystack
        self.separator = separator
    }
}

extension HistoryPanelController {

    private var allSettingsRowsStack: NSStackView? {
        objc_getAssociatedObject(self, &AllSettingsAssocKeys.rowsStack) as? NSStackView
    }
    private var allSettingsStatusLabel: NSTextField? {
        objc_getAssociatedObject(self, &AllSettingsAssocKeys.statusLabel) as? NSTextField
    }

    /// Строка статуса одна на все ключи, а записи завершаются в любом порядке. Каждая запись
    /// забирает строку новым поколением; итог пишет только та, что начата последней, — иначе
    /// после двойного клика владелец видел итог первой записи, хотя последняя прошла.
    private var allSettingsStatusGeneration: Int {
        get { (objc_getAssociatedObject(self, &AllSettingsAssocKeys.statusGeneration) as? Int) ?? 0 }
        set {
            objc_setAssociatedObject(
                self, &AllSettingsAssocKeys.statusGeneration, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    /// «Сохраняю: key…» и поколение этой записи.
    private func beginAllSettingsWriteStatus(key: String) -> Int {
        allSettingsStatusGeneration += 1
        allSettingsStatusLabel?.stringValue = Self.allSettingsSavingStatus(key: key)
        return allSettingsStatusGeneration
    }

    /// Итог записи — только если после неё не начата более новая.
    private func finishAllSettingsWriteStatus(key: String, saved: Bool, generation: Int) {
        guard generation == allSettingsStatusGeneration else { return }
        allSettingsStatusLabel?.stringValue = Self.allSettingsSaveStatus(key: key, saved: saved)
    }

    /// Ключи, значение которых нельзя ни показывать, ни отправлять обратно.
    static func isSecretSettingKey(_ key: String) -> Bool {
        let k = key.lowercased()
        // Суффикса мало: `sentry_dsn_agent` оканчивается на `_agent`, а DSN —
        // это учётные данные целиком. Поэтому «dsn» ищем вхождением, остальное
        // по концу имени, чтобы не ловить `stt_hotkey_profile` и `token_budget_sec`.
        return k.hasSuffix("_key") || k.hasSuffix("_token") || k.hasSuffix("_password")
            || k.hasSuffix("_secret") || k.contains("_dsn") || k.contains("auth_token")
    }

    func buildAllSettingsSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "all_settings_table",
            title: "Все настройки",
            isExpanded: false,
            iconSymbol: "slider.horizontal.3"
        )
        let card = ThemeCardView()

        let searchField = NSSearchField()
        searchField.placeholderString = "Поиск по названию, ключу или группе"
        searchField.target = self
        searchField.action = #selector(onAllSettingsSearchChanged)
        searchField.sendsSearchStringImmediately = true
        objc_setAssociatedObject(
            self, &AllSettingsAssocKeys.searchField, searchField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        let reloadButton = ThemeSecondaryButton(
            title: "Обновить", target: self, action: #selector(onAllSettingsReload)
        )
        let statusLabel = NSTextField(labelWithString: "Раскройте секцию, чтобы загрузить список")
        statusLabel.font = KrabEarTheme.Typography.caption
        statusLabel.textColor = KrabEarTheme.Colors.textSecondary
        objc_setAssociatedObject(
            self, &AllSettingsAssocKeys.statusLabel, statusLabel, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        let header = NSStackView(views: [searchField, reloadButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = KrabEarTheme.Metrics.standard
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 2
        objc_setAssociatedObject(
            self, &AllSettingsAssocKeys.rowsStack, rowsStack, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        card.contentStackView.addArrangedSubview(header)
        card.contentStackView.addArrangedSubview(buildHFTokenEditor())
        card.contentStackView.addArrangedSubview(statusLabel)
        card.contentStackView.addArrangedSubview(rowsStack)
        section.contentStackView.addArrangedSubview(card)

        // Наполняем при первом раскрытии, а не при сборке панели.
        section.onExpandedChange = { [weak self] expanded in
            guard expanded else { return }
            self?.loadAllSettingsIfNeeded()
        }
        return section
    }

    // MARK: - Загрузка

    func loadAllSettingsIfNeeded() {
        let already = (objc_getAssociatedObject(self, &AllSettingsAssocKeys.loaded) as? Bool) ?? false
        guard !already else { return }
        objc_setAssociatedObject(self, &AllSettingsAssocKeys.loaded, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        reloadAllSettingsTable()
    }

    @objc func onAllSettingsReload() {
        reloadAllSettingsTable()
    }

    /// IPC строго off-main (AGENT-3: синхронный вызов на главном потоке = AppHang).
    private func reloadAllSettingsTable() {
        allSettingsStatusLabel?.stringValue = "Загружаю…"
        let ipc = ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? ipc.call(method: "get_settings", params: [:])
            let values = (response?["result"] as? [String: Any]) ?? [:]
            DispatchQueue.main.async {
                self?.rebuildAllSettingsRows(from: values)
            }
        }
    }

    private func rebuildAllSettingsRows(from values: [String: Any]) {
        guard let stack = allSettingsRowsStack else { return }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        
        let isCD = UserDefaults.standard.useClaudeDesignVariant
        stack.spacing = isCD ? KrabEarTheme.Metrics.tight : 2
        
        var rows: [AllSettingsRow] = []
        // `settings` — вложенное эхо всего словаря, не настройка: показывать его
        // строкой значило бы предложить редактировать сам ответ.
        for key in values.keys.sorted() where key != "settings" && key != "ok" {
            guard let row = makeAllSettingsRow(key: key, value: values[key], isCD: isCD) else { continue }
            if isCD {
                let sep = cdMakeSeparator()
                row.separator = sep
                stack.addArrangedSubview(sep)
            }
            rows.append(row)
            stack.addArrangedSubview(row.view)
        }
        objc_setAssociatedObject(self, &AllSettingsAssocKeys.rowIndex, rows, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        allSettingsStatusLabel?.stringValue = "Настроек: \(rows.count)"
        applyAllSettingsFilter()
    }

    private func makeAllSettingsRow(key: String, value: Any?, isCD: Bool) -> AllSettingsRow? {
        let control: NSView
        if Self.isSecretSettingKey(key) {
            let text = (value as? String) ?? ""
            let isSet = !text.isEmpty
            let label = NSTextField(labelWithString: isSet ? "задано" : "не задано")
            label.textColor = isSet ? KrabEarTheme.Colors.accent : KrabEarTheme.Colors.textSecondary
            label.font = KrabEarTheme.Typography.caption
            control = label
        } else if let flag = value as? Bool {
            let toggle = NSButton(checkboxWithTitle: "", target: self, action: #selector(onAllSettingsToggle(_:)))
            toggle.state = flag ? .on : .off
            toggle.identifier = NSUserInterfaceItemIdentifier(key)
            control = toggle
        } else if value is NSNumber || value is String {
            let field = NSTextField(string: String(describing: value ?? ""))
            field.identifier = NSUserInterfaceItemIdentifier(key)
            field.target = self
            field.action = #selector(onAllSettingsFieldCommitted(_:))
            field.widthAnchor.constraint(equalToConstant: 220).isActive = true
            control = field
        } else {
            // Списки и словари редактировать построчно нечем — показываем как есть.
            let label = NSTextField(labelWithString: String(describing: value ?? "—"))
            label.font = KrabEarTheme.Typography.caption
            label.textColor = KrabEarTheme.Colors.textSecondary
            label.lineBreakMode = .byTruncatingTail
            label.widthAnchor.constraint(equalToConstant: 220).isActive = true
            control = label
        }
        
        let desc = SettingsGlossary.lookup(key)
        let labelView = makeAllSettingsLabelView(desc: desc, key: key, isCD: isCD)
        let view = makeAllSettingsRowView(labelView: labelView, control: control, isCD: isCD)

        let haystack = "\(key) \(desc.titleRU) \(desc.groupRU) \(desc.descriptionRU ?? "")".lowercased()
        return AllSettingsRow(key: key, view: view, haystack: haystack)
    }

    /// Формирует двухстрочный заголовок настройки: русское название (primary) + IPC-ключ и категория (caption).
    @MainActor
    private func makeAllSettingsLabelView(desc: SettingDescriptor, key: String, isCD: Bool) -> NSView {
        let titleLabel = NSTextField(labelWithString: desc.titleRU)
        // P3: CD-хардкод 12pt → токен темы (тот же маппинг, что в P2-правках
        // STTEnginesPicker/WebhookManager: 12pt medium ≡ captionMedium).
        titleLabel.font = isCD ? KrabEarTheme.Typography.captionMedium : KrabEarTheme.Typography.body
        titleLabel.textColor = KrabEarTheme.Colors.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        if let tip = desc.descriptionRU, !tip.isEmpty {
            titleLabel.toolTip = tip
        }

        let captionLabel = NSTextField(labelWithString: "\(key) — \(desc.groupRU)")
        captionLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        captionLabel.textColor = KrabEarTheme.Colors.textSecondary
        captionLabel.lineBreakMode = .byTruncatingTail
        if let tip = desc.descriptionRU, !tip.isEmpty {
            captionLabel.toolTip = tip
        }

        let stack = NSStackView(views: [titleLabel, captionLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return stack
    }

    /// Собирает строку настройки с выравниванием: метка слева, спейсер, контрол справа.
    @MainActor
    private func makeAllSettingsRowView(labelView: NSView, control: NSView, isCD: Bool) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setAccessibilityElement(false)

        let row = NSStackView(views: [labelView, spacer, control])
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = KrabEarTheme.Metrics.standard
        if isCD {
            row.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        } else {
            row.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        }
        return row
    }

    // MARK: - Поиск

    @objc func onAllSettingsSearchChanged() {
        applyAllSettingsFilter()
    }

    private func applyAllSettingsFilter() {
        guard let rows = objc_getAssociatedObject(self, &AllSettingsAssocKeys.rowIndex) as? [AllSettingsRow]
        else { return }
        let field = objc_getAssociatedObject(self, &AllSettingsAssocKeys.searchField) as? NSSearchField
        let query = (field?.stringValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        var shownRows: [AllSettingsRow] = []
        for row in rows {
            let visible = query.isEmpty || row.haystack.contains(query)
            row.view.isHidden = !visible
            row.separator?.isHidden = true // hide all initially
            if visible { shownRows.append(row) }
        }
        
        for (index, row) in shownRows.enumerated() {
            if index > 0 {
                row.separator?.isHidden = false
            }
        }
        
        if !query.isEmpty {
            allSettingsStatusLabel?.stringValue = "Найдено: \(shownRows.count) из \(rows.count)"
        } else {
            allSettingsStatusLabel?.stringValue = "Настроек: \(rows.count)"
        }
    }

    // MARK: - Запись

    @objc func onAllSettingsToggle(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue, !isSyncingSettings else { return }
        // Таблицы нет в syncSettingsControls: при отказе тумблер возвращаем сами,
        // итог в строке статуса — только по подтверждённой записи (как у полей).
        let attempted = sender.state
        let generation = beginAllSettingsWriteStatus(key: key)
        applySettingsPatchOrRevert(
            [key: attempted == .on],
            stillShowsAttempt: { [weak sender] in sender?.state == attempted },
            revert: { [weak sender] _ in sender?.state = attempted == .on ? .off : .on },
            completion: { [weak self] saved in
                self?.finishAllSettingsWriteStatus(key: key, saved: saved, generation: generation)
            }
        )
    }

    /// Тип значения сохраняем: строковое поле для числовой настройки вернуло бы
    /// строку, и валидатор бэкенда либо отверг бы её, либо записал бы текст в
    /// числовое поле.
    @objc func onAllSettingsFieldCommitted(_ sender: NSTextField) {
        guard let key = sender.identifier?.rawValue, !isSyncingSettings else { return }
        let raw = sender.stringValue.trimmingCharacters(in: .whitespaces)
        let patched: Any
        if let intValue = Int(raw) {
            patched = intValue
        } else if let doubleValue = Double(raw) {
            patched = doubleValue
        } else {
            patched = raw
        }
        // «Сохранено» — только по подтверждённой записи: applySettingsPatch пишет
        // «выстрелил и забыл», и статус врал, даже если бэкенд значение отверг.
        let generation = beginAllSettingsWriteStatus(key: key)
        applySettingsPatchConfirmed([key: patched]) { [weak self] saved in
            self?.finishAllSettingsWriteStatus(key: key, saved: saved, generation: generation)
        }
    }

    static func allSettingsSavingStatus(key: String) -> String { "Сохраняю: \(key)…" }

    /// Итог для владельца: «Сохранено» только при подтверждении, иначе — честный отказ.
    static func allSettingsSaveStatus(key: String, saved: Bool) -> String {
        saved ? "Сохранено: \(key)" : "Не сохранено: \(key) — бэкенд не подтвердил запись"
    }

#if DEBUG
    /// Тест-хук: статусная строка без построения секции (сборка секции зовёт IPC).
    func installAllSettingsStatusLabelForTest(_ label: NSTextField) {
        objc_setAssociatedObject(self, &AllSettingsAssocKeys.statusLabel, label, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
#endif

    // MARK: - CD Builders

    @MainActor
    func cdBuildAllSettingsSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_all_settings_table",
            title: "Все настройки",
            isExpanded: false
        )
        let card = CDSettingsCardView()

        let searchField = NSSearchField()
        // P3: CD-вариант ищет по тому же haystack, что и Gemini (название + ключ
        // + группа), поэтому «Поиск по ключу» — ложь. Смысл поиска не меняем,
        // выравниваем только формулировку с основной веткой.
        searchField.placeholderString = "Поиск по названию, ключу или группе"
        searchField.target = self
        searchField.action = #selector(onAllSettingsSearchChanged)
        searchField.sendsSearchStringImmediately = true
        objc_setAssociatedObject(
            self, &AllSettingsAssocKeys.searchField, searchField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        let reloadButton = ThemeSecondaryButton(
            title: "Обновить", target: self, action: #selector(onAllSettingsReload)
        )
        
        let headerRow = NSStackView(views: [searchField, reloadButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = KrabEarTheme.Metrics.standard
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        
        let statusLabel = NSTextField(labelWithString: "Раскройте секцию, чтобы загрузить список")
        statusLabel.font = KrabEarTheme.Typography.caption
        statusLabel.textColor = KrabEarTheme.Colors.textSecondary
        objc_setAssociatedObject(
            self, &AllSettingsAssocKeys.statusLabel, statusLabel, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        // P3: CD-ветка держит ритм Metrics.tight (rebuildAllSettingsRows уже
        // ставит tight при загрузке — стартовое значение обязано совпадать,
        // иначе до первой загрузки виден другой интервал).
        rowsStack.spacing = KrabEarTheme.Metrics.tight
        objc_setAssociatedObject(
            self, &AllSettingsAssocKeys.rowsStack, rowsStack, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )

        card.contentStackView.addArrangedSubview(headerRow)
        card.contentStackView.addArrangedSubview(buildHFTokenEditor())
        card.contentStackView.addArrangedSubview(statusLabel)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(rowsStack)

        section.contentStackView.addArrangedSubview(card)

        section.onExpandedChange = { [weak self] expanded in
            guard expanded else { return }
            self?.loadAllSettingsIfNeeded()
        }
        
        return section
    }

}
