/*
 GlassFocusShellView — каркас окна направления «Стекло + Фокус», шаг G2a.

 Спеки: docs/design/GLASS_FOCUS_SCREENS_SPEC_2026-12.md §0–§1, GLASS_FOCUS_DIRECTION_2026-11.md §2–§4,
 GLASS_FOCUS_ACTIONS_G6_2026-12.md §3–§4. Карточка: docs/superpowers/plans/2026-12-03-glass-focus-g2-shell.md.

 Сверху вниз: строка заголовка (меню разделов, статус, капсула работы в другом разделе,
 кнопка темы, «Все действия ⌘K»), сцена — матовая панель с главным объектом раздела,
 капсула управления (главная кнопка слева, до трёх действий).

 Принципы:
  - Только представление. Выбор раздела, IPC и настройки остаются у контроллера; каркас
    сообщает о действиях человека замыканиями. Программный `select(_:)` замыкание не зовёт.
  - В G2a ни один экран каркас не берёт: включение настройкой и подключение к окну — G2b.
    Прежний каркас (`PanelShellView`) не меняется.
  - Цвет и размер шрифта — только токенами `KrabEarTheme.GlassFocus` и `Typography`.
  - Выбор и фокус видны не только цветом: галочка у текущего раздела, сплошное кольцо фокуса.
  - Акцентным цветом текст в строке под курсором и в выбранной не красится (правило цвета 1).
*/

import AppKit

typealias GlassFocusMood = KrabEarTheme.GlassFocus.Mood

// MARK: - Статус раздела

/// Статус раздела в строке заголовка: слово и знак. Цвет только дублирует слово.
struct GlassFocusStatus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Нейтральный: «Готов». Точка вторичного цвета.
        case neutral
        /// В работе: «Подключаюсь…», «Распознаю…». Точка и слово акцентным текстом.
        case working
        /// Идёт запись. Вместо точки — столбики (в G2a неподвижные, движение — G3).
        case recording
        case warning
        case error
        case success
    }

    var kind: Kind
    var text: String

    init(_ kind: Kind, _ text: String) {
        self.kind = kind
        self.text = text
    }

    static let ready = GlassFocusStatus(.neutral, "Готов")
}

/// Знак статуса.
enum GlassFocusStatusMark: Equatable, Sendable {
    case dot
    case bars
    case symbol(String)
}

extension GlassFocusStatus.Kind {
    var mark: GlassFocusStatusMark {
        switch self {
        case .neutral, .working: return .dot
        case .recording: return .bars
        case .warning: return .symbol("exclamationmark.triangle")
        case .error: return .symbol("xmark.octagon")
        case .success: return .symbol("checkmark")
        }
    }
}

@MainActor
extension GlassFocusStatus.Kind {
    /// Цвет знака.
    func markColor(_ mood: GlassFocusMood) -> NSColor {
        typealias GF = KrabEarTheme.GlassFocus
        switch self {
        case .neutral: return GF.textSecondary
        case .working, .recording: return GF.accentText(mood)
        case .warning: return GF.warning
        case .error: return GF.danger
        case .success: return GF.success
        }
    }

    /// Цвет слова. «В работе» и запись — акцентный текст (правило цвета 7); у остальных
    /// цветным остаётся знак, слово — основным текстом (правило цвета 8).
    func textColor(_ mood: GlassFocusMood) -> NSColor {
        switch self {
        case .working, .recording: return KrabEarTheme.GlassFocus.accentText(mood)
        case .neutral, .warning, .error, .success: return KrabEarTheme.GlassFocus.textPrimary
        }
    }
}

/// Капсула статуса в строке заголовка. Живая область: новое слово объявляется один раз.
@MainActor
final class GlassFocusStatusView: NSView {
    static let markSize: CGFloat = 16
    /// Высоты неподвижных столбиков записи (ширина 3, зазор 2).
    static let barHeights: [CGFloat] = [7, 12, 9]

    private let background: GlassFocusPanelView
    private let markHost = NSView()
    let symbolView = NSImageView()
    private(set) var barViews: [NSView] = []
    let label = NSTextField(labelWithString: "")

    private(set) var status: GlassFocusStatus
    var mood: GlassFocusMood {
        didSet {
            background.mood = mood
            applyColors()
        }
    }

    /// Куда уходит объявление VoiceOver. Тесты подменяют; без подмены — системное объявление.
    var announcer: ((String) -> Void)?

