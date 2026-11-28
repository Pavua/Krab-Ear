/*
 SettingsTabView — раздел «Настройки» (редизайн 2026-11, PR 5b; план
 docs/design/PR5_SETTINGS_PLAN_2026-11.md §3, вариант B).

 Принципы:
  - Только представление: секции, их контролы, target/action и IPC строит
    HistoryPanelController.applyVisualTheme() и кладёт стек настроек в `contentColumn`.
  - Навигация по семи группам владельца: на узком разделе — выпадающий список сверху,
    от 720 pt — список групп слева (300 pt). Переключение — видимостью двух уже
    привязанных контейнеров и сменой заранее созданных констрейнтов внутри одного
    родителя (без перевешивания между родителями), с гистерезисом.
  - Выбранная группа видна не только цветом: полоса слева + жирное начертание,
    VoiceOver озвучивает «выбрано».
  - Выбор группы хранится локально в UserDefaults, без бэкенда; программный выбор
    (восстановление, тесты) не сохраняется.
*/

import AppKit

// MARK: - Строка списка групп

@MainActor
final class SettingsGroupRow: NSView {
    let group: SettingsGroup
    var onClick: ((SettingsGroup) -> Void)?

    private let label = NSTextField(labelWithString: "")
    private let accentBar = NSView()
    private(set) var isSelected = false

    static let height: CGFloat = 36

    var isAccentBarVisible: Bool { !accentBar.isHidden }
    var isTitleBold: Bool { label.font?.fontDescriptor.symbolicTraits.contains(.bold) == true }
    var titleFontSize: CGFloat { label.font?.pointSize ?? 0 }
    /// Тесты: сжато ли поле заголовка уже его естественной ширины (то есть с многоточием).
    var isTitleCompressed: Bool { label.frame.width + 0.5 < label.intrinsicContentSize.width }

    init(group: SettingsGroup) {
        self.group = group
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = KrabEarTheme.Metrics.chipCornerRadius + 2
        layer?.cornerCurve = .continuous

        label.stringValue = group.title
        label.textColor = KrabEarTheme.Colors.textPrimary
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(250), for: .horizontal)

        accentBar.wantsLayer = true
        accentBar.layer?.cornerRadius = 1.5
        accentBar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(accentBar)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            accentBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            accentBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3),
            accentBar.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: KrabEarTheme.Metrics.comfortable),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -KrabEarTheme.Metrics.standard),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(group.title)
        toolTip = group.title
        applyState()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    /// Видимый фокус клавиатуры: рамка вокруг выбранной строки (форма, не только цвет).
    var showsKeyboardFocus = false {
        didSet {
            guard showsKeyboardFocus != oldValue else { return }
            applyColors()
        }
    }

    var isKeyboardFocusRingVisible: Bool { (layer?.borderWidth ?? 0) > 0 }

    func setSelected(_ selected: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        applyState()
    }

    func refreshTypography() { applyState() }

    private func applyState() {
        // Не только цвет: полоса слева + жирное начертание у выбранной группы.
        label.font = isSelected
            ? .systemFont(ofSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .bold)
            : KrabEarTheme.Typography.bodyLarge
        accentBar.isHidden = !isSelected
        setAccessibilitySelected(isSelected)
        applyColors()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { applyColors() }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                : NSColor.clear.cgColor
            accentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            let focused = showsKeyboardFocus && isSelected
            layer?.borderWidth = focused ? 2 : 0
            layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Клик по подписи — тоже клик по строке.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    /// Клик мышью (не программный выбор и не VoiceOver): раздел отдаёт фокус списку групп.
    var onMouseSelect: (() -> Void)?

    /// Клик по строке в неактивной панели сразу выбирает группу, а не только активирует окно.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onMouseSelect?()
        onClick?(group)
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?(group)
        return true
    }

    /// Для тестов: тот же путь, что клик пользователя.
    func simulateClick() { onClick?(group) }
}

// MARK: - Раздел «Настройки»

@MainActor
final class SettingsTabView: NSView {
    enum NavigatorMode { case top, side }

    static let selectedGroupDefaultsKey = "KrabEar_SettingsGroup"
    /// 300, а не 220 из плана: при 220 жирные «Голосовой ассистент и звонки» и
    /// «Безопасность и приватность» обрезались многоточием (PNG 5b).
    static let sideListWidth: CGFloat = 300
    static let listGap: CGFloat = 16
    static let topBarHeight: CGFloat = 44
    static let contentMaxWidth: CGFloat = 760
    static let contentInset: CGFloat = 12

    private(set) var mode: NavigatorMode = .top
    private(set) var selectedGroup: SettingsGroup
    private(set) var rows: [SettingsGroupRow] = []

    /// Узкий раздел: выпадающий список групп сверху.
    let topBar = NSView()
    let groupPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Широкий раздел: список групп слева.
    let sideList = SettingsGroupListView()
    let scrollView = NSScrollView()
    /// Сюда контроллер кладёт стек настроек (settingsBar или settingsBarCD).
    let contentColumn = NSStackView()

