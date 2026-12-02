/*
 AccessibilityContrastTests — контраст токенов KrabEarTheme (карточка A2, WCAG 2.x AA).

 Без окон: цвета разрешаются через NSAppearance.performAsCurrentDrawingAppearance.
 Фоны — фиксированные эталоны sRGB (значения системных фонов macOS, приближение:
 светлая тема windowBackground ≈ #ECECEC, controlBackground #FFFFFF; тёмная ≈ #323232 /
 #1E1E1E) плюс реальный windowBackgroundColor текущей ОС — так тест не зависит от точных
 значений конкретной версии macOS.

 Покрытие:
   - чистая математика контраста (эталонные пары);
   - textMuted/textDisabled/textTertiary ≥ 4.5:1, иерархия textMuted < textSecondary;
   - success/warning/error ≥ 4.5:1 (используются и как текст);
   - «Увеличить контраст» делает вторичные тексты ≥ 7:1;
   - «Уменьшить движение» обнуляет длительность Motion.animate (флаг подменяется);
   - исходники двух файлов настроек не содержат захардкоженных системных цветов и шрифтов < 12 pt.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

/// Чистая математика WCAG 2.x (без AppKit): относительная яркость и коэффициент контраста.
enum WCAGContrast {
    struct RGB: Sendable {
        var r: Double, g: Double, b: Double, a: Double
        init(r: Double, g: Double, b: Double, a: Double = 1) {
            self.r = r; self.g = g; self.b = b; self.a = a
        }
        /// Из 0xRRGGBB.
        init(hex: UInt32) {
            self.init(r: Double((hex >> 16) & 0xff) / 255,
                      g: Double((hex >> 8) & 0xff) / 255,
                      b: Double(hex & 0xff) / 255)
        }
    }

    static func linear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    static func luminance(_ c: RGB) -> Double {
        0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    /// Смешивание полупрозрачного переднего цвета со сплошным фоном.
    static func blend(_ fg: RGB, over bg: RGB) -> RGB {
        RGB(r: fg.r * fg.a + bg.r * (1 - fg.a),
            g: fg.g * fg.a + bg.g * (1 - fg.a),
            b: fg.b * fg.a + bg.b * (1 - fg.a))
    }

    static func ratio(_ fg: RGB, over bg: RGB) -> Double {
        let l1 = luminance(blend(fg, over: RGB(r: bg.r, g: bg.g, b: bg.b)))
        let l2 = luminance(RGB(r: bg.r, g: bg.g, b: bg.b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}

@MainActor
final class AccessibilityContrastTests: XCTestCase {

    private var savedContrast: (() -> Bool)!
    private var savedMotion: (() -> Bool)!

    override func setUp() {
        super.setUp()
        savedContrast = KrabEarAccessibility.increaseContrast
        savedMotion = KrabEarAccessibility.reduceMotion
        KrabEarAccessibility.increaseContrast = { false }
        KrabEarAccessibility.reduceMotion = { false }
    }

    override func tearDown() {
        KrabEarAccessibility.increaseContrast = savedContrast
        KrabEarAccessibility.reduceMotion = savedMotion
        super.tearDown()
    }

    // MARK: - Помощники

    private struct Surface {
        let name: String
        let appearance: NSAppearance
        let background: WCAGContrast.RGB
    }

    private func resolve(_ color: NSColor, in appearance: NSAppearance) -> WCAGContrast.RGB {
        var out = WCAGContrast.RGB(r: 0, g: 0, b: 0)
        appearance.performAsCurrentDrawingAppearance {
            if let c = color.usingColorSpace(.sRGB) {
                out = WCAGContrast.RGB(r: Double(c.redComponent), g: Double(c.greenComponent),
                                       b: Double(c.blueComponent), a: Double(c.alphaComponent))
            }
        }
        return out
    }

    /// Эталонные фоны + реальный windowBackgroundColor текущей ОС в обеих темах.
    private func surfaces() -> [Surface] {
        let light = NSAppearance(named: .aqua)!
        let dark = NSAppearance(named: .darkAqua)!
        var real = [Surface]()
        for (name, ap) in [("светлая", light), ("тёмная", dark)] {
            var bg = resolve(.windowBackgroundColor, in: ap)
            bg.a = 1
            real.append(Surface(name: "\(name), системный windowBackground", appearance: ap, background: bg))
        }
        return [
            Surface(name: "светлая, #ECECEC", appearance: light, background: .init(hex: 0xECECEC)),
            Surface(name: "светлая, #FFFFFF", appearance: light, background: .init(hex: 0xFFFFFF)),
            Surface(name: "тёмная, #323232", appearance: dark, background: .init(hex: 0x323232)),
            Surface(name: "тёмная, #1E1E1E", appearance: dark, background: .init(hex: 0x1E1E1E)),
        ] + real
    }

    private func ratio(_ color: NSColor, on surface: Surface) -> Double {
        WCAGContrast.ratio(resolve(color, in: surface.appearance), over: surface.background)
    }

    // MARK: - Математика

    func test_contrastMath_referencePairs() {
        let black = WCAGContrast.RGB(hex: 0x000000), white = WCAGContrast.RGB(hex: 0xFFFFFF)
        XCTAssertEqual(WCAGContrast.ratio(black, over: white), 21.0, accuracy: 0.01)
        XCTAssertEqual(WCAGContrast.ratio(white, over: white), 1.0, accuracy: 0.001)
        // Известная эталонная пара: #767676 на белом — 4.54:1 (минимальный серый для AA).
        XCTAssertEqual(WCAGContrast.ratio(.init(hex: 0x767676), over: white), 4.54, accuracy: 0.02)
        // Полупрозрачный чёрный 26% на #ECECEC (прежний tertiaryLabel) — провал AA, ≈ 1.86.
        XCTAssertEqual(WCAGContrast.ratio(.init(r: 0, g: 0, b: 0, a: 0.26), over: .init(hex: 0xECECEC)),
                       1.86, accuracy: 0.03)
    }

    // MARK: - Текстовые токены

    func test_textMuted_textDisabled_textTertiary_atLeast4_5_inBothAppearances() {
        let tokens: [(String, NSColor)] = [
            ("textMuted", KrabEarTheme.Colors.textMuted),
            ("textDisabled", KrabEarTheme.Colors.textDisabled),
            ("textTertiary", KrabEarTheme.Colors.textTertiary),
        ]
        for surface in surfaces() {
            for (name, color) in tokens {
                let r = ratio(color, on: surface)
                XCTAssertGreaterThanOrEqual(r, 4.5, "\(name) на фоне «\(surface.name)»: \(r)")
            }
        }
    }

    func test_textSecondary_atLeast4_5_andStrongerThanMuted() {
        for surface in surfaces() {
            let secondary = ratio(KrabEarTheme.Colors.textSecondary, on: surface)
            let muted = ratio(KrabEarTheme.Colors.textMuted, on: surface)
            XCTAssertGreaterThanOrEqual(secondary, 4.5, "textSecondary, «\(surface.name)»: \(secondary)")
            XCTAssertGreaterThan(secondary, muted, "иерархия: secondary сильнее muted, «\(surface.name)»")
        }
    }

    func test_textInactive_staysWeak_forGenuinelyDisabledControls() {
        // textInactive = прежнее значение textDisabled (tertiaryLabel): намеренно слабое,
        // допустимо только для отключённых контролов (WCAG 1.4.3 их не нормирует).
        for surface in surfaces() {
            let inactive = ratio(KrabEarTheme.Colors.textInactive, on: surface)
            let muted = ratio(KrabEarTheme.Colors.textMuted, on: surface)
            XCTAssertLessThan(inactive, 3.0, "textInactive, «\(surface.name)»: \(inactive)")
            XCTAssertGreaterThan(muted, inactive, "muted читаемее inactive, «\(surface.name)»")
        }
    }

    func test_textDisabled_isStableSharedInstance_soEqualityHolds() {
        // На `==` между обращениями держатся существующие тесты (textTertiary == textDisabled).
        XCTAssertTrue(KrabEarTheme.Colors.textDisabled === KrabEarTheme.Colors.textMuted)
        XCTAssertTrue(KrabEarTheme.Colors.textTertiary === KrabEarTheme.Colors.textDisabled)
        XCTAssertTrue(KrabEarTheme.Colors.success === KrabEarTheme.Colors.success)
        XCTAssertTrue(KrabEarTheme.Colors.warning === KrabEarTheme.Colors.warning)
        XCTAssertTrue(KrabEarTheme.Colors.error === KrabEarTheme.Colors.error)
    }

    // MARK: - Статус-цвета (текст и значки)

    func test_successWarningError_atLeast4_5_inBothAppearances() {
        let tokens: [(String, NSColor)] = [
            ("success", KrabEarTheme.Colors.success),
            ("warning", KrabEarTheme.Colors.warning),
            ("error", KrabEarTheme.Colors.error),
        ]
        for surface in surfaces() {
            for (name, color) in tokens {
                let r = ratio(color, on: surface)
                XCTAssertGreaterThanOrEqual(r, 4.5, "\(name) на фоне «\(surface.name)»: \(r)")
            }
        }
    }

    // MARK: - Увеличить контраст

    func test_increaseContrast_secondaryAndMuted_atLeast7() {
        KrabEarAccessibility.increaseContrast = { true }
        for surface in surfaces() {
            for (name, color) in [("textSecondary", KrabEarTheme.Colors.textSecondary),
                                  ("textMuted", KrabEarTheme.Colors.textMuted)] {
                let r = ratio(color, on: surface)
                XCTAssertGreaterThanOrEqual(r, 7.0, "\(name) при Increase Contrast, «\(surface.name)»: \(r)")
            }
        }
    }

    func test_increaseContrast_makesMutedDenserThanNormal() {
        for surface in surfaces() {
            KrabEarAccessibility.increaseContrast = { false }
            let normal = ratio(KrabEarTheme.Colors.textMuted, on: surface)
            KrabEarAccessibility.increaseContrast = { true }
            let strong = ratio(KrabEarTheme.Colors.textMuted, on: surface)
            XCTAssertGreaterThan(strong, normal, "«\(surface.name)»")
        }
    }

    // MARK: - Уменьшить движение

    func test_motionAnimate_reduceMotion_zeroesDuration() {
        var observed: TimeInterval = -1
        KrabEarAccessibility.reduceMotion = { true }
        KrabEarTheme.Motion.animate(duration: 0.4, easing: KrabEarTheme.Motion.Easing.easeOut) {
            observed = NSAnimationContext.current.duration
        }
        XCTAssertEqual(observed, 0, accuracy: 0.0001, "при Reduce Motion анимация мгновенная")

        KrabEarAccessibility.reduceMotion = { false }
        KrabEarTheme.Motion.animate(duration: 0.4, easing: KrabEarTheme.Motion.Easing.easeOut) {
            observed = NSAnimationContext.current.duration
        }
        XCTAssertEqual(observed, 0.4, accuracy: 0.0001, "без Reduce Motion длительность сохраняется")
    }

    // MARK: - Гейт исходников: настройки без захардкоженных цветов/шрифтов

    /// В двух файлах настроек не должно быть системных цветов-литералов (они дают провал AA
    /// в светлой теме) и шрифтов < 12 pt: только токены `KrabEarTheme`.
    func test_settingsSources_haveNoHardcodedColorsOrSmallFonts() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent")
        let files = ["HistoryPanelController+Settings.swift", "HistoryPanelController+Settings+ClaudeDesign.swift"]
        let colorLiteral = try NSRegularExpression(
            pattern: #"\.system(Red|Green|Orange|Blue|Yellow|Gray|Pink|Purple|Teal|Indigo|Brown)\b|NSColor\.(red|green|blue|orange|yellow|gray|white|black)\b|NSColor\(|secondaryLabelColor|tertiaryLabelColor|controlAccentColor"#)
        let fontSize = try NSRegularExpression(pattern: #"ofSize:\s*([0-9]+(?:\.[0-9]+)?)"#)
        var problems: [String] = []
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertGreaterThan(text.count, 1000, "\(file) не прочитан")
            for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("//") || line.hasPrefix("*") || line.hasPrefix("/*") { continue }
                let range = NSRange(line.startIndex..., in: line)
                if colorLiteral.firstMatch(in: line, range: range) != nil {
                    problems.append("\(file):\(index + 1) захардкоженный цвет: \(line)")
                }
                for m in fontSize.matches(in: line, range: range) {
                    guard let r = Range(m.range(at: 1), in: line), let size = Double(line[r]) else { continue }
                    if size < Double(KrabEarTheme.Typography.minimumPointSize) {
                        problems.append("\(file):\(index + 1) шрифт \(size) pt < 12: \(line)")
                    }
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(problems)")
    }
}
