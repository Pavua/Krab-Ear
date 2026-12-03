import AppKit

/// Настройки вида «Стекло + Фокус» (спека экранов §1, шаг G2b). Только интерфейс:
/// бэкенд и settings.json не знают об этих ключах.
enum GlassFocusPreferences {
    /// Включение нового вида. По умолчанию выключен; не-булево значение = выключен.
    static let enabledKey = "KrabEar_UseGlassFocus"
    /// Явная тема окна нового вида («светлая»/«тёмная»); нет значения — системная.
    static let appearanceKey = "KrabEar_GlassFocusAppearance"

    enum Appearance: String {
        case light
        case dark
    }

    // RED-заглушки G2b: поведение — следующим коммитом.
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { false }
    static func setEnabled(_ enabled: Bool, _ defaults: UserDefaults = .standard) {}
    static func appearance(_ defaults: UserDefaults = .standard) -> Appearance? { nil }
    static func setAppearance(_ appearance: Appearance?, _ defaults: UserDefaults = .standard) {}
}

extension GlassFocusStatus {
    /// Статус каркаса из фазы записи (RED-заглушка G2b).
    static func projection(phase: DictationPhase) -> GlassFocusStatus { .ready }
}