    private let documentView = NSView()
    private let rowsStack = NSStackView()
    private let defaults: UserDefaults
    private var groupViews: [SettingsGroup: [NSView]] = [:]
    private var topConstraints: [NSLayoutConstraint] = []
    private var sideConstraints: [NSLayoutConstraint] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedGroup = defaults.string(forKey: Self.selectedGroupDefaultsKey)
            .flatMap(SettingsGroup.init(rawValue:)) ?? .dictation
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        buildTopBar()
        buildSideList()
        buildScroll()
        buildModeConstraints()
        applySelection()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    // MARK: Сборка

    private func buildTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)
        groupPopUp.translatesAutoresizingMaskIntoConstraints = false
        groupPopUp.font = KrabEarTheme.Typography.bodyLarge
        groupPopUp.controlSize = .large
        groupPopUp.addItems(withTitles: SettingsGroup.allCases.map(\.title))
        groupPopUp.target = self
        groupPopUp.action = #selector(groupPopUpChanged(_:))
        groupPopUp.setAccessibilityLabel("Группа настроек")
        topBar.addSubview(groupPopUp)
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: Self.topBarHeight),
            groupPopUp.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: Self.contentInset),
            groupPopUp.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            groupPopUp.trailingAnchor.constraint(lessThanOrEqualTo: topBar.trailingAnchor, constant: -Self.contentInset),
        ])
    }

    private func buildSideList() {
        sideList.translatesAutoresizingMaskIntoConstraints = false
        sideList.setAccessibilityElement(true)
        sideList.setAccessibilityRole(.group)
        sideList.setAccessibilityLabel("Группы настроек")
        sideList.onStep = { [weak self] delta in self?.step(delta) }
        sideList.onActivate = { [weak self] in
            guard let self else { return }
            self.userSelected(self.selectedGroup)
        }
        sideList.onFocusChange = { [weak self] focused in
            self?.rows.forEach { $0.showsKeyboardFocus = focused }
        }
        addSubview(sideList)
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = KrabEarTheme.Metrics.tight
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        sideList.addSubview(rowsStack)
        for group in SettingsGroup.allCases {
            let row = SettingsGroupRow(group: group)
            row.onClick = { [weak self] g in self?.userSelected(g) }
            row.onMouseSelect = { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self.sideList)
            }
            rows.append(row)
            rowsStack.addArrangedSubview(row)
            // Явная ширина строки (урок #2240): NSStackView иначе центрирует по intrinsic.
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            sideList.topAnchor.constraint(equalTo: topAnchor),
            sideList.leadingAnchor.constraint(equalTo: leadingAnchor),
            sideList.bottomAnchor.constraint(equalTo: bottomAnchor),
            sideList.widthAnchor.constraint(equalToConstant: Self.sideListWidth),
            rowsStack.topAnchor.constraint(equalTo: sideList.topAnchor, constant: Self.contentInset),
            rowsStack.leadingAnchor.constraint(equalTo: sideList.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: sideList.trailingAnchor),
        ])
    }

    private func buildScroll() {
        let clip = FlippedClipView()
        clip.drawsBackground = false
        scrollView.contentView = clip
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        contentColumn.orientation = .vertical
        contentColumn.alignment = .leading
        contentColumn.spacing = KrabEarTheme.Metrics.relaxed
        contentColumn.translatesAutoresizingMaskIntoConstraints = false
        contentColumn.setHuggingPriority(.required, for: .vertical)
        documentView.addSubview(contentColumn)

        let inset = Self.contentInset
        // Заполнение ширины — приоритет 490 (ниже windowSizeStayPut): содержимое не распирает окно.
        let fill = contentColumn.widthAnchor.constraint(equalTo: documentView.widthAnchor, constant: -2 * inset)
        fill.priority = NSLayoutConstraint.Priority(490)
        NSLayoutConstraint.activate([
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.widthAnchor.constraint(equalTo: clip.widthAnchor),
            contentColumn.topAnchor.constraint(equalTo: documentView.topAnchor, constant: inset),
            contentColumn.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -inset),
            contentColumn.centerXAnchor.constraint(equalTo: documentView.centerXAnchor),
            contentColumn.leadingAnchor.constraint(greaterThanOrEqualTo: documentView.leadingAnchor, constant: inset),
            contentColumn.widthAnchor.constraint(lessThanOrEqualToConstant: Self.contentMaxWidth),
            fill,
        ])
    }

    private func buildModeConstraints() {
        topConstraints = [
            scrollView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: KrabEarTheme.Metrics.tight),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
        ]
        sideConstraints = [
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: sideList.trailingAnchor, constant: Self.listGap),
        ]
        NSLayoutConstraint.activate(topConstraints)
        topBar.isHidden = false
        sideList.isHidden = true
    }

    // MARK: Режим навигатора

    /// Порог 720 pt ширины раздела с гистерезисом: вниз — только ниже 700.
    static func mode(forWidth width: CGFloat, current: NavigatorMode) -> NavigatorMode {
        switch current {
        case .top: return width >= 720 ? .side : .top
        case .side: return width < 700 ? .top : .side
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width > 0 else { return }
        setMode(Self.mode(forWidth: newSize.width, current: mode))
    }

    private func setMode(_ newMode: NavigatorMode) {
        guard newMode != mode else { return }
        mode = newMode
        // Сначала снимаем старый набор, потом ставим новый: иначе два top/leading
        // у scrollView на миг активны вместе (конфликт констрейнтов).
        if newMode == .side {
            NSLayoutConstraint.deactivate(topConstraints)
            NSLayoutConstraint.activate(sideConstraints)
        } else {
            NSLayoutConstraint.deactivate(sideConstraints)
            NSLayoutConstraint.activate(topConstraints)
        }
        // Фокус навигатора переезжает вместе с ним. Порядок важен: запомнить
        // ответчика ДО смены видимости (скрытие сбрасывает firstResponder),
        // показать входящий навигатор, передать фокус, и только потом скрыть исходящий.
        let responder = window?.firstResponder
        let hadNavigatorFocus = responder === sideList || responder === groupPopUp
        let incoming: NSView = newMode == .side ? sideList : topBar
        let outgoing: NSView = newMode == .side ? topBar : sideList
        incoming.isHidden = false
        if hadNavigatorFocus, let window {
            let target: NSView = newMode == .side ? sideList : groupPopUp
            if !window.makeFirstResponder(target) {
                // Цель отказалась: не оставляем фокус на навигаторе, который сейчас скроем.
                window.makeFirstResponder(nil)
            }
        }
        outgoing.isHidden = true
    }

    // MARK: Выбор группы

    /// Секции и заголовки каждой группы: показывается только выбранная.
    func setGroupViews(_ map: [SettingsGroup: [NSView]]) {
        groupViews = map
        applyFilter()
    }

    /// PR 5c: навигатор собран один раз — шрифты обновляются после смены «Размера текста».
    func refreshTypography() {
        rows.forEach { $0.refreshTypography() }
        groupPopUp.font = KrabEarTheme.Typography.bodyLarge
    }

    /// Программный выбор (восстановление, тесты): не сохраняется.
    func select(_ group: SettingsGroup) {
        selectedGroup = group
        applySelection()
    }

    @objc func groupPopUpChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard SettingsGroup.allCases.indices.contains(idx) else { return }
        userSelected(SettingsGroup.allCases[idx])
    }

    /// ↑/↓ в списке групп: соседняя группа, как выбор владельца (запоминается).
    private func step(_ delta: Int) {
        let all = SettingsGroup.allCases
        guard let idx = all.firstIndex(of: selectedGroup) else { return }
        let next = idx + delta
        guard all.indices.contains(next) else { return }
        userSelected(all[next])
    }

    private func userSelected(_ group: SettingsGroup) {
        select(group)
        defaults.set(group.rawValue, forKey: Self.selectedGroupDefaultsKey)
        // Новая группа — с начала, а не с позиции прокрутки прошлой.
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func applySelection() {
        for row in rows { row.setSelected(row.group == selectedGroup) }
        if let idx = SettingsGroup.allCases.firstIndex(of: selectedGroup) {
            groupPopUp.selectItem(at: idx)
        }
        applyFilter()
    }

    private func applyFilter() {
        for (group, views) in groupViews {
            for view in views { view.isHidden = group != selectedGroup }
        }
    }
}

