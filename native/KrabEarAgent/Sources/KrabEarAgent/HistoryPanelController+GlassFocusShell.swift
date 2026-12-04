import AppKit
import ObjectiveC

nonisolated(unsafe) private var glassFocusShellKey: UInt8 = 0

/// Подключение каркаса «Стекло + Фокус» к окну панели (шаг G2b, спека экранов §1).
///
/// Ключ `KrabEar_UseGlassFocus` (по умолчанию выключен) выбирает каркас окна: прежний
/// `PanelShellView` или `GlassFocusShellView`. Разделы (`mainTabView`) переезжают в сцену
/// нового каркаса как есть — экраны переводятся по одному (G3–G8). Источник правды о
/// разделе по-прежнему `mainTabView`; новый каркас только зеркалит его, как боковая панель.
extension HistoryPanelController {
    static let glassFocusToggleIdentifier = NSUserInterfaceItemIdentifier("glass_focus_toggle")
    /// Честная подпись под переключателем.
    static let glassFocusToggleNote =
        "Пока только каркас окна: разделы переводятся на новый вид по одному. Переключается сразу."

    /// Новый каркас, если уже собран (собирается при первом включении и живёт до конца окна).
    var glassFocusShell: GlassFocusShellView? {
        objc_getAssociatedObject(self, &glassFocusShellKey) as? GlassFocusShellView
    }

    private func makeGlassFocusShell() -> GlassFocusShellView {
        if let existing = glassFocusShell { return existing }
        let raw = String(describing: mainTabView.selectedTabViewItem?.identifier ?? PanelTab.history.rawValue)
        let shell = GlassFocusShellView(tab: PanelTab.from(settingsValue: raw),
                                        status: currentGlassFocusStatus())
        shell.translatesAutoresizingMaskIntoConstraints = false
        // Выбор человеком — тем же единственным путём, что боковая панель прежнего вида.
        shell.onSelectTab = { [weak self] tab in self?.selectPanelTab(tab) }
        shell.onToggleTheme = { [weak self] in self?.toggleGlassFocusTheme() }
        // Списка действий ещё нет (G6) — кнопку не показываем, чтобы не было пустого нажатия.
        shell.isAllActionsAvailable = false
        objc_setAssociatedObject(self, &glassFocusShellKey, shell, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return shell
    }

    /// Ставит в окно каркас по ключу. Идемпотентно: повтор того же режима ничего не меняет.
    /// Зовётся из `setupUI` и после переключателя (на следующем витке run loop).
    func applyPanelShellMode() {
        guard let content = window?.contentView else { return }
        if GlassFocusPreferences.isEnabled() {
            let shell = makeGlassFocusShell()
            if shell.superview !== content {
                panelShell.removeFromSuperview()
                content.addSubview(shell)
                Self.pin(shell, to: content)
            }
            if mainTabView.superview !== shell.stageContentHost {
                mainTabView.removeFromSuperview()
                shell.stageContentHost.addSubview(mainTabView)
                Self.pin(mainTabView, to: shell.stageContentHost)
            }
            // NSTabView сам вставляет порядок фокуса выбранного раздела между собой и nextKeyView.
            shell.stageKeyViews = (first: mainTabView, last: mainTabView)
            applyGlassFocusAppearance()
            refreshGlassFocusStatus()
        } else {
            // Выключение нового вида: ответы, заказанные при нём, после повторного включения не свежи.
            if isGlassFocusShellInstalled { invalidateDictationStateRequests() }
            // Возвращаем разделу его прежний nextKeyView, а не ссылку в отсоединённый каркас.
            glassFocusShell?.stageKeyViews = nil
            glassFocusShell?.removeFromSuperview()
            if panelShell.superview !== content {
                content.addSubview(panelShell)
                Self.pin(panelShell, to: content)
                panelShell.header.installStatusView(globalStatusBar)
            }
            if mainTabView.superview !== panelShell.contentHost {
                mainTabView.removeFromSuperview()
                panelShell.contentHost.addSubview(mainTabView)
                Self.pin(mainTabView, to: panelShell.contentHost)
            }
            // Явная тема — только у нового вида; прежний живёт по системной.
            window?.appearance = nil
        }
        syncTabSelectorFromTabView()
    }

    private static func pin(_ view: NSView, to host: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    // MARK: Тема

    /// Кнопка темы: явная светлая/тёмная тема окна, выбор сохраняется (только интерфейс).
    func toggleGlassFocusTheme() {
        guard let window else { return }
        let dark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        GlassFocusPreferences.setAppearance(dark ? .light : .dark)
        applyGlassFocusAppearance()
    }

    func applyGlassFocusAppearance() {
        guard let window else { return }
        switch GlassFocusPreferences.appearance() {
        case .dark: window.appearance = NSAppearance(named: .darkAqua)
        case .light: window.appearance = NSAppearance(named: .aqua)
        case nil: window.appearance = nil
        }
    }

    // MARK: Статус

    /// Новый каркас сейчас в окне (а не просто собран когда-то).
    var isGlassFocusShellInstalled: Bool { glassFocusShell?.superview != nil }

    /// Статус каркаса из фазы записи — той же, что у карточки «Диктовка», — только свежей.
    func currentGlassFocusStatus(now: Date = Date()) -> GlassFocusStatus {
        GlassFocusStatus.projection(phase: dictationPhase, updatedAt: dictationPhaseUpdatedAt, now: now)
    }

    func refreshGlassFocusStatus() {
        glassFocusShell?.setStatus(currentGlassFocusStatus())
    }

    // MARK: Переключатель в «Настройки → Система»

    func makeGlassFocusToggle() -> NSButton {
        let toggle = NSButton(checkboxWithTitle: "", target: self, action: #selector(onUseGlassFocusChanged(_:)))
        toggle.setButtonType(.switch)
        toggle.identifier = Self.glassFocusToggleIdentifier
        toggle.state = GlassFocusPreferences.isEnabled() ? .on : .off
        toggle.setAccessibilityLabel("Новый вид «Стекло + Фокус»")
        toggle.toolTip = Self.glassFocusToggleNote
        return toggle
    }

    @objc func onUseGlassFocusChanged(_ sender: NSButton) {
        GlassFocusPreferences.setEnabled(sender.state == .on)
        // Переключатель сам лежит внутри mainTabView: переносим разделы на следующем витке,
        // не посреди его собственного action.
        DispatchQueue.main.async { [weak self] in self?.applyPanelShellMode() }
    }
}