    init(status: GlassFocusStatus = .ready, mood: GlassFocusMood = .standard) {
        self.status = status
        self.mood = mood
        background = GlassFocusPanelView(corners: .capsule, mood: mood)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setup()
        applyStatus()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    private func setup() {
        background.translatesAutoresizingMaskIntoConstraints = false
        markHost.translatesAutoresizingMaskIntoConstraints = false
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        addSubview(markHost)
        addSubview(label)
        markHost.addSubview(symbolView)

        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        // Ниже строк заголовка (490/495): при нехватке места слово статуса обрезается
        // многоточием первым, а не выталкивает соседей (замечание гейта G2a, п. 1).
        label.setContentCompressionResistancePriority(GlassFocusShellView.statusLabelCompression, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.setAccessibilityElement(false)
        symbolView.setAccessibilityElement(false)
        symbolView.imageScaling = .scaleProportionallyDown

        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: KrabEarTheme.GlassFocus.Layout.titleCapsuleHeight),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            markHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            markHost.centerYAnchor.constraint(equalTo: centerYAnchor),
            markHost.widthAnchor.constraint(equalToConstant: Self.markSize),
            markHost.heightAnchor.constraint(equalToConstant: Self.markSize),
            symbolView.centerXAnchor.constraint(equalTo: markHost.centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: markHost.centerYAnchor),
            symbolView.widthAnchor.constraint(equalTo: markHost.widthAnchor),
            symbolView.heightAnchor.constraint(equalTo: markHost.heightAnchor),
            label.leadingAnchor.constraint(equalTo: markHost.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        for (index, height) in Self.barHeights.enumerated() {
            let bar = NSView()
            bar.wantsLayer = true
            bar.layer?.cornerRadius = 1.5
            bar.translatesAutoresizingMaskIntoConstraints = false
            markHost.addSubview(bar)
            barViews.append(bar)
            constraints += [
                bar.leadingAnchor.constraint(equalTo: markHost.leadingAnchor, constant: 3 + CGFloat(index) * 4),
                bar.centerYAnchor.constraint(equalTo: markHost.centerYAnchor),
                bar.widthAnchor.constraint(equalToConstant: 3),
                bar.heightAnchor.constraint(equalToConstant: height),
            ]
        }
        NSLayoutConstraint.activate(constraints)

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        refreshTypography()
    }

    func refreshTypography() {
        label.font = NSFont.systemFont(ofSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .semibold).tabular()
    }

    /// Новый статус. VoiceOver объявляет только смену слова; ход таймера («Запись · 00:07» →
    /// «00:08») — не новое слово, иначе объявление звучало бы каждую секунду.
    func setStatus(_ newStatus: GlassFocusStatus) {
        let wordChanged = Self.announcementKey(newStatus) != Self.announcementKey(status)
        status = newStatus
        applyStatus()
        if wordChanged { announce(newStatus.text) }
    }

    static func announcementKey(_ status: GlassFocusStatus) -> String {
        status.text.filter { !$0.isNumber }
    }

    private func announce(_ text: String) {
        if let announcer {
            announcer(text)
            return
        }
        NSAccessibility.post(
            element: window ?? self,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }

    private func applyStatus() {
        label.stringValue = status.text
        setAccessibilityLabel(status.text)
        let mark = status.kind.mark
        for bar in barViews { bar.isHidden = mark != .bars }
        switch mark {
        case .dot:
            symbolView.isHidden = false
            symbolView.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .regular))
        case .bars:
            symbolView.isHidden = true
            symbolView.image = nil
        case .symbol(let name):
            symbolView.isHidden = false
            symbolView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        }
        applyColors()
    }

    private func applyColors() {
        label.textColor = status.kind.textColor(mood)
        symbolView.contentTintColor = status.kind.markColor(mood)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bars = status.kind.markColor(mood).cgColor
            for bar in barViews { bar.layer?.backgroundColor = bars }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

// MARK: - Основа контролов

/// Основа контролов каркаса: капсула, подсветка под курсором без сдвига, нажатие
/// `Interaction.pressedScale`, сплошное кольцо фокуса `accentText(mood)` 2 pt с отступом 2 pt
/// (правило цвета 2), Пробел и ⏎ нажимают.
@MainActor
class GlassFocusCapsuleControl: NSView {
    enum Style: Equatable {
        /// Отдельная матовая капсула (строка заголовка).
        case panel
        /// Главная кнопка: заливка и подпись настроения.
        case primary
        /// Без своей заливки — внутри другой капсулы (действия капсулы управления).
        case plain
    }

    static let ringWidth: CGFloat = 2
    static let ringGap: CGFloat = 2

    let style: Style
    var mood: GlassFocusMood {
        didSet { moodDidChange() }
    }
    var onPress: (() -> Void)?
    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1 : KrabEarTheme.Interaction.disabledOpacity
            setAccessibilityEnabled(isEnabled)
            if !isEnabled {
                setFocusRingVisible(false)
                handOffFocusIfNeeded()
            }
        }
    }

    override var isHidden: Bool {
        didSet { if isHidden { handOffFocusIfNeeded() } }
    }

    /// Отключённый или скрытый контрол не держит фокус: он уходит дальше по цепочке,
    /// а если идти некуда — окну (замечание гейта G2a, п. 4).
    private func handOffFocusIfNeeded() {
        guard let window, window.firstResponder === self else { return }
        window.selectNextKeyView(self)
        if window.firstResponder === self { window.makeFirstResponder(nil) }
    }

    private let panelBackground: GlassFocusPanelView?
    private let fillView = NSView()
    private let hoverView = NSView()
    /// Кольцо фокуса: слой самого контрола, не панели (панель обрезает всё за краем).
    let ringLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private(set) var isHovered = false
    private(set) var isPressed = false
    private(set) var isFocusRingVisible = false

    init(style: Style, mood: GlassFocusMood) {
        self.style = style
        self.mood = mood
        panelBackground = style == .panel ? GlassFocusPanelView(corners: .capsule, mood: mood) : nil
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false

        var layers: [NSView] = []
        if let panelBackground { layers.append(panelBackground) }
        layers += [fillView, hoverView]
        for view in layers {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.wantsLayer = true
            view.setAccessibilityElement(false)
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        fillView.layer?.masksToBounds = true
        hoverView.layer?.masksToBounds = true
        hoverView.isHidden = true

        ringLayer.borderWidth = Self.ringWidth
        ringLayer.backgroundColor = NSColor.clear.cgColor
        ringLayer.isHidden = true
        layer?.addSublayer(ringLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    /// Подклассы обновляют свои подписи; звать `super`.
    func moodDidChange() {
        panelBackground?.mood = mood
        applyColors()
    }

    /// Цвета слоёв для текущей темы. Подклассы дополняют своими подписями; звать `super`.
    func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fillView.layer?.backgroundColor = style == .primary
                ? KrabEarTheme.GlassFocus.primaryButtonFill(mood).cgColor
                : NSColor.clear.cgColor
            hoverView.layer?.backgroundColor = KrabEarTheme.GlassFocus.hoverHighlight.cgColor
            ringLayer.borderColor = KrabEarTheme.GlassFocus.accentText(mood).cgColor
        }
    }

    override func layout() {
        super.layout()
        let radius = bounds.height / 2
        fillView.layer?.cornerRadius = radius
        hoverView.layer?.cornerRadius = radius
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inset = -(Self.ringGap + Self.ringWidth)
        ringLayer.frame = bounds.insetBy(dx: inset, dy: inset)
        ringLayer.cornerRadius = ringLayer.frame.height / 2
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    // MARK: Мышь

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    /// Подписи и знаки внутри не забирают клик.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        setPressed(true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { performPress() }
    }

    /// Нажатие: мышь, клавиатура, VoiceOver.
    func performPress() {
        guard isEnabled else { return }
        onPress?()
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
        hoverView.isHidden = !(hovered && isEnabled)
    }

    private func setPressed(_ pressed: Bool) {
        isPressed = pressed
        let scale = pressed ? KrabEarTheme.Interaction.pressedScale : 1
        KrabEarTheme.Motion.animate(duration: KrabEarTheme.Motion.Duration.micro,
                                    easing: KrabEarTheme.Motion.Easing.easeOut) { [weak self] in
            guard let self else { return }
            self.layer?.transform = self.centeredScale(scale)
        }
    }

    /// Масштаб вокруг центра: у layer-backed вида точка привязки — угол.
    private func centeredScale(_ scale: CGFloat) -> CATransform3D {
        guard scale != 1 else { return CATransform3DIdentity }
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, bounds.midX, bounds.midY, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        transform = CATransform3DTranslate(transform, -bounds.midX, -bounds.midY, 0)
        return transform
    }

    // MARK: Клавиатура и фокус

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHidden }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { setFocusRingVisible(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { setFocusRingVisible(false) }
        return resigned
    }

    private func setFocusRingVisible(_ visible: Bool) {
        isFocusRingVisible = visible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.isHidden = !visible
        CATransaction.commit()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49:  // ⏎, Enter на цифровом блоке, Пробел
            performPress()
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performPress()
        return true
    }
}

// MARK: - Кнопка-капсула

/// Кнопка каркаса: знак и/или слово и, по желанию, подпись-сочетание («⌘K»).
@MainActor
final class GlassFocusCapsuleButton: GlassFocusCapsuleControl {
    static let horizontalPadding: CGFloat = 16

    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let captionLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    let height: CGFloat

    /// Узкий вид: видна только подпись-сочетание; слово остаётся в подписи VoiceOver.
    var isCompact = false {
        didSet { applyCompact() }
    }

    var symbolName: String? {
        didSet { applySymbol() }
    }

    init(title: String, symbolName: String? = nil, caption: String? = nil,
         accessibilityLabel: String? = nil, style: GlassFocusCapsuleControl.Style, mood: GlassFocusMood,
         height: CGFloat) {
        self.height = height
        self.symbolName = symbolName
        super.init(style: style, mood: mood)
        titleLabel.stringValue = title
        captionLabel.stringValue = caption ?? ""
        for label in [titleLabel, captionLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setAccessibilityElement(false)
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            label.setContentCompressionResistancePriority(GlassFocusShellView.titleLabelCompression, for: .horizontal)
        }
        iconView.setAccessibilityElement(false)
        iconView.imageScaling = .scaleProportionallyDown

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(captionLabel)
        addSubview(stack)

        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: height),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if title.isEmpty && caption == nil {
            // Только знак: круглая кнопка.
            constraints.append(widthAnchor.constraint(equalTo: heightAnchor))
        } else {
            constraints += [
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalPadding),
            ]
        }
        NSLayoutConstraint.activate(constraints)

        setAccessibilityLabel(accessibilityLabel ?? title)
        titleLabel.isHidden = title.isEmpty
        captionLabel.isHidden = caption == nil
        applySymbol()
        refreshTypography()
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    func refreshTypography() {
        titleLabel.font = style == .primary
            ? NSFont.systemFont(ofSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .semibold)
            : KrabEarTheme.Typography.bodyLarge
        captionLabel.font = KrabEarTheme.Typography.captionLarge
        applySymbol()
    }

    private func applySymbol() {
        iconView.isHidden = symbolName == nil
        guard let symbolName else {
            iconView.image = nil
            return
        }
        let config = NSImage.SymbolConfiguration(pointSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    private func applyCompact() {
        titleLabel.isHidden = isCompact || titleLabel.stringValue.isEmpty
    }

    override func applyColors() {
        super.applyColors()
        let text = style == .primary
            ? KrabEarTheme.GlassFocus.primaryButtonText(mood)
            : KrabEarTheme.GlassFocus.textPrimary
        titleLabel.textColor = text
        iconView.contentTintColor = text
        captionLabel.textColor = style == .primary ? text : KrabEarTheme.GlassFocus.textSecondary
    }
}

// MARK: - Меню разделов

/// Кнопка-заголовок: название текущего раздела и знак меню.
@MainActor
final class GlassFocusSectionMenuButton: GlassFocusCapsuleControl {
    let titleLabel = NSTextField(labelWithString: "")
    let chevronView = NSImageView()

    private(set) var tab: HistoryPanelController.PanelTab

    init(tab: HistoryPanelController.PanelTab, mood: GlassFocusMood) {
        self.tab = tab
        super.init(style: .panel, mood: mood)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setAccessibilityElement(false)
        titleLabel.setContentCompressionResistancePriority(GlassFocusShellView.titleLabelCompression, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        chevronView.setAccessibilityElement(false)
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)
        addSubview(chevronView)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: KrabEarTheme.GlassFocus.Layout.titleCapsuleHeight),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.popUpButton)
        refreshTypography()
        applyTab()
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    func setTab(_ newTab: HistoryPanelController.PanelTab) {
        tab = newTab
        applyTab()
    }

    func refreshTypography() {
        titleLabel.font = KrabEarTheme.Typography.pageTitle
        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(
                pointSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .semibold))
    }

    private func applyTab() {
        titleLabel.stringValue = tab.title
        setAccessibilityLabel("Раздел: \(tab.title), открыть меню разделов")
    }

    override func applyColors() {
        super.applyColors()
        titleLabel.textColor = KrabEarTheme.GlassFocus.textPrimary
        chevronView.contentTintColor = KrabEarTheme.GlassFocus.textSecondary
    }
}

/// Строка меню разделов: название, сочетание и галочка у текущего раздела.
/// Подсветку строки под курсором рисует сама (AppKit не рисует выделение у строк-видов):
/// `hoverHighlight`, текст остаётся обычным (правило цвета 1).
@MainActor
final class GlassFocusSectionMenuRow: NSView {
    static let width: CGFloat = 250
    static let height: CGFloat = 38

