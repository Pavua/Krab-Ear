import AppKit

// Направление «Стекло + Фокус», шаг G1 (docs/design/GLASS_FOCUS_DIRECTION_2026-11.md, §3 и §10):
// токены нового вида и матовая панель. Ни один существующий экран их не берёт — новый вид
// включается настройкой начиная с G2 и по умолчанию выключен, прежний вид остаётся.
// Зеркало значений — docs/design/DESIGN_SYSTEM_2026-11.md, «Направление „Стекло + Фокус“».
// Контраст по §4 считается из этих же значений в `GlassFocusTokensTests`.

public extension KrabEarAccessibility {
    /// Матовые панели направления становятся сплошными и при «Уменьшить прозрачность»,
    /// и при «Увеличить контраст» (спека §4).
    static var prefersSolidSurfaces: Bool { reduceTransparency() || increaseContrast() }
}

public extension KrabEarTheme {
    /// Токены направления «Стекло + Фокус».
    ///
    /// Под матовой панелью ОБЯЗАНА лежать своя подложка из настроения (`backdropBase` и
    /// `backdropSpots`), не рабочий стол: цифры контраста §4 считаются от неё. Над белыми
    /// обоями тёмная панель даёт 4.30 для основного текста и 3.34 для вторичного.
    enum GlassFocus {

        /// Настроение: цвет подложки и главной кнопки. По умолчанию «Системное» — нейтральная
        /// подложка и постоянный синий; три цветных — только по выбору человека (исключение
        /// владельца 30.11).
        public enum Mood: String, CaseIterable, Sendable {
            case system
            case aurora
            case ice
            case sunset

            public static let standard: Mood = .system

            public var title: String {
                switch self {
                case .system: return "Системное"
                case .aurora: return "Аврора"
                case .ice: return "Лёд"
                case .sunset: return "Закат"
                }
            }
        }

        // MARK: - Основа темы (§3)

        public static var textPrimary: NSColor { pair(srgb(0x0b0b12), srgb(0xf5f7fb)) }
        public static var textSecondary: NSColor { pair(srgb(0x0b0b12, 0.70), srgb(0xffffff, 0.74)) }
        /// Успех («вставлено», «скопировано»). Только вместе со словом.
        public static var success: NSColor { pair(srgb(0x1b6e30), srgb(0x3ddc68)) }

        /// Заливка матовой панели; в сплошном виде — `surface` дизайн-системы.
        public static var panelFill: NSColor {
            surfaceFill(light: srgb(0xffffff, 0.68), dark: srgb(0x10101c, 0.58))
        }

        /// Заливка панели списка действий (плотнее обычной).
        public static var actionListFill: NSColor {
            surfaceFill(light: srgb(0xffffff, 0.86), dark: srgb(0x10101c, 0.84))
        }

        /// Граница панели. Обычная — декоративная (ниже 3:1, смысл не несёт); в сплошном виде —
        /// `border-strong` дизайн-системы.
        public static var panelBorder: NSColor {
            let light = srgb(0xffffff, 0.92)
            let dark = srgb(0xffffff, 0.16)
            let strongLight = srgb(0x000000, 0.60)
            let strongDark = srgb(0xffffff, 0.60)
            return NSColor(name: nil) { appearance in
                let solid = KrabEarAccessibility.prefersSolidSurfaces
                if isDark(appearance) { return solid ? strongDark : dark }
                return solid ? strongLight : light
            }
        }

        /// Подсветка строки под курсором. Акцентный текст на подсвеченной матовой панели в
        /// светлой теме не во всех настроениях держит 4.5:1 — см. `GlassFocusTokensTests`.
        public static var hoverHighlight: NSColor { pair(srgb(0x0a0a1e, 0.07), srgb(0xffffff, 0.09)) }

        // MARK: - Настроения (§3)

        /// Акцент как текст, он же «Идёт» и «Запись». В «Системном» — `accent-text`
        /// дизайн-системы (постоянный, не следует выбору акцента в macOS).
        public static func accentText(_ mood: Mood) -> NSColor {
            switch mood {
            case .system: return pair(srgb(0x0068da), srgb(0x419cff))
            case .aurora: return pair(srgb(0x5a38d6), srgb(0xb3a4ff))
            case .ice: return pair(srgb(0x0060df), srgb(0x6db3ff))
            case .sunset: return pair(srgb(0xb93a0a), srgb(0xffb07a))
            }
        }

