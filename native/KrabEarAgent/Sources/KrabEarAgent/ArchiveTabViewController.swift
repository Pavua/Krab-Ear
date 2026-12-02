import AppKit

/// Контроллер вкладки «Архив».
/// Выполнен с использованием Liquid Glass aesthetic (через KrabEarTheme).
/// Component Hierarchy:
/// - NSView (view)
///   - NSStackView (mainStack, vertical)
///     - NSStackView (statsBar, horizontal)
///       - NSTextField (statsLabel: "N записей | X MB | старейшая: DD.MM")
///       - NSView (spacer)
///     - NSTextField (noticeLabel: итог восстановления / сбой обновления)
///     - NSScrollView (tableScroll)
///       - NSTableView (tableView) -> NSTableCellView -> NSStackView (row content)
///   - PanelStateView (stateView, по центру вкладки): «Загружаю архив…» / «Архив пуст» /
///     «Недоступно в приватном режиме» / «Не удалось загрузить архив» + «Повторить»
final class ArchiveTabViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    
    // UI Components
    private let mainStack = NSStackView()
    private let statsBar = NSStackView()
    // Wave 621/658 (AGENT-J): no dangerous Unicode glyphs in NSTextField(labelWithString:)
    // Use " | " separator instead of the bullet glyph (U+2022) which triggers CoreText hang.
    private let statsLabel = NSTextField(labelWithString: "0 записей | 0 MB | старейшая: --.--")
    
    private let tableScroll = NSScrollView()
    private let tableView = NSTableView()
    
    private let stateView = PanelStateView()
    
    // State
    var isPrivacyModeEnabled: Bool = false {
        didSet { updateVisibility() }
    }
    
    var archivedItems: [HistoryItem] = [] {
        didSet {
            tableView.reloadData()
            updateStatsBar()
            updateVisibility()
        }
    }
    
    typealias HistoryItem = ArchivedEntry

    /// Фаза загрузки списка. До первого ответа архив не «пуст», а грузится; сбой первой
    /// загрузки — ошибка с «Повторить», а не «Архив пуст». Сбой после успешной загрузки
    /// оставляет прежний список и говорит об этом строкой уведомления.
    private enum LoadPhase { case notLoaded, failed, loaded }
    private var loadPhase: LoadPhase = .notLoaded

    /// Канал IPC (задаёт HistoryPanelController). Без него вкладка не пытается грузить архив.
    var ipcProvider: (() -> IPCClient?)?
    /// Поколение запроса списка: опоздавший ответ предыдущего reload() не затирает свежий.
    private var loadGeneration = 0
    /// Записи, чьё восстановление уже идёт (защита от двойного клика).
    private(set) var restoringIDs = Set<String>()
    private var ledger = ArchiveWarningLedger()
    private var transientMessage: String?
    private let noticeLabel = NSTextField(labelWithString: "")

    init() {
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func loadView() {
        self.view = NSView()
        self.view.wantsLayer = true
        
        setupComponentHierarchy()
        applyTokensAndRoles()
        updateVisibility()
    }
    
    private func setupComponentHierarchy() {
        mainStack.orientation = .vertical
        // По умолчанию стек центрирует детей: строки со своей шириной висели посередине.
        mainStack.alignment = .leading
        mainStack.spacing = KrabEarTheme.Metrics.standard
        mainStack.edgeInsets = NSEdgeInsets(
            top: KrabEarTheme.Metrics.comfortable,
            left: KrabEarTheme.Metrics.comfortable,
            bottom: KrabEarTheme.Metrics.comfortable,
            right: KrabEarTheme.Metrics.comfortable
        )
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mainStack)
        
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: view.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            mainStack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        
        // Stats bar
        statsBar.orientation = .horizontal
        statsBar.spacing = KrabEarTheme.Metrics.standard
        statsBar.addArrangedSubview(statsLabel)
        
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statsBar.addArrangedSubview(spacer)
        
        mainStack.addArrangedSubview(statsBar)

        // Строка состояния: итог восстановления / предупреждение / ошибка загрузки.
        noticeLabel.isHidden = true
        noticeLabel.lineBreakMode = .byWordWrapping
        noticeLabel.maximumNumberOfLines = 6
        mainStack.addArrangedSubview(noticeLabel)
        
        // TableView
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false
        
        tableView.dataSource = self
        tableView.delegate = self
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.style = .plain
        // Текст строки 15 pt + отступы 8 pt не помещается в штатные 24 pt: строка считает высоту сама.
        tableView.usesAutomaticRowHeights = true
        tableView.rowHeight = 36
        tableView.setAccessibilityLabel("Архив записей")
        
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ArchiveColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        
        tableScroll.documentView = tableView
        mainStack.addArrangedSubview(tableScroll)

        // Все строки — на ширину контента (окно минус поля стека).
        let inset = 2 * KrabEarTheme.Metrics.comfortable
        NSLayoutConstraint.activate([statsBar, noticeLabel, tableScroll].map {
            $0.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -inset)
        })

        // Состояние «загрузка / пусто / приватность / ошибка» — по центру вкладки, не шире её полей.
        // Центр по самой вкладке, не по таблице: скрытая таблица отцеплена от стека.
        stateView.translatesAutoresizingMaskIntoConstraints = false
        stateView.onAction = { [weak self] in self?.reload() }
        view.addSubview(stateView)
        NSLayoutConstraint.activate([
            stateView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stateView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stateView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -2 * inset),
        ])
    }

    private func applyTokensAndRoles() {
        // Typography
        statsLabel.font = NSFont.systemFont(ofSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .medium).tabular()
        statsLabel.textColor = KrabEarTheme.Colors.textSecondary
    }
    
    private func updateVisibility() {
        let state: PanelStateView.State
        if isPrivacyModeEnabled {
            state = .message(symbol: "lock.fill", title: "Недоступно в приватном режиме", detail: nil, actionTitle: nil)
        } else {
            switch loadPhase {
            case .notLoaded:
                state = .loading("Загружаю архив…")
            case .failed:
                state = .message(symbol: "exclamationmark.triangle", title: "Не удалось загрузить архив",
                                 detail: "Krab Ear не ответил. Проверьте, что он запущен, и повторите.",
                                 actionTitle: "Повторить")
            case .loaded:
                state = archivedItems.isEmpty
                    ? .message(symbol: "archivebox", title: "Архив пуст", detail: nil, actionTitle: nil)
                    : .hidden
            }
        }
        stateView.show(state)
        let showList = state == .hidden
        tableScroll.isHidden = !showList
        statsBar.isHidden = !showList
    }
    
    private func updateStatsBar() {
        guard !archivedItems.isEmpty else { return }
        
        let totalBytes = archivedItems.reduce(0) { $0 + $1.sizeBytes }
        let mb = Double(totalBytes) / 1024.0 / 1024.0
        
        let oldest = archivedItems.min(by: { $0.date < $1.date })?.date
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM"
        let oldestStr = oldest != nil ? formatter.string(from: oldest!) : "--.--"
        
        // Без U+2022: этот глиф вешает CoreText (Wave 621/658), разделитель — " | ".
        let mbText = String(format: "%.1f", mb)
        statsLabel.stringValue = "\(archivedItems.count) записей | \(mbText) MB | старейшая: \(oldestStr)"
        // «|» VoiceOver читает как символ: для слуха — те же факты через запятую.
        statsLabel.setAccessibilityLabel("Архив: \(archivedItems.count) записей, \(mbText) МБ, старейшая \(oldestStr)")
    }
    
    // MARK: - NSTableViewDataSource & Delegate
    
    func numberOfRows(in tableView: NSTableView) -> Int {
        return archivedItems.count
    }
    
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = archivedItems[row]
        let cellID = NSUserInterfaceItemIdentifier("ArchiveCell")
        
        var cell = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView
        if cell == nil {
            cell = NSTableCellView()
            cell?.identifier = cellID
            
            let stack = NSStackView()
            stack.orientation = .horizontal
            stack.spacing = KrabEarTheme.Metrics.standard
            stack.alignment = .centerY
            stack.translatesAutoresizingMaskIntoConstraints = false
            
            // Color Role: Archived Item -> muted text, greyed background
            stack.wantsLayer = true
            stack.layer?.backgroundColor = KrabEarTheme.Colors.cardBackground.cgColor
            stack.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
            
            let label = NSTextField(labelWithString: "")
            label.font = KrabEarTheme.Typography.bodyLarge
            label.textColor = KrabEarTheme.Colors.textSecondary // Muted role
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            
            // Button "Восстановить"
            let unarchiveButton = NSButton(title: "Восстановить", target: self, action: #selector(onUnarchiveClicked(_:)))
            unarchiveButton.bezelStyle = .inline
            unarchiveButton.controlSize = .small
            
            stack.addArrangedSubview(label)
            stack.addArrangedSubview(unarchiveButton)
            
            cell?.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: cell!.topAnchor, constant: 4),
                stack.leadingAnchor.constraint(equalTo: cell!.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: cell!.trailingAnchor, constant: -8),
                stack.bottomAnchor.constraint(equalTo: cell!.bottomAnchor, constant: -4)
            ])
            
            // Tag label for later update
            label.tag = 100
        }
        
        if let stack = cell?.subviews.first as? NSStackView,
           let label = stack.viewWithTag(100) as? NSTextField {
            label.stringValue = item.text
            
            // Кнопка привязана к ID записи, а не к номеру строки: после обновления списка строки сдвигаются.
            if let button = stack.arrangedSubviews.last as? NSButton {
                button.identifier = NSUserInterfaceItemIdentifier(item.id)
                // Одинаковые «Восстановить» на слух неразличимы: подпись называет запись.
                button.setAccessibilityLabel("Восстановить запись: \(item.text.prefix(80))")
                button.isEnabled = !restoringIDs.contains(item.id)
            }
        }
        
        return cell
    }
    
    @objc private func onUnarchiveClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, !id.isEmpty else { return }
        restore(id: id)
    }

    // MARK: - Загрузка и восстановление (IPC вне main: sync read() на main = AppHang)

    /// Перечитывает архив. Вызывается при показе вкладки и после восстановления.
    /// Не гейтится кэш-флагом приватности: решает backend (`privacy_mode_active`),
    /// иначе выключение приватности после блокировки не сняло бы заглушку (ревью #2283).
    func reload() {
        // Без канала запроса не будет: фазу не трогаем, иначе «Загружаю архив…» навсегда.
        guard let ipc = ipcProvider?() else { return }
        if loadPhase == .failed {
            loadPhase = .notLoaded  // «Повторить»: снова «загружаю», а не прежняя ошибка
            updateVisibility()
        }
        loadGeneration += 1
        let generation = loadGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? ipc.call(method: "list_archived", params: ["limit": 500], timeoutSec: 5)
            DispatchQueue.main.async {
                guard let self, generation == self.loadGeneration else { return }
                self.apply(listOutcome: ArchiveListDecoder.decode(response))
            }
        }
    }

    func apply(listOutcome: ArchiveListOutcome) {
        switch listOutcome {
        case .items(let entries):
            loadPhase = .loaded
            isPrivacyModeEnabled = false
            archivedItems = entries
            ledger.reconcile(archiveIDs: Set(entries.map { $0.id }))
        case .privacyBlocked:
            loadPhase = .loaded
            isPrivacyModeEnabled = true
            archivedItems = []
            ledger.reset()
            transientMessage = nil
        case .unavailable:
            if loadPhase == .loaded {
                transientMessage = "Не удалось загрузить архив. Показан прежний список."
            } else {
                loadPhase = .failed  // прежнего списка нет: блок ошибки с «Повторить»
                updateVisibility()
            }
        }
        updateNotice()
    }

    func restore(id: String) {
        guard !restoringIDs.contains(id), let ipc = ipcProvider?() else { return }
        restoringIDs.insert(id)
        tableView.reloadData()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? ipc.call(method: "unarchive_items", params: ["item_ids": [id]], timeoutSec: 15)
            DispatchQueue.main.async {
                self?.finishRestore(id: id, response: response)
            }
        }
    }

    /// Только для тестов: пометить запись «восстанавливается» без IPC.
    func beginRestoreForTesting(id: String) {
        restoringIDs.insert(id)
        tableView.reloadData()
    }

    /// Завершение восстановления на main: снимает «в процессе» и перерисовывает таблицу
    /// независимо от того, удастся ли следующий `list_archived` (иначе при сбое списка
    /// кнопка остаётся серой и повтор невозможен — ревью Codex #2283).
    func finishRestore(id: String, response: [String: Any]?) {
        restoringIDs.remove(id)
        tableView.reloadData()
        apply(restoreOutcome: ArchiveRestoreDecoder.decode(response, requested: [id]))
        reload()
    }

    func apply(restoreOutcome: ArchiveRestoreOutcome) {
        ledger.record(restoreOutcome)
        switch restoreOutcome {
        case .complete(let restored):
            transientMessage = "Восстановлено записей: \(restored.count)."
        case .partial, .archiveNotUpdated:
            transientMessage = nil  // предупреждение строится из реестра по ID
        case .incomplete(_, let reason):
            transientMessage = "Backend сообщил о неполном восстановлении (\(reason)). Проверьте историю и список архива."
        case .rejected(let reason):
            transientMessage = "Восстановление отклонено (\(reason))."
        case .unknown:
            transientMessage = "Нет подтверждения восстановления от backend. Проверьте список."
        }
        updateNotice()
    }

    private func updateNotice() {
        if !ledger.isClear {
            func preview(_ set: Set<String>) -> String {
                set.sorted().prefix(3).map { String($0.prefix(8)) }.joined(separator: ", ")
            }
            var lines: [String] = []
            if !ledger.unresolved.isEmpty {
                lines.append("Не восстановлено записей: \(ledger.unresolved.count) (\(preview(ledger.unresolved))). Они остались в архиве, повторите попытку.")
            }
            if !ledger.staleInArchive.isEmpty {
                lines.append("Возвращено в историю, но архив не обновлён: \(ledger.staleInArchive.count) (\(preview(ledger.staleInArchive))). Повторите «Восстановить» до перезапуска backend; после перезапуска повтор может создать дубль.")
            }
            noticeLabel.stringValue = lines.joined(separator: "\n")
            noticeLabel.isHidden = false
        } else if let message = transientMessage {
            noticeLabel.stringValue = message
            noticeLabel.isHidden = false
        } else {
            noticeLabel.stringValue = ""
            noticeLabel.isHidden = true
        }
    }

    /// Для тестов: текущий текст строки состояния и видимость.
    var noticeTextForTesting: String? { noticeLabel.isHidden ? nil : noticeLabel.stringValue }
}