    let tab: HistoryPanelController.PanelTab
    let isCurrent: Bool
    let titleLabel = NSTextField(labelWithString: "")
    let shortcutLabel = NSTextField(labelWithString: "")
    let checkView = NSImageView()
    let highlightView = NSView()
    private let mood: GlassFocusMood

    var isHighlighted = false {
        didSet { highlightView.isHidden = !isHighlighted }
    }

    /// Цифра сочетания закреплена за разделом (спека G6 §3): позиция в `PanelTab.ordered`.
    static func shortcut(for tab: HistoryPanelController.PanelTab) -> String {
        let digit = (HistoryPanelController.PanelTab.ordered.firstIndex(of: tab) ?? 0) + 1
        return "⌘\(digit)"
    }

    init(tab: HistoryPanelController.PanelTab, isCurrent: Bool, mood: GlassFocusMood) {
        self.tab = tab
        self.isCurrent = isCurrent
        self.mood = mood
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))

        highlightView.wantsLayer = true
        highlightView.layer?.cornerRadius = 9
        highlightView.layer?.cornerCurve = .continuous
        highlightView.isHidden = true
        for view in [highlightView, titleLabel, shortcutLabel, checkView] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        titleLabel.stringValue = tab.title
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        shortcutLabel.stringValue = Self.shortcut(for: tab)
        checkView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(
                pointSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .semibold))
        // Место под галочку держим и у остальных строк: сочетания стоят ровной колонкой.
        checkView.alphaValue = isCurrent ? 1 : 0

        NSLayoutConstraint.activate([
            highlightView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            highlightView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            highlightView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            highlightView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -8),
            checkView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            checkView.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 14),
            checkView.heightAnchor.constraint(equalToConstant: 14),
            shortcutLabel.trailingAnchor.constraint(equalTo: checkView.leadingAnchor, constant: -8),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel("\(tab.title), \(Self.shortcut(for: tab))")
        setAccessibilitySelected(isCurrent)
        refreshTypography()
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    func refreshTypography() {
        // Текущий раздел — тот же цвет, semibold и галочка: выбор виден не цветом.
        titleLabel.font = isCurrent
            ? .systemFont(ofSize: KrabEarTheme.Typography.bodyLarge.pointSize, weight: .semibold)
            : KrabEarTheme.Typography.bodyLarge
        shortcutLabel.font = KrabEarTheme.Typography.captionLarge
    }

    private func applyColors() {
        titleLabel.textColor = KrabEarTheme.GlassFocus.textPrimary
        shortcutLabel.textColor = KrabEarTheme.GlassFocus.textSecondary
        checkView.contentTintColor = KrabEarTheme.GlassFocus.accentText(mood)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlightView.layer?.backgroundColor = KrabEarTheme.GlassFocus.hoverHighlight.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    /// Строка-вид получает клик сама: закрываем меню и шлём действие пункта.
    override func mouseUp(with event: NSEvent) {
        performSelection()
    }

    /// «Нажать» из VoiceOver — тот же путь, что мышь (замечание гейта G2a, п. 2).
    /// ⏎ на строке, подсвеченной стрелками, и чтение VoiceOver в настоящем меню — живая проверка.
    override func accessibilityPerformPress() -> Bool {
        guard enclosingMenuItem?.action != nil else { return false }
        performSelection()
        return true
    }

    private func performSelection() {
        guard let item = enclosingMenuItem, let action = item.action else { return }
        item.menu?.cancelTracking()
        if let target = item.target as? NSObject {
            _ = target.perform(action, with: item)
        } else {
            _ = NSApp?.sendAction(action, to: nil, from: item)
        }
    }
}

