/*
 ToastAnnouncer — озвучка тостов через VoiceOver.

 Тост-панели не берут фокус (nonactivating), поэтому без явного объявления
 VoiceOver о тосте не узнает. Объявление идёт через
 NSAccessibility.announcementRequested; приоритет зависит от severity:
 info/warn — medium (не перебивает речь), error/critical — high.

 Отправка вынесена в инжектируемый `Poster`, чтобы тесты подменяли её
 и не трогали реальный VoiceOver.
*/

import AppKit

@MainActor
final class ToastAnnouncer {

    /// Отправитель объявления: (элемент-источник, текст, приоритет).
    typealias Poster = @MainActor (_ element: Any, _ text: String, _ priority: NSAccessibilityPriorityLevel) -> Void

    private let poster: Poster

    /// `poster == nil` — боевая отправка через NSAccessibility.
    init(poster: Poster? = nil) {
        self.poster = poster ?? ToastAnnouncer.systemPoster
    }

    /// Боевая отправка: объявление от переданного элемента (панель тоста).
    private static let systemPoster: Poster = { element, text, priority in
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: priority.rawValue]
        )
    }

    /// error/critical перебивают текущую речь; info/warn — нет.
    static func priority(forSeverity severity: String) -> NSAccessibilityPriorityLevel {
        switch severity {
        case "error", "critical": return .high
        default: return .medium
        }
    }

    /// Текст объявления: слово severity + сообщение (цвет и глиф VoiceOver не передают).
    static func text(forSeverity severity: String, message: String) -> String {
        "\(KrabEarTheme.severityLabel(for: severity)): \(message)"
    }

    /// Объявляет тост. Пустое сообщение не озвучивается.
    func announce(message: String, severity: String, element: Any) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        poster(
            element,
            Self.text(forSeverity: severity, message: trimmed),
            Self.priority(forSeverity: severity)
        )
    }
}
