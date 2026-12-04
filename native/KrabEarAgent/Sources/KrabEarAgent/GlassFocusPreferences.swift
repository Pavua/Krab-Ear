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

    /// Только настоящее булево `true` включает вид: строка, число и повреждённое значение — выключен.
    /// `as? Bool` пропустил бы число 1 (NSNumber мостится в Bool), поэтому сверяем тип CFBoolean.
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        guard let value = defaults.object(forKey: enabledKey) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    /// Сначала удаляем ключ: UserDefaults считает число 1 равным `true` и не перезаписывает
    /// его, а число `isEnabled` не примет (поймано CI: `test_preference_defaultOff_garbageOff`).
    static func setEnabled(_ enabled: Bool, _ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: enabledKey)
        defaults.set(enabled, forKey: enabledKey)
    }

    static func appearance(_ defaults: UserDefaults = .standard) -> Appearance? {
        (defaults.string(forKey: appearanceKey)).flatMap(Appearance.init(rawValue:))
    }

    /// `nil` — вернуть системную тему (ключ удаляется).
    static func setAppearance(_ appearance: Appearance?, _ defaults: UserDefaults = .standard) {
        if let appearance {
            defaults.set(appearance.rawValue, forKey: appearanceKey)
        } else {
            defaults.removeObject(forKey: appearanceKey)
        }
    }
}

extension GlassFocusStatus {
    /// Статус каркаса из фазы записи (тот же опрос `get_recording_state`, что кормит
    /// карточку «Диктовка»; отдельного опроса у каркаса нет, пока он в видимом окне общий опрос
    /// идёт в любом разделе). Операции бэкенда — отдельный шаг.
    /// Фазы записи нет или она устарела: не «Готов» и не «Запись» (замечание гейта G2b P2-1).
    static let unknown = GlassFocusStatus(.neutral, "Проверяю…")
    /// Сколько секунд фаза из опроса считается свежей (опрос раз в 0,9 с).
    static let phaseFreshness: TimeInterval = 3

    /// Статус из фазы с учётом свежести ответа.
    /// До первого ответа и при ответе старше `phaseFreshness` — `unknown`: в шапке не должно
    /// стоять «Готов», пока микрофон пишет, и «Запись · 00:12» после остановки хоткеем.
    static func projection(phase: DictationPhase, updatedAt: Date?, now: Date) -> GlassFocusStatus {
        guard let updatedAt, now.timeIntervalSince(updatedAt) <= phaseFreshness else { return .unknown }
        return projection(phase: phase)
    }

    static func projection(phase: DictationPhase) -> GlassFocusStatus {
        switch phase {
        case .idle:
            return .ready
        case .recording(let seconds):
            return GlassFocusStatus(.recording, "Запись · \(HistoryPanelController.formatDuration(seconds))")
        case .finalizing:
            return GlassFocusStatus(.working, "Распознаю…")
        case .offline:
            return GlassFocusStatus(.error, "Нет связи")
        }
    }
}