/// Меню разделов каркаса. Состав — видимые разделы набора (спека G6 §3); строка «Все разделы…»
/// и раздел «в гостях» появятся вместе с наборами (G6).
@MainActor
final class GlassFocusSectionMenu: NSObject, NSMenuDelegate {
    let nsMenu = NSMenu()
    private(set) var rows: [GlassFocusSectionMenuRow] = []
    var onSelect: ((HistoryPanelController.PanelTab) -> Void)?

    init(tabs: [HistoryPanelController.PanelTab], current: HistoryPanelController.PanelTab, mood: GlassFocusMood) {
        super.init()
        nsMenu.autoenablesItems = false
        nsMenu.minimumWidth = GlassFocusSectionMenuRow.width
        for tab in tabs {
            let item = NSMenuItem(title: tab.title, action: #selector(selectItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = tab.rawValue
            let row = GlassFocusSectionMenuRow(tab: tab, isCurrent: tab == current, mood: mood)
            item.view = row
            nsMenu.addItem(item)
            rows.append(row)
        }
        nsMenu.delegate = self
    }

    @objc func selectItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tab = HistoryPanelController.PanelTab(rawValue: raw) else { return }
        onSelect?(tab)
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for row in rows { row.isHighlighted = item != nil && row.enclosingMenuItem === item }
    }