        /// Заливка главной кнопки: во всех настроениях равна своему акцентному тексту.
        /// По решению владельца (02.12) главная кнопка «Системного» тоже постоянная
        /// (#0068da в светлой теме, #419cff в тёмной) и не следует выбору акцента в macOS.
        public static func primaryButtonFill(_ mood: Mood) -> NSColor {
            accentText(mood)
        }

        /// Подпись главной кнопки. Задана для каждого настроения, включая «Системное»
        /// (решение владельца 02.12): белая в светлой теме, #04121f в тёмной.
        public static func primaryButtonText(_ mood: Mood) -> NSColor {
            switch mood {
            case .system: return pair(srgb(0xffffff), srgb(0x04121f))
            case .aurora: return pair(srgb(0xffffff), srgb(0x0d0826))
            case .ice: return pair(srgb(0xffffff), srgb(0x04121f))
            case .sunset: return pair(srgb(0xffffff), srgb(0x2a1004))
            }
        }

        /// Сплошной цвет подложки под стеклом.
        public static func backdropBase(_ mood: Mood) -> NSColor {
            switch mood {
            case .system: return pair(srgb(0xeef0f4), srgb(0x121216))
            case .aurora: return pair(srgb(0xf1eefb), srgb(0x0e0b1f))
            case .ice: return pair(srgb(0xeef3fb), srgb(0x0b1020))
            case .sunset: return pair(srgb(0xfbf1ea), srgb(0x170d0c))
            }
        }

        /// Цветные пятна подложки. У «Системного» пятен нет.
        public static func backdropSpots(_ mood: Mood) -> [NSColor] {
            switch mood {
            case .system:
                return []
            case .aurora:
                return spots(light: [0xd9c8ff, 0xc2e9ff, 0xc9f3df], dark: [0x47238a, 0x153a78, 0x0d5248])
            case .ice:
                return spots(light: [0xbcd6ff, 0xd6e4ff, 0xc4f0ea], dark: [0x1b3a7a, 0x12305a, 0x0c4a52])
            case .sunset:
                return spots(light: [0xffd2b8, 0xffc9dc, 0xffe7a8], dark: [0x7a2d12, 0x6a1f45, 0x5a4410])
            }
        }

        // MARK: - Размеры (§2, §3)

        public enum Layout {
            /// Размер окна, для которого заданы размеры каркаса.
            public static let referenceWindowSize = NSSize(width: 860, height: 600)

            /// Капсулы строки заголовка.
            public static let titleCapsuleHeight: CGFloat = 44
            /// Капсула управления под сценой.
            public static let controlCapsuleHeight: CGFloat = 58
            /// Кнопка внутри капсулы управления.
            public static let controlButtonHeight: CGFloat = 46
            /// Строка настройки — не ниже.
            public static let settingsRowMinHeight: CGFloat = 60
            /// Кнопка записи в «Диктовке».
            public static let recordButtonDiameter: CGFloat = 112
            /// Список групп в «Настройках».
            public static let settingsGroupListWidth: CGFloat = 236

            public static let windowCornerRadius: CGFloat = 20
            public static let stageCornerRadius: CGFloat = 22
            /// Строки и поля: спека задаёт диапазон, конкретное число выбирает экран.
            public static let rowCornerRadiusRange: ClosedRange<CGFloat> = 9...12
            public static let panelBorderWidth: CGFloat = 1

            /// Размытие и насыщенность подложки за стеклом. В G1 не применяются: своей
            /// подложки в приложении ещё нет (G2, G7).
            public static let backdropBlurRadius: CGFloat = 30
            public static let backdropSaturation: CGFloat = 1.7
        }

        // MARK: - Помощники

        private static func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                    green: CGFloat((hex >> 8) & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255,
                    alpha: alpha)
        }

        /// `bestMatch`, а не сравнение имени: варианты «Увеличить контраст» тоже должны
        /// разрешаться в свою светлую или тёмную тему.
        private static func isDark(_ appearance: NSAppearance) -> Bool {
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }

        private static func pair(_ light: NSColor, _ dark: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in isDark(appearance) ? dark : light }
        }

        private static func spots(light: [UInt32], dark: [UInt32]) -> [NSColor] {
            zip(light, dark).map { pair(srgb($0), srgb($1)) }
        }

        private static func surfaceFill(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in
                if KrabEarAccessibility.prefersSolidSurfaces {
                    return NSColor.controlBackgroundColor.withAlphaComponent(1)
                }
                return isDark(appearance) ? dark : light
            }
        }
    }
}