/// Список групп слева (широкий режим): фокусируется с клавиатуры (Tab), ↑/↓ меняют
/// группу, Space/Return выбирают текущую. Фокус виден рамкой у выбранной строки.
@MainActor
final class SettingsGroupListView: NSView {
    var onStep: ((Int) -> Void)?
    var onActivate: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    private(set) var hasKeyboardFocus = false

    override var acceptsFirstResponder: Bool { !isHiddenOrHasHiddenAncestor }
    override var canBecomeKeyView: Bool { !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { setFocus(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { setFocus(false) }
        return ok
    }

    private func setFocus(_ focused: Bool) {
        hasKeyboardFocus = focused
        onFocusChange?(focused)
    }

    override func keyDown(with event: NSEvent) {
        // Tab/Shift-Tab — по настоящему key-view loop окна. Явно: без этого Tab из
        // собственного NSView не везде доходит до навигации окна.
        if event.keyCode == 48 {
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if mods.isEmpty { window?.selectNextKeyView(self); return }
            if mods == .shift { window?.selectPreviousKeyView(self); return }
        }
        // Command/Control/Option/Shift + стрелка — чужие сочетания (системные и меню), группу не меняют.
        // Флаги .function/.numericPad стрелки ставят сами — они разрешены.
        let foreign: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        guard event.modifierFlags.intersection(foreign).isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 125: onStep?(1)            // вниз
        case 126: onStep?(-1)           // вверх
        case 49, 36, 76: onActivate?()  // Space, Return, Enter
        default: super.keyDown(with: event)
        }
    }
}