    func menuDidClose(_ menu: NSMenu) {
        for row in rows { row.isHighlighted = false }
    }
}

// MARK: - Каркас

/// Действие капсулы управления.
struct GlassFocusControlItem {
    let title: String
    let accessibilityLabel: String
    let handler: () -> Void

    init(title: String, accessibilityLabel: String? = nil, handler: @escaping () -> Void) {
        self.title = title
        self.accessibilityLabel = accessibilityLabel ?? title
        self.handler = handler
    }
}

@MainActor
final class GlassFocusShellView: NSView {
    typealias PanelTab = HistoryPanelController.PanelTab
    private typealias GFLayout = KrabEarTheme.GlassFocus.Layout

    /// Поля окна и зазор между зонами (спека экранов §1).
    static let margin: CGFloat = 14
    static let zoneGap: CGFloat = 12
    /// Зазор между капсулами строки заголовка.
    static let headerSpacing: CGFloat = 10
    /// Уже этой ширины — узкий вид (спека §1, «Окно 640 (уже 760)»).
    static let compactWidthThreshold: CGFloat = 760
    static let maxControlActions = 3
    static let compactControlActions = 2
    /// Ширина колонки содержимого сцены на широком окне — берут экраны (G3–G8).
    static let contentColumnMaxWidth: CGFloat = 760
    /// Отступ сверху под заголовок окна: как у прежнего каркаса (`PanelShellView`).
    static let fallbackTitlebarHeight: CGFloat = 28
    static let titlebarGap: CGFloat = 4
    /// Сопротивление обрезке строк заголовка и капсулы управления — ниже 500
    /// (`windowSizeStayPut`). Иначе содержимое широкого вида не даёт окну сузиться
    /// меньше 760, `setFrameSize` не видит узкую ширину и узкий вид не включается
    /// (640 × 1.15 с капсулой работы держало окно на 813). Урок «приоритет > 500
    /// распирает окно» — тот же, что у `fillWidth` 490.
    static let stackClippingPriority = NSLayoutConstraint.Priority(490)
    /// Правая часть заголовка (тема, «Все действия») уступает последней.
    static let trailingStackClippingPriority = NSLayoutConstraint.Priority(495)
    /// Подписи сжимаются раньше строк: сначала слово статуса, потом названия кнопок.
    static let statusLabelCompression = NSLayoutConstraint.Priority(480)
    static let titleLabelCompression = NSLayoutConstraint.Priority(485)
    /// Метка ограничения высоты, которое каркас ставит капсуле работы.
    static let workCapsuleHeightIdentifier = "glassFocus.workCapsuleHeight"

