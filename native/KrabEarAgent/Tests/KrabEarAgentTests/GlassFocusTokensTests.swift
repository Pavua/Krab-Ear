/*
 GlassFocusTokensTests — направление «Стекло + Фокус», шаг G1.

 Спека: docs/design/GLASS_FOCUS_DIRECTION_2026-11.md. Числа контраста считаются из САМИХ
 токенов `KrabEarTheme.GlassFocus` (разрешение NSColor в .aqua / .darkAqua) и сверяются с
 таблицей §4 и порогами: текст ≥ 4.5:1, метки ≥ 3:1. Без окон; флаги доступности
 подменяются через KrabEarAccessibility.

 Пары, которые порог НЕ проходят, перечислены явно с точным числом (храповик): значения
 спеки молча не менялись. Исправили значение — обнови и этот список.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

@MainActor
final class GlassFocusTokensTests: XCTestCase {

    private typealias GF = KrabEarTheme.GlassFocus
    private typealias Mood = KrabEarTheme.GlassFocus.Mood
    private typealias RGB = WCAGContrast.RGB

    private var savedContrast: (() -> Bool)!
    private var savedTransparency: (() -> Bool)!

    override func setUp() {
        super.setUp()
        savedContrast = KrabEarAccessibility.increaseContrast
        savedTransparency = KrabEarAccessibility.reduceTransparency
        KrabEarAccessibility.increaseContrast = { false }
        KrabEarAccessibility.reduceTransparency = { false }
    }

    override func tearDown() {
        KrabEarAccessibility.increaseContrast = savedContrast
        KrabEarAccessibility.reduceTransparency = savedTransparency
        KrabEarTheme.Typography.scale = 1.0
        super.tearDown()
    }

    // MARK: - Помощники

    private struct Theme {
        let name: String
        let appearance: NSAppearance
        let isDark: Bool
    }

    private var themes: [Theme] {
        [
            Theme(name: "светлая", appearance: NSAppearance(named: .aqua)!, isDark: false),
            Theme(name: "тёмная", appearance: NSAppearance(named: .darkAqua)!, isDark: true),
        ]
    }

    private func resolve(_ color: NSColor, in theme: Theme) -> RGB {
        var out: RGB?
        theme.appearance.performAsCurrentDrawingAppearance {
            if let c = color.usingColorSpace(.sRGB) {
                out = RGB(r: Double(c.redComponent), g: Double(c.greenComponent),
                          b: Double(c.blueComponent), a: Double(c.alphaComponent))
            }
        }
        XCTAssertNotNil(out, "цвет не разрешился в sRGB, \(theme.name)")
        return out ?? RGB(r: 0, g: 0, b: 0)
    }

    /// Все цвета подложки настроения: сплошной и пятна.
    private func backdrops(_ mood: Mood, _ theme: Theme) -> [RGB] {
        ([GF.backdropBase(mood)] + GF.backdropSpots(mood)).map { resolve($0, in: theme) }
    }

    /// Слои снизу вверх поверх цвета подложки.
    private func stack(_ layers: [NSColor], over base: RGB, _ theme: Theme) -> RGB {
        layers.reduce(base) { WCAGContrast.blend(resolve($1, in: theme), over: $0) }
    }

    /// Худший контраст по всем цветам подложки настроения.
    private func worst(_ foreground: NSColor, layers: [NSColor], mood: Mood, _ theme: Theme) -> Double {
        let colors = backdrops(mood, theme)
        XCTAssertEqual(colors.count, mood == .system ? 1 : 4, "подложка \(mood.rawValue)")
        let fg = resolve(foreground, in: theme)
        return colors.map { WCAGContrast.ratio(fg, over: stack(layers, over: $0, theme)) }.min() ?? 0
    }

    private func assertColor(_ color: NSColor, _ hex: UInt32, _ alpha: Double, in theme: Theme,
                             _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let actual = resolve(color, in: theme)
        let expected = RGB(hex: hex)
        XCTAssertEqual(actual.r, expected.r, accuracy: 0.001, "\(label) r, \(theme.name)", file: file, line: line)
        XCTAssertEqual(actual.g, expected.g, accuracy: 0.001, "\(label) g, \(theme.name)", file: file, line: line)
        XCTAssertEqual(actual.b, expected.b, accuracy: 0.001, "\(label) b, \(theme.name)", file: file, line: line)
        XCTAssertEqual(actual.a, alpha, accuracy: 0.001, "\(label) alpha, \(theme.name)", file: file, line: line)
    }

    // MARK: - Значения §3

    func test_baseTokens_matchSpecSection3() {
        let light = themes[0], dark = themes[1]
        assertColor(GF.textPrimary, 0x0b0b12, 1, in: light, "текст")
        assertColor(GF.textPrimary, 0xf5f7fb, 1, in: dark, "текст")
        assertColor(GF.textSecondary, 0x0b0b12, 0.70, in: light, "вторичный")
        assertColor(GF.textSecondary, 0xffffff, 0.74, in: dark, "вторичный")
        assertColor(GF.success, 0x1b6e30, 1, in: light, "успех")
        assertColor(GF.success, 0x3ddc68, 1, in: dark, "успех")
        assertColor(GF.panelFill, 0xffffff, 0.68, in: light, "панель")
        assertColor(GF.panelFill, 0x10101c, 0.58, in: dark, "панель")
        assertColor(GF.panelBorder, 0xffffff, 0.92, in: light, "граница")
        assertColor(GF.panelBorder, 0xffffff, 0.16, in: dark, "граница")
        assertColor(GF.actionListFill, 0xffffff, 0.86, in: light, "список действий")
        assertColor(GF.actionListFill, 0x10101c, 0.84, in: dark, "список действий")
        assertColor(GF.hoverHighlight, 0x0a0a1e, 0.07, in: light, "под курсором")
        assertColor(GF.hoverHighlight, 0xffffff, 0.09, in: dark, "под курсором")
    }

    private struct MoodRow {
        let mood: Mood
        let dark: Bool
        let base: UInt32
        let spots: [UInt32]
        let accent: UInt32
        let buttonText: UInt32
    }

    private let moodRows: [MoodRow] = [
        MoodRow(mood: .system, dark: false, base: 0xeef0f4, spots: [], accent: 0x0068da, buttonText: 0xffffff),
        MoodRow(mood: .system, dark: true, base: 0x121216, spots: [], accent: 0x419cff, buttonText: 0x04121f),
        MoodRow(mood: .aurora, dark: false, base: 0xf1eefb, spots: [0xd9c8ff, 0xc2e9ff, 0xc9f3df],
                accent: 0x5a38d6, buttonText: 0xffffff),
        MoodRow(mood: .aurora, dark: true, base: 0x0e0b1f, spots: [0x47238a, 0x153a78, 0x0d5248],
                accent: 0xb3a4ff, buttonText: 0x0d0826),
        MoodRow(mood: .ice, dark: false, base: 0xeef3fb, spots: [0xbcd6ff, 0xd6e4ff, 0xc4f0ea],
                accent: 0x0060df, buttonText: 0xffffff),
        MoodRow(mood: .ice, dark: true, base: 0x0b1020, spots: [0x1b3a7a, 0x12305a, 0x0c4a52],
                accent: 0x6db3ff, buttonText: 0x04121f),
        MoodRow(mood: .sunset, dark: false, base: 0xfbf1ea, spots: [0xffd2b8, 0xffc9dc, 0xffe7a8],
                accent: 0xb93a0a, buttonText: 0xffffff),
        MoodRow(mood: .sunset, dark: true, base: 0x170d0c, spots: [0x7a2d12, 0x6a1f45, 0x5a4410],
                accent: 0xffb07a, buttonText: 0x2a1004),
    ]

    func test_moodTokens_matchSpecTable() {
        XCTAssertEqual(moodRows.count, Mood.allCases.count * themes.count)
        for row in moodRows {
            let theme = themes[row.dark ? 1 : 0]
            let name = row.mood.rawValue
            assertColor(GF.backdropBase(row.mood), row.base, 1, in: theme, "\(name): подложка")
            let spots = GF.backdropSpots(row.mood)
            XCTAssertEqual(spots.count, row.spots.count, "\(name): число пятен")
            for (color, hex) in zip(spots, row.spots) {
                assertColor(color, hex, 1, in: theme, "\(name): пятно")
            }
            assertColor(GF.accentText(row.mood), row.accent, 1, in: theme, "\(name): акцент-текст")
            assertColor(GF.primaryButtonFill(row.mood), row.accent, 1, in: theme, "\(name): кнопка")
            assertColor(GF.primaryButtonText(row.mood), row.buttonText, 1, in: theme,
                        "\(name): подпись кнопки")
        }
    }

    /// Решение владельца 3: по умолчанию «Системное» настроение. Решение владельца 02.12:
    /// его главная кнопка не следует акценту macOS, цвета заливки и подписи постоянные.
    func test_defaultMood_isSystem_withFixedButtonColors() {
        XCTAssertEqual(Mood.standard, .system)
        XCTAssertNotEqual(GF.primaryButtonFill(.system), NSColor.controlAccentColor)
        for theme in themes {
            assertColor(GF.primaryButtonFill(.system), theme.isDark ? 0x419cff : 0x0068da, 1,
                        in: theme, "системная кнопка")
            assertColor(GF.primaryButtonText(.system), theme.isDark ? 0x04121f : 0xffffff, 1,
                        in: theme, "подпись системной кнопки")
        }
        XCTAssertTrue(GF.backdropSpots(.system).isEmpty)
        XCTAssertEqual(Mood.allCases.map(\.title), ["Системное", "Аврора", "Лёд", "Закат"])
    }

    // MARK: - Таблица §4

    private struct ContrastRow {
        let mood: Mood
        let dark: Bool
        let secondary: Double
        let success: Double
        let accent: Double
        let button: Double
    }

    private let section4: [ContrastRow] = [
        ContrastRow(mood: .system, dark: false, secondary: 7.37, success: 6.07, accent: 5.05, button: 5.26),
        ContrastRow(mood: .system, dark: true, secondary: 10.47, success: 10.42, accent: 6.65, button: 6.68),
        ContrastRow(mood: .ice, dark: false, secondary: 7.10, success: 5.61, accent: 4.98, button: 5.62),
        ContrastRow(mood: .aurora, dark: false, secondary: 7.06, success: 5.55, accent: 6.20, button: 7.07),
        ContrastRow(mood: .sunset, dark: false, secondary: 7.13, success: 5.65, accent: 5.11, button: 5.72),
        ContrastRow(mood: .ice, dark: true, secondary: 8.94, success: 8.46, accent: 6.94, button: 8.59),
        ContrastRow(mood: .aurora, dark: true, secondary: 8.73, success: 8.22, accent: 6.83, button: 8.96),
        ContrastRow(mood: .sunset, dark: true, secondary: 8.80, success: 8.26, accent: 8.34, button: 10.00),
    ]

    func test_contrast_matchesSection4Table_andPassesTextThreshold() {
        XCTAssertEqual(section4.count, Mood.allCases.count * themes.count)
        for row in section4 {
            let theme = themes[row.dark ? 1 : 0]
            let name = "\(theme.name) · \(row.mood.rawValue)"
            let panel = [GF.panelFill]
            let measured: [(String, Double, Double)] = [
                ("вторичный", worst(GF.textSecondary, layers: panel, mood: row.mood, theme), row.secondary),
                ("успех", worst(GF.success, layers: panel, mood: row.mood, theme), row.success),
                ("акцент-текст", worst(GF.accentText(row.mood), layers: panel, mood: row.mood, theme), row.accent),
            ]
            for (what, actual, expected) in measured {
                XCTAssertEqual(actual, expected, accuracy: 0.006, "\(name): \(what) расходится с §4")
                XCTAssertGreaterThanOrEqual(actual, 4.5, "\(name): \(what)")
            }

            let text = GF.primaryButtonText(row.mood)
            let fill = GF.primaryButtonFill(row.mood)
            let button = WCAGContrast.ratio(resolve(text, in: theme), over: resolve(fill, in: theme))
            XCTAssertEqual(button, row.button, accuracy: 0.006, "\(name): главная кнопка расходится с §4")
            XCTAssertGreaterThanOrEqual(button, 4.5, "\(name): главная кнопка")
        }
    }

    func test_primaryText_keepsSpecFloor() {
        for theme in themes {
            for mood in Mood.allCases {
                let r = worst(GF.textPrimary, layers: [GF.panelFill], mood: mood, theme)
                // §4: не ниже 13.8, светлая тема — не ниже 17.2 (округление до десятых).
                XCTAssertGreaterThanOrEqual(r, theme.isDark ? 13.8 : 17.15, "\(theme.name) · \(mood.rawValue)")
            }
        }
    }

    func test_hoverRow_secondaryTextMatchesSpecRange() {
        var all: [Double] = []
        for theme in themes {
            for mood in Mood.allCases {
                let layers = [GF.panelFill, GF.hoverHighlight]
                all.append(worst(GF.textSecondary, layers: layers, mood: mood, theme))
                XCTAssertGreaterThanOrEqual(worst(GF.textPrimary, layers: layers, mood: mood, theme), 4.5)
                XCTAssertGreaterThanOrEqual(worst(GF.success, layers: layers, mood: mood, theme), 4.5)
            }
        }
        XCTAssertEqual(all.count, 8)
        XCTAssertEqual(all.min() ?? 0, 6.58, accuracy: 0.006)
        XCTAssertEqual(all.max() ?? 0, 8.83, accuracy: 0.006)
    }

    /// НЕ ПРОХОДИТ 4.5:1 (в таблице §4 этих пар нет): акцентный текст на строке под курсором
    /// поверх матовой панели в светлой теме. Значения спеки не менялись — решать до того, как
    /// экран положит акцентный текст в подсвечиваемую строку.
    private let accentOnHoveredPanelFailures: [String: Double] = [
        "светлая · system": 4.35,
        "светлая · ice": 4.30,
        "светлая · sunset": 4.41,
    ]

    func test_hoverRow_accentText_knownFailuresAreExact() {
        var seen = 0
        for theme in themes {
            for mood in Mood.allCases {
                let name = "\(theme.name) · \(mood.rawValue)"
                let r = worst(GF.accentText(mood), layers: [GF.panelFill, GF.hoverHighlight], mood: mood, theme)
                if let expected = accentOnHoveredPanelFailures[name] {
                    seen += 1
                    XCTAssertEqual(r, expected, accuracy: 0.006, name)
                    XCTAssertLessThan(r, 4.5, name)
                } else {
                    XCTAssertGreaterThanOrEqual(r, 4.5, name)
                }
            }
        }
        XCTAssertEqual(seen, accentOnHoveredPanelFailures.count)
    }

    func test_actionList_textContrast() {
        var accentFailures: [String] = []
        for theme in themes {
            for mood in Mood.allCases {
                let name = "\(theme.name) · \(mood.rawValue)"
                // Список раскрывается и над голой подложкой, и над матовой панелью.
                let surfaces: [(String, [NSColor])] = [
                    ("над подложкой", [GF.actionListFill]),
                    ("над панелью", [GF.panelFill, GF.actionListFill]),
                ]
                for (place, layers) in surfaces {
                    for color in [GF.textPrimary, GF.textSecondary, GF.success, GF.accentText(mood)] {
                        XCTAssertGreaterThanOrEqual(worst(color, layers: layers, mood: mood, theme), 4.5,
                                                    "\(name), список \(place)")
                    }
                    let hovered = layers + [GF.hoverHighlight]
                    for color in [GF.textPrimary, GF.textSecondary, GF.success] {
                        XCTAssertGreaterThanOrEqual(worst(color, layers: hovered, mood: mood, theme), 4.5,
                                                    "\(name), строка списка \(place)")
                    }
                    if worst(GF.accentText(mood), layers: hovered, mood: mood, theme) < 4.5 {
                        accentFailures.append("\(name), \(place)")
                    }
                }
            }
        }
        // НЕ ПРОХОДИТ: ровно одна пара, 4.45:1.
        XCTAssertEqual(accentFailures, ["светлая · system, над подложкой"])
        XCTAssertEqual(worst(GF.accentText(.system), layers: [GF.actionListFill, GF.hoverHighlight],
                             mood: .system, themes[0]), 4.45, accuracy: 0.006)
    }

    // MARK: - Новые токены G2 (спека экранов §0)

    func test_newTokens_matchScreensSpecSection0() {
        let light = themes[0], dark = themes[1]
        assertColor(GF.danger, 0xb00020, 1, in: light, "ошибка")
        assertColor(GF.danger, 0xff9d98, 1, in: dark, "ошибка")
        assertColor(GF.warning, 0x8f3a00, 1, in: light, "предупреждение")
        assertColor(GF.warning, 0xffc078, 1, in: dark, "предупреждение")
        assertColor(GF.dangerSoft, 0xff383c, 0.14, in: light, "подложка ошибки")
        assertColor(GF.dangerSoft, 0xff4245, 0.20, in: dark, "подложка ошибки")
        assertColor(GF.warningSoft, 0xff8d28, 0.16, in: light, "подложка предупреждения")
        assertColor(GF.warningSoft, 0xff9230, 0.20, in: dark, "подложка предупреждения")
        assertColor(GF.successSoft, 0x34c759, 0.16, in: light, "подложка успеха")
        assertColor(GF.successSoft, 0x30d158, 0.20, in: dark, "подложка успеха")
        assertColor(GF.fieldFill, 0xffffff, 0.60, in: light, "поле")
        assertColor(GF.fieldFill, 0xffffff, 0.07, in: dark, "поле")
        assertColor(GF.fieldBorder, 0x0b0b12, 0.50, in: light, "граница поля")
        assertColor(GF.fieldBorder, 0xffffff, 0.45, in: dark, "граница поля")
        assertColor(GF.selectedSegment, 0xffffff, 1, in: light, "выбранный сегмент")
        assertColor(GF.selectedSegment, 0xffffff, 0.22, in: dark, "выбранный сегмент")
    }

    /// Таблица новых токенов §0: худший контраст текста на панели и на своей мягкой подложке
    /// поверх панели, по всем настроениям и всем цветам их подложки. Числа спеки сверены
    /// независимым расчётом до правки кода.
    func test_dangerWarning_contrast_matchesSpecTable() {
        struct Row { let color: NSColor; let soft: NSColor; let dark: Bool; let panel: Double; let onSoft: Double; let what: String }
        let rows: [Row] = [
            Row(color: GF.danger, soft: GF.dangerSoft, dark: false, panel: 6.42, onSoft: 5.37, what: "ошибка"),
            Row(color: GF.danger, soft: GF.dangerSoft, dark: true, panel: 7.43, onSoft: 5.83, what: "ошибка"),
            Row(color: GF.warning, soft: GF.warningSoft, dark: false, panel: 6.64, onSoft: 5.90, what: "предупреждение"),
            Row(color: GF.warning, soft: GF.warningSoft, dark: true, panel: 9.22, onSoft: 6.30, what: "предупреждение"),
        ]
        for row in rows {
            let theme = themes[row.dark ? 1 : 0]
            let onPanel = Mood.allCases.map { worst(row.color, layers: [GF.panelFill], mood: $0, theme) }.min() ?? 0
            let onSoft = Mood.allCases.map {
                worst(row.color, layers: [GF.panelFill, row.soft], mood: $0, theme)
            }.min() ?? 0
            XCTAssertEqual(onPanel, row.panel, accuracy: 0.006, "\(row.what), \(theme.name): на панели")
            XCTAssertEqual(onSoft, row.onSoft, accuracy: 0.006, "\(row.what), \(theme.name): на мягкой подложке")
            XCTAssertGreaterThanOrEqual(onSoft, 4.5)
        }
    }

    /// Остальные пары новых токенов: текст ≥ 4.5, знаки и граница поля ≥ 3, на всех
    /// поверхностях направления, где они встречаются.
    func test_newTokens_pairsPassThresholds() {
        for theme in themes {
            for mood in Mood.allCases {
                let name = "\(theme.name) · \(mood.rawValue)"
                let panel = [GF.panelFill]
                // Ошибка и предупреждение — на панели, строке под курсором, списке действий.
                for color in [GF.danger, GF.warning] {
                    for layers in [panel, panel + [GF.hoverHighlight], [GF.actionListFill],
                                   [GF.panelFill, GF.actionListFill]] {
                        XCTAssertGreaterThanOrEqual(worst(color, layers: layers, mood: mood, theme), 4.5, name)
                    }
                    // Как знак — порог 3:1 и на голой подложке.
                    XCTAssertGreaterThanOrEqual(worst(color, layers: [], mood: mood, theme), 3.0, "\(name): знак")
                }
                // Успех на своей подложке; основной текст на всех трёх мягких подложках.
                XCTAssertGreaterThanOrEqual(worst(GF.success, layers: panel + [GF.successSoft], mood: mood, theme),
                                            4.5, "\(name): успех на successSoft")
                for soft in [GF.dangerSoft, GF.warningSoft, GF.successSoft] {
                    XCTAssertGreaterThanOrEqual(worst(GF.textPrimary, layers: panel + [soft], mood: mood, theme),
                                                4.5, "\(name): текст полосы")
                }
                // Поле и выбранный сегмент: основной и вторичный текст.
                for surface in [GF.fieldFill, GF.selectedSegment] {
                    for color in [GF.textPrimary, GF.textSecondary] {
                        XCTAssertGreaterThanOrEqual(worst(color, layers: panel + [surface], mood: mood, theme),
                                                    4.5, "\(name): текст на поле / сегменте")
                    }
                }
            }
        }
    }

    /// Граница поля — метка элемента, которого больше ничто не выделяет: ≥ 3:1 к панели.
    func test_fieldBorder_contrastToPanel_matchesSpec() {
        for (theme, expected) in zip(themes, [3.57, 4.17]) {
            var ratios: [Double] = []
            for mood in Mood.allCases {
                for backdrop in backdrops(mood, theme) {
                    let panel = stack([GF.panelFill], over: backdrop, theme)
                    ratios.append(WCAGContrast.ratio(resolve(GF.fieldBorder, in: theme), over: panel))
                }
            }
            XCTAssertEqual(ratios.min() ?? 0, expected, accuracy: 0.006, theme.name)
            XCTAssertGreaterThanOrEqual(ratios.min() ?? 0, 3.0, theme.name)
        }
    }

    /// Сплошной вид: новые токены держат пороги и на `surface`.
    func test_newTokens_solidSurface() {
        KrabEarAccessibility.reduceTransparency = { true }
        KrabEarAccessibility.increaseContrast = { true }
        for theme in themes {
            var surface = resolve(.controlBackgroundColor, in: theme)
            surface.a = 1
            for (color, soft) in [(GF.danger, GF.dangerSoft), (GF.warning, GF.warningSoft), (GF.success, GF.successSoft)] {
                let fg = resolve(color, in: theme)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(fg, over: surface), 4.5, theme.name)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(fg, over: stack([soft], over: surface, theme)), 4.5,
                                            theme.name)
            }
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(resolve(GF.fieldBorder, in: theme), over: surface), 3.0)
        }
    }

    /// Кольцо фокуса — сплошной акцентный текст настроения (правило цвета 2): ≥ 3:1 к подложке
    /// (спека направления §4: не ниже 3.80) и к панели.
    func test_focusRing_accentText_atLeast3() {
        var all: [Double] = []
        for theme in themes {
            for mood in Mood.allCases {
                all.append(worst(GF.accentText(mood), layers: [], mood: mood, theme))
                XCTAssertGreaterThanOrEqual(worst(GF.accentText(mood), layers: [GF.panelFill], mood: mood, theme), 3.0)
            }
        }
        XCTAssertEqual(all.min() ?? 0, 3.80, accuracy: 0.006)
    }

    /// Метки (индикатор «идёт», значок успеха) и граница главной кнопки — порог 3:1.
    func test_marks_atLeast3_onAllDirectionSurfaces() {
        let surfaces: [[NSColor]] = [
            [],
            [GF.panelFill],
            [GF.panelFill, GF.hoverHighlight],
            [GF.actionListFill],
            [GF.actionListFill, GF.hoverHighlight],
        ]
        for theme in themes {
            for mood in Mood.allCases {
                let name = "\(theme.name) · \(mood.rawValue)"
                for layers in surfaces {
                    for color in [GF.accentText(mood), GF.success] {
                        XCTAssertGreaterThanOrEqual(worst(color, layers: layers, mood: mood, theme), 3.0, name)
                    }
                }
                let fill = GF.primaryButtonFill(mood)
                XCTAssertGreaterThanOrEqual(worst(fill, layers: [GF.panelFill], mood: mood, theme), 3.0,
                                            "\(name): кнопка на панели")
            }
        }
    }

    /// Пример §4, почему нужна своя подложка: тёмная панель над белыми обоями не проходит.
    func test_darkPanelOverWhiteDesktop_failsBothTextThresholds() {
        let dark = themes[1]
        let background = stack([GF.panelFill], over: RGB(hex: 0xffffff), dark)
        let primary = WCAGContrast.ratio(resolve(GF.textPrimary, in: dark), over: background)
        let secondary = WCAGContrast.ratio(resolve(GF.textSecondary, in: dark), over: background)
        XCTAssertEqual(primary, 4.30, accuracy: 0.006)
        XCTAssertEqual(secondary, 3.34, accuracy: 0.006)
    }

    // MARK: - Сплошной вид

    /// Правило цвета 5 (спека экранов §0, решение № 11): панель сплошная при любом из двух
    /// флагов, но плотная граница `border-strong` — только при «Увеличить контраст». При одной
    /// «Уменьшить прозрачность» граница обычная `border` (0.10 / 0.15): она декоративна, смысл
    /// панели несёт заливка. До G2 код давал `border-strong` в обоих случаях.
    func test_solidFallback_eitherFlag_opaqueSurface_strongBorderOnlyWithIncreaseContrast() {
        let flags: [(String, Bool, Bool)] = [
            ("уменьшить прозрачность", true, false),
            ("увеличить контраст", false, true),
            ("оба", true, true),
        ]
        for (flagName, transparency, contrast) in flags {
            KrabEarAccessibility.reduceTransparency = { transparency }
            KrabEarAccessibility.increaseContrast = { contrast }
            for theme in themes {
                let name = "\(theme.name), \(flagName)"
                var surface = resolve(.controlBackgroundColor, in: theme)
                surface.a = 1
                for fill in [GF.panelFill, GF.actionListFill] {
                    let actual = resolve(fill, in: theme)
                    XCTAssertEqual(actual.a, 1, accuracy: 0.001, name)
                    XCTAssertEqual(actual.r, surface.r, accuracy: 0.001, name)
                    XCTAssertEqual(actual.g, surface.g, accuracy: 0.001, name)
                    XCTAssertEqual(actual.b, surface.b, accuracy: 0.001, name)
                }
                let border = resolve(GF.panelBorder, in: theme)
                if contrast {
                    assertColor(GF.panelBorder, theme.isDark ? 0xffffff : 0x000000, 0.60, in: theme, flagName)
                    XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(border, over: surface), 3.0, "\(name): граница")
                } else {
                    assertColor(GF.panelBorder, theme.isDark ? 0xffffff : 0x000000,
                                theme.isDark ? 0.15 : 0.10, in: theme, "\(flagName): обычная граница")
                }
                let hovered = stack([GF.hoverHighlight], over: surface, theme)
                for mood in Mood.allCases {
                    for color in [GF.textPrimary, GF.textSecondary, GF.success, GF.accentText(mood)] {
                        let fg = resolve(color, in: theme)
                        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(fg, over: surface), 4.5,
                                                    "\(name) · \(mood.rawValue)")
                        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(fg, over: hovered), 4.5,
                                                    "\(name) · \(mood.rawValue), под курсором")
                    }
                    // Плотная граница видна и со стороны подложки, на любом её цвете.
                    guard contrast else { continue }
                    for backdrop in backdrops(mood, theme) {
                        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(border, over: backdrop), 3.0,
                                                    "\(name) · \(mood.rawValue): граница к подложке")
                    }
                }
            }
        }
    }

    /// Правило цвета 4 (решение владельца № 8, значения — № 11): при «Увеличить контраст»
    /// вторичный текст плотнее — `rgba(11,11,18,0.86)` / `rgba(255,255,255,0.88)`.
    /// Одна «Уменьшить прозрачность» вторичный текст не меняет.
    func test_increaseContrast_secondaryTextDenser() {
        let light = themes[0], dark = themes[1]
        KrabEarAccessibility.increaseContrast = { true }
        assertColor(GF.textSecondary, 0x0b0b12, 0.86, in: light, "вторичный, увеличить контраст")
        assertColor(GF.textSecondary, 0xffffff, 0.88, in: dark, "вторичный, увеличить контраст")
        KrabEarAccessibility.increaseContrast = { false }
        KrabEarAccessibility.reduceTransparency = { true }
        assertColor(GF.textSecondary, 0x0b0b12, 0.70, in: light, "вторичный, уменьшить прозрачность")
        assertColor(GF.textSecondary, 0xffffff, 0.74, in: dark, "вторичный, уменьшить прозрачность")
    }

    // MARK: - Матовая панель

    private func layerColor(_ cg: CGColor?, in theme: Theme) -> RGB {
        guard let cg, let color = NSColor(cgColor: cg) else {
            XCTFail("у слоя панели нет цвета, \(theme.name)")
            return RGB(r: 0, g: 0, b: 0)
        }
        return resolve(color, in: theme)
    }

    /// Панель сама сводит заливку с подложкой настроения: её цвет непрозрачен и не зависит
    /// от того, что лежит за ней (в том числе от рабочего стола).
    func test_panelView_isOpaqueCompositeOverOwnBackdrop() {
        for theme in themes {
            for mood in Mood.allCases {
                for fill in [GlassFocusPanelView.Fill.panel, .actionList] {
                    let name = "\(theme.name) · \(mood.rawValue)"
                    let panel = GlassFocusPanelView(fill: fill)
                    panel.mood = mood
                    panel.appearance = theme.appearance
                    panel.refreshAppearance()
                    let token = fill == .panel ? GF.panelFill : GF.actionListFill
                    let expected = stack([token], over: resolve(GF.backdropBase(mood), in: theme), theme)
                    let actual = layerColor(panel.layer?.backgroundColor, in: theme)
                    XCTAssertEqual(actual.a, 1, accuracy: 0.001, name)
                    XCTAssertEqual(actual.r, expected.r, accuracy: 0.01, name)
                    XCTAssertEqual(actual.g, expected.g, accuracy: 0.01, name)
                    XCTAssertEqual(actual.b, expected.b, accuracy: 0.01, name)
                    for color in [GF.textPrimary, GF.textSecondary, GF.success, GF.accentText(mood)] {
                        XCTAssertGreaterThanOrEqual(
                            WCAGContrast.ratio(resolve(color, in: theme), over: actual), 4.5, name)
                    }
                    XCTAssertEqual(layerColor(panel.layer?.borderColor, in: theme).a,
                                   theme.isDark ? 0.16 : 0.92, accuracy: 0.01, name)
                    XCTAssertEqual(panel.layer?.borderWidth ?? 0, 1, accuracy: 0.001)
                }
            }
        }
    }

    func test_panelView_defaultsToStandardMood() {
        XCTAssertEqual(GlassFocusPanelView().mood, .system)
    }

    func test_panelView_becomesSolidOnAccessibilityNotification() {
        let theme = themes[1]
        let panel = GlassFocusPanelView()
        panel.appearance = theme.appearance
        panel.refreshAppearance()
        let matte = stack([GF.panelFill], over: resolve(GF.backdropBase(.system), in: theme), theme)
        XCTAssertEqual(layerColor(panel.layer?.backgroundColor, in: theme).r, matte.r, accuracy: 0.01)

        for (transparency, contrast) in [(true, false), (false, true)] {
            KrabEarAccessibility.reduceTransparency = { transparency }
            KrabEarAccessibility.increaseContrast = { contrast }
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)

            let surface = resolve(.controlBackgroundColor, in: theme)
            let actual = layerColor(panel.layer?.backgroundColor, in: theme)
            XCTAssertEqual(actual.a, 1, accuracy: 0.001)
            XCTAssertEqual(actual.r, surface.r, accuracy: 0.01)
            XCTAssertEqual(actual.b, surface.b, accuracy: 0.01)
            // Правило цвета 5: плотная граница — только при «Увеличить контраст».
            XCTAssertEqual(layerColor(panel.layer?.borderColor, in: theme).a, contrast ? 0.60 : 0.15,
                           accuracy: 0.01)
        }

        KrabEarAccessibility.reduceTransparency = { false }
        KrabEarAccessibility.increaseContrast = { false }
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertEqual(layerColor(panel.layer?.backgroundColor, in: theme).r, matte.r, accuracy: 0.01)
        XCTAssertEqual(layerColor(panel.layer?.borderColor, in: theme).a, 0.16, accuracy: 0.01)
    }

    func test_panelView_corners() {
        let stage = GlassFocusPanelView()
        XCTAssertEqual(stage.layer?.cornerRadius ?? 0, 22, accuracy: 0.001)
        XCTAssertTrue(stage.layer?.masksToBounds ?? false)

        let capsule = GlassFocusPanelView(corners: .capsule)
        capsule.frame = NSRect(x: 0, y: 0, width: 300, height: GF.Layout.controlCapsuleHeight)
        capsule.layout()
        XCTAssertEqual(capsule.layer?.cornerRadius ?? 0, 29, accuracy: 0.001)
    }

    // MARK: - Текст и размеры

    func test_focusText_is23Medium_andFollowsTextSize() {
        XCTAssertEqual(KrabEarTheme.Typography.focusText.pointSize, 23, accuracy: 0.1)
        XCTAssertEqual(KrabEarTheme.Typography.focusTextLineHeight, 32, accuracy: 0.1)
        XCTAssertEqual(KrabEarTheme.Typography.focusText,
                       NSFont.systemFont(ofSize: 23, weight: .medium))
        KrabEarTheme.Typography.scale = 1.07
        XCTAssertEqual(KrabEarTheme.Typography.focusText.pointSize, 25, accuracy: 0.6)
        XCTAssertEqual(KrabEarTheme.Typography.focusTextLineHeight, 34, accuracy: 0.6)
        KrabEarTheme.Typography.scale = 1.15
        XCTAssertEqual(KrabEarTheme.Typography.focusText.pointSize, 26, accuracy: 0.6)
        XCTAssertEqual(KrabEarTheme.Typography.focusTextLineHeight, 37, accuracy: 0.6)
    }

    /// §3: мельче `captionLarge` (13) в новом виде нет ничего.
    func test_directionTypeRoles_neverBelow13() {
        let roles: [NSFont] = [
            KrabEarTheme.Typography.pageTitle,
            KrabEarTheme.Typography.groupTitle,
            KrabEarTheme.Typography.focusText,
            KrabEarTheme.Typography.bodyLarge,
            KrabEarTheme.Typography.captionLarge,
        ]
        for font in roles {
            XCTAssertGreaterThanOrEqual(font.pointSize, 13)
        }
    }

    func test_layout_matchesSpecSizes() {
        XCTAssertEqual(GF.Layout.referenceWindowSize, NSSize(width: 860, height: 600))
        XCTAssertEqual(GF.Layout.titleCapsuleHeight, 44)
        XCTAssertEqual(GF.Layout.controlCapsuleHeight, 58)
        XCTAssertEqual(GF.Layout.controlButtonHeight, 46)
        XCTAssertEqual(GF.Layout.settingsRowMinHeight, 60)
        XCTAssertEqual(GF.Layout.recordButtonDiameter, 112)
        XCTAssertEqual(GF.Layout.settingsGroupListWidth, 236)
        XCTAssertEqual(GF.Layout.windowCornerRadius, 20)
        XCTAssertEqual(GF.Layout.stageCornerRadius, 22)
        XCTAssertEqual(GF.Layout.rowCornerRadiusRange, 9...12)
        XCTAssertEqual(GF.Layout.backdropBlurRadius, 30)
        XCTAssertEqual(GF.Layout.backdropSaturation, 1.7, accuracy: 0.001)
    }
}
