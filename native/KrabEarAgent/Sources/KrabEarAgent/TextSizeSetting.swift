import AppKit

/// PR 5c: «Размер текста» — множитель `KrabEarTheme.Typography.scale`.
///
/// Хранится локально в `UserDefaults` (как вариант дизайна `KrabEar_UseClaudeDesign`):
/// это настройка внешнего вида панели, бэкенду она не нужна — без ключа в
/// settings.json и без IPC. Валидация — на чтении: неизвестное или повреждённое
/// значение даёт обычный размер.
enum TextSizeLevel: String, CaseIterable {
    case normal
    case large
    case extraLarge = "extra_large"

    var scale: CGFloat {
        switch self {
        case .normal: return 1.0
        case .large: return 1.07
        case .extraLarge: return 1.15
        }
    }

    var title: String {
        switch self {
        case .normal: return "Обычный"
        case .large: return "Крупный"
        case .extraLarge: return "Очень крупный"
        }
    }

    /// Неизвестное, пустое или не-строковое значение — обычный размер.
    static func from(storedValue: Any?) -> TextSizeLevel {
        (storedValue as? String).flatMap(TextSizeLevel.init(rawValue:)) ?? .normal
    }

    /// Честная подпись под переключателем: масштаб действует только на новые
    /// токены шрифта, непереведённые экраны пока не вырастут.
    static let honestNote = "Крупнее становятся заголовки экранов, названия вкладок и групп настроек, "
        + "карточка «Диктовки» и текст записей «Истории». Подписи и переключатели настроек "
        + "и остальные экраны пока не меняются — они вырастут, когда их переведут на новый шрифт."
}

extension UserDefaults {
    static let krabTextSizeKey = "KrabEar_TextSize"

    var textSizeLevel: TextSizeLevel {
        get { TextSizeLevel.from(storedValue: object(forKey: UserDefaults.krabTextSizeKey)) }
        set { set(newValue.rawValue, forKey: UserDefaults.krabTextSizeKey) }
    }
}

extension KrabEarTheme.Typography {
    /// Единственное место, где присваивается `scale`, — только с главного потока
    /// (шрифты читаются при сборке интерфейса на main). Гейт — `TextSizeSettingTests`.
    @MainActor
    static func applyTextSize(_ level: TextSizeLevel) {
        scale = level.scale
    }

    /// Холодный старт: шапка, вкладки и карточка «Диктовки» — хранимые свойства
    /// контроллера и строятся ДО его `applyVisualTheme()`. Поэтому сохранённый
    /// уровень применяется при запуске до создания панели (`main.swift`).
    @MainActor
    static func applyStoredTextSize(_ defaults: UserDefaults = .standard) {
        applyTextSize(defaults.textSizeLevel)
    }
}