    var mood: GlassFocusMood {
        didSet { applyMood() }
    }
    private(set) var currentTab: PanelTab
    /// Разделы в меню — видимые разделы набора (G6 §3). По умолчанию все восемь.
    var visibleTabs: [PanelTab]

    /// Вызываются ТОЛЬКО действием человека.
    var onSelectTab: ((PanelTab) -> Void)?
    var onToggleTheme: (() -> Void)?
    var onShowAllActions: (() -> Void)?

    let sectionButton: GlassFocusSectionMenuButton
    let statusView: GlassFocusStatusView
    let themeButton: GlassFocusCapsuleButton
    let actionsButton: GlassFocusCapsuleButton
    let stage: GlassFocusPanelView
    /// Сюда экран кладёт главный объект раздела.
    let stageContentHost = NSView()
    let controlCapsule: GlassFocusPanelView

    private let leadingHeader = NSStackView()
    private let trailingHeader = NSStackView()
    private let controlStack = NSStackView()
    private(set) var workCapsule: NSView?
    private(set) var primaryControl: GlassFocusCapsuleButton?
    private(set) var actionControls: [GlassFocusCapsuleButton] = []
    private(set) var isCompact = false
    /// Последнее собранное меню (держим ссылку: делегат меню слабый).
    private(set) var sectionMenu: GlassFocusSectionMenu?

    /// Первый и последний фокусируемые виды сцены (их задаёт экран): Tab идёт
    /// заголовок → сцена → капсула управления (замечание гейта G2a, п. 3).
    /// При снятии сцены (`nil` или другой вид) её последнему виду возвращается прежний nextKeyView.
    var stageKeyViews: (first: NSView, last: NSView)? {
        didSet {
            if let old = oldValue, old.last !== stageKeyViews?.last {
                old.last.nextKeyView = stageLastOriginalNextKeyView
                stageLastOriginalNextKeyView = nil
            }
            if let new = stageKeyViews, new.last !== oldValue?.last {
                stageLastOriginalNextKeyView = new.last.nextKeyView
            }
            updateKeyViewLoop()
        }
    }
    /// nextKeyView последнего вида сцены до того, как каркас встроил её в свою цепочку.
    private weak var stageLastOriginalNextKeyView: NSView?
    private var workCapsuleHeight: NSLayoutConstraint?
    /// Есть ли куда вести «Все действия». Пока списка нет (G6), окно прячет кнопку,
    /// чтобы она не нажималась впустую.
    var isAllActionsAvailable = true {
        didSet {
            actionsButton.isHidden = !isAllActionsAvailable
            updateKeyViewLoop()
        }
    }

    private var headerTop: NSLayoutConstraint!
    private var stageBottomToCapsule: NSLayoutConstraint!
    private var stageBottomToEdge: NSLayoutConstraint!
    private(set) var topInset: CGFloat

    init(tab: PanelTab = .dictation, status: GlassFocusStatus = .ready, mood: GlassFocusMood = .standard) {
        currentTab = tab
        self.mood = mood
        visibleTabs = PanelTab.ordered
        topInset = GlassFocusShellView.fallbackTitlebarHeight + GlassFocusShellView.titlebarGap
        sectionButton = GlassFocusSectionMenuButton(tab: tab, mood: mood)
        statusView = GlassFocusStatusView(status: status, mood: mood)
        themeButton = GlassFocusCapsuleButton(title: "", symbolName: "moon", style: .panel, mood: mood,
                                              height: GFLayout.titleCapsuleHeight)
        actionsButton = GlassFocusCapsuleButton(title: "Все действия", caption: "⌘K",
                                                accessibilityLabel: "Все действия", style: .panel, mood: mood,
                                                height: GFLayout.titleCapsuleHeight)
        stage = GlassFocusPanelView(fill: .panel, corners: .radius(GFLayout.stageCornerRadius), mood: mood)
        controlCapsule = GlassFocusPanelView(fill: .panel, corners: .capsule, mood: mood)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setupHeader()
        setupStageAndControls()
        wireActions()
        updateThemeButton()
        applyBackdrop()
        updateKeyViewLoop()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }

    // MARK: Сборка

    private func setupHeader() {
        for stack in [leadingHeader, trailingHeader] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = Self.headerSpacing
            stack.setClippingResistancePriority(
                stack === trailingHeader ? Self.trailingStackClippingPriority : Self.stackClippingPriority,
                for: .horizontal)
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
        }
        leadingHeader.addArrangedSubview(sectionButton)
        leadingHeader.addArrangedSubview(statusView)
        trailingHeader.addArrangedSubview(themeButton)
        trailingHeader.addArrangedSubview(actionsButton)