public extension KrabEarTheme.Typography {
    /// Главный текст направления: перевод и диктовка одной колонкой (23 / 32, medium).
    static var focusText: NSFont { .systemFont(ofSize: (23 * scale).rounded(), weight: .medium) }
    /// Интерлиньяж `focusText`.
    static var focusTextLineHeight: CGFloat { (32 * scale).rounded() }
}

/// Матовая панель направления: матовая заливка, сведённая со СВОИМ сплошным цветом подложки
/// настроения, и граница. Итоговый цвет непрозрачен: рабочий стол сквозь панель не виден,
/// даже если под ней забыли положить подложку (решение владельца 2).
/// При «Уменьшить прозрачность» и «Увеличить контраст» — `surface` с плотной границей.
///
/// `NSVisualEffectView` здесь намеренно не используется: `.behindWindow` показал бы рабочий
/// стол, а системный материал добавляет свой тон, и контраст перестал бы считаться из
/// токенов. Просвечивание пятен и размытие появятся вместе с самими пятнами (G7).
@MainActor
public final class GlassFocusPanelView: NSView {

    public enum Fill: Sendable {
        /// Обычная матовая панель: сцена, капсулы.
        case panel
        /// Панель списка действий.
        case actionList
    }

    public enum Corners: Equatable, Sendable {
        case radius(CGFloat)
        /// Полные скругления: радиус — половина высоты.
        case capsule
    }

    public let fill: Fill
    public let corners: Corners
    /// Настроение задаёт цвет подложки, с которым сведена заливка.
    public var mood: KrabEarTheme.GlassFocus.Mood { didSet { refreshAppearance() } }

    public init(
        fill: Fill = .panel,
        corners: Corners = .radius(KrabEarTheme.GlassFocus.Layout.stageCornerRadius),
        mood: KrabEarTheme.GlassFocus.Mood = .standard
    ) {
        self.fill = fill
        self.corners = corners
        self.mood = mood
        super.init(frame: .zero)
        setup()
    }

    public required init?(coder: NSCoder) {
        self.fill = .panel
        self.corners = .radius(KrabEarTheme.GlassFocus.Layout.stageCornerRadius)
        self.mood = .standard
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.borderWidth = KrabEarTheme.GlassFocus.Layout.panelBorderWidth
        layer?.masksToBounds = true
        applyCorners()
        refreshAppearance()
        // CGColor фиксируется при присваивании: смену системных флагов ловим уведомлением.
        // Селекторная подписка снимается сама при деините.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(accessibilityOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    private func applyCorners() {
        switch corners {
        case .radius(let value):
            layer?.cornerCurve = .continuous
            layer?.cornerRadius = value
        case .capsule:
            layer?.cornerCurve = .circular
            layer?.cornerRadius = bounds.height / 2
        }
    }

    /// Пересчитывает цвета слоя для текущей темы и системных флагов доступности.
    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint: NSColor
            switch fill {
            case .panel: tint = KrabEarTheme.GlassFocus.panelFill
            case .actionList: tint = KrabEarTheme.GlassFocus.actionListFill
            }
            let base = KrabEarTheme.GlassFocus.backdropBase(mood)
            layer?.backgroundColor = Self.opaque(tint, over: base).cgColor
            layer?.borderColor = KrabEarTheme.GlassFocus.panelBorder.cgColor
        }
    }

    /// Сводит заливку с подложкой в непрозрачный sRGB-цвет. Вызывать внутри текущей темы
    /// отрисовки. Если цвет не переводится в sRGB, остаётся сама подложка — тоже непрозрачная.
    private static func opaque(_ tint: NSColor, over base: NSColor) -> NSColor {
        guard let top = tint.usingColorSpace(.sRGB), let bottom = base.usingColorSpace(.sRGB) else {
            return base
        }
        let a = top.alphaComponent
        return NSColor(srgbRed: top.redComponent * a + bottom.redComponent * (1 - a),
                       green: top.greenComponent * a + bottom.greenComponent * (1 - a),
                       blue: top.blueComponent * a + bottom.blueComponent * (1 - a),
                       alpha: 1)
    }

    @objc private func accessibilityOptionsDidChange(_ note: Notification) {
        refreshAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance()
    }

    public override func layout() {
        super.layout()
        applyCorners()
    }
}