        headerTop = leadingHeader.topAnchor.constraint(equalTo: topAnchor, constant: topInset)
        NSLayoutConstraint.activate([
            headerTop,
            leadingHeader.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            leadingHeader.heightAnchor.constraint(equalToConstant: GFLayout.titleCapsuleHeight),
            trailingHeader.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margin),
            trailingHeader.centerYAnchor.constraint(equalTo: leadingHeader.centerYAnchor),
            trailingHeader.heightAnchor.constraint(equalToConstant: GFLayout.titleCapsuleHeight),
            trailingHeader.leadingAnchor.constraint(greaterThanOrEqualTo: leadingHeader.trailingAnchor,
                                                    constant: Self.headerSpacing),
        ])
    }

    private func setupStageAndControls() {
        stage.translatesAutoresizingMaskIntoConstraints = false
        stageContentHost.translatesAutoresizingMaskIntoConstraints = false
        controlCapsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stage)
        stage.addSubview(stageContentHost)
        addSubview(controlCapsule)

        controlStack.orientation = .horizontal
        controlStack.alignment = .centerY
        controlStack.spacing = 6
        controlStack.setClippingResistancePriority(Self.stackClippingPriority, for: .horizontal)
        controlStack.translatesAutoresizingMaskIntoConstraints = false
        controlCapsule.addSubview(controlStack)

        let capsulePadding = (GFLayout.controlCapsuleHeight - GFLayout.controlButtonHeight) / 2
        stageBottomToCapsule = stage.bottomAnchor.constraint(equalTo: controlCapsule.topAnchor, constant: -Self.zoneGap)
        stageBottomToEdge = stage.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.margin)
        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: leadingHeader.bottomAnchor, constant: Self.zoneGap),
            stage.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            stage.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margin),
            stageContentHost.topAnchor.constraint(equalTo: stage.topAnchor),
            stageContentHost.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            stageContentHost.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            stageContentHost.trailingAnchor.constraint(equalTo: stage.trailingAnchor),

            controlCapsule.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.margin),
            controlCapsule.centerXAnchor.constraint(equalTo: centerXAnchor),
            controlCapsule.heightAnchor.constraint(equalToConstant: GFLayout.controlCapsuleHeight),
            controlCapsule.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -2 * Self.margin),
            controlStack.leadingAnchor.constraint(equalTo: controlCapsule.leadingAnchor, constant: capsulePadding),
            controlStack.trailingAnchor.constraint(equalTo: controlCapsule.trailingAnchor, constant: -capsulePadding),
            controlStack.centerYAnchor.constraint(equalTo: controlCapsule.centerYAnchor),
        ])
        applyControlsVisibility()
    }

    private func wireActions() {
        sectionButton.onPress = { [weak self] in self?.openSectionMenu() }
        themeButton.onPress = { [weak self] in self?.onToggleTheme?() }
        actionsButton.onPress = { [weak self] in self?.onShowAllActions?() }
    }

    // MARK: Состояние

    /// Программный выбор раздела: меняет заголовок, `onSelectTab` НЕ зовёт.
    func select(_ tab: PanelTab) {
        currentTab = tab
        sectionButton.setTab(tab)
    }

    func setStatus(_ status: GlassFocusStatus) {
        statusView.setStatus(status)
    }

    /// Капсула работы в другом разделе (спека G6 §4) — сразу после статуса. `nil` убирает.
    func setWorkCapsule(_ view: NSView?) {
        // Своё ограничение высоты — одно: снимаем прежнее, повтор не копит (гейт G2a, п. 4).
        workCapsuleHeight?.isActive = false
        workCapsuleHeight = nil
        if let old = workCapsule, old !== view { old.removeFromSuperview() }
        workCapsule = view
        if let view {
            view.translatesAutoresizingMaskIntoConstraints = false
            if view.superview !== leadingHeader {
                view.removeFromSuperview()
                leadingHeader.insertArrangedSubview(view, at: min(2, leadingHeader.arrangedSubviews.count))
            }
            let height = view.heightAnchor.constraint(equalToConstant: GFLayout.titleCapsuleHeight)
            height.identifier = Self.workCapsuleHeightIdentifier
            height.isActive = true
            workCapsuleHeight = height
        }
        applyCompactState()
    }

    /// Капсула управления: главная кнопка слева и до трёх действий; на узком окне — два,
    /// остальные доступны из списка действий (G6). Без действий капсулы нет — сцена занимает её место.
    func setControls(primary: GlassFocusControlItem?, actions: [GlassFocusControlItem]) {
        for view in controlStack.arrangedSubviews {
            controlStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        primaryControl = primary.map { makeControlButton($0, style: .primary) }
        actionControls = actions.prefix(Self.maxControlActions).map { makeControlButton($0, style: .plain) }
        if let primaryControl { controlStack.addArrangedSubview(primaryControl) }
        for button in actionControls { controlStack.addArrangedSubview(button) }
        applyControlsVisibility()
        applyCompactState()
    }

    private func makeControlButton(_ item: GlassFocusControlItem, style: GlassFocusCapsuleControl.Style)
        -> GlassFocusCapsuleButton {
        let button = GlassFocusCapsuleButton(title: item.title, accessibilityLabel: item.accessibilityLabel,
                                             style: style, mood: mood, height: GFLayout.controlButtonHeight)
        let handler = item.handler
        button.onPress = { handler() }
        return button
    }

    var hasControls: Bool { primaryControl != nil || !actionControls.isEmpty }

    private func applyControlsVisibility() {
        let visible = hasControls
        controlCapsule.isHidden = !visible
        // Сначала снимаем, потом ставим: два нижних края сцены одновременно — конфликт.
        if visible {
            stageBottomToEdge.isActive = false
            stageBottomToCapsule.isActive = true
        } else {
            stageBottomToCapsule.isActive = false
            stageBottomToEdge.isActive = true
        }
    }

    /// Видимые действия капсулы управления (без главной кнопки).
    var visibleActionControls: [GlassFocusCapsuleButton] { actionControls.filter { !$0.isHidden } }

    // MARK: Ширина

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let compact = newSize.width < Self.compactWidthThreshold
        if compact != isCompact {
            isCompact = compact
            applyCompactState()
        }
    }

    private func applyCompactState() {
        actionsButton.isCompact = isCompact
        let limit = isCompact ? Self.compactControlActions : Self.maxControlActions
        for (index, button) in actionControls.enumerated() { button.isHidden = index >= limit }
        // На узком окне с капсулой работы кнопка темы уходит из заголовка (тема есть в списке действий).
        themeButton.isHidden = isCompact && workCapsule != nil
        updateKeyViewLoop()
    }

    /// Цепочка Tab: раздел → тема → «Все действия» → сцена → главная кнопка → действия → раздел.
    /// Скрытые элементы в неё не входят; пересобирается при смене узкого вида, капсул и сцены.
    private func updateKeyViewLoop() {
        var head: [NSView] = [sectionButton]
        if !themeButton.isHidden { head.append(themeButton) }
        if !actionsButton.isHidden { head.append(actionsButton) }
        var tail: [NSView] = []
        if !controlCapsule.isHidden {
            if let primaryControl { tail.append(primaryControl) }
            tail += visibleActionControls
        }
        var previous: NSView?
        for view in head {
            previous?.nextKeyView = view
            previous = view
        }
        if let stageKeyViews {
            previous?.nextKeyView = stageKeyViews.first
            previous = stageKeyViews.last
        }
        for view in tail {
            previous?.nextKeyView = view
            previous = view
        }
        previous?.nextKeyView = sectionButton
    }

    override func layout() {
        // Константы меняем до super.layout(): тот же проход раскладки, без петли.
        let titlebar = safeAreaInsets.top > 0 ? safeAreaInsets.top : Self.fallbackTitlebarHeight
        let inset = titlebar + Self.titlebarGap
        if abs(inset - topInset) > 0.5 {
            topInset = inset
            headerTop.constant = inset
        }
        super.layout()
    }

    // MARK: Меню разделов

    /// Меню разделов для текущего состояния (тесты проверяют его без показа).
    func makeSectionMenu() -> GlassFocusSectionMenu {
        let menu = GlassFocusSectionMenu(tabs: visibleTabs, current: currentTab, mood: mood)
        menu.onSelect = { [weak self] tab in
            guard let self else { return }
            self.select(tab)
            self.onSelectTab?(tab)
        }
        sectionMenu = menu
        return menu
    }

    func openSectionMenu() {
        let menu = makeSectionMenu()
        // Под кнопкой, левый край по кнопке. Вид не перевёрнут: y < 0 — ниже кнопки.
        menu.nsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: -6), in: sectionButton)
    }

    // MARK: Тема, настроение, текст

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func updateThemeButton() {
        let dark = isDarkAppearance
        themeButton.symbolName = dark ? "sun.max" : "moon"
        themeButton.setAccessibilityLabel(dark ? "Включить светлую тему" : "Включить тёмную тему")
    }

    private func applyBackdrop() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = KrabEarTheme.GlassFocus.backdropBase(mood).cgColor
        }
    }

    private func applyMood() {
        stage.mood = mood
        controlCapsule.mood = mood
        statusView.mood = mood
        sectionButton.mood = mood
        themeButton.mood = mood
        actionsButton.mood = mood
        primaryControl?.mood = mood
        for button in actionControls { button.mood = mood }
        applyBackdrop()
    }

    /// Шрифты заново из токенов — после смены «Размера текста».
    func refreshTypography() {
        sectionButton.refreshTypography()
        statusView.refreshTypography()
        themeButton.refreshTypography()
        actionsButton.refreshTypography()
        primaryControl?.refreshTypography()
        for button in actionControls { button.refreshTypography() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateThemeButton()
        applyBackdrop()
    }
}
