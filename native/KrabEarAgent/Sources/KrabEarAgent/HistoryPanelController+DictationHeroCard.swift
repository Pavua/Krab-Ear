/*
 HistoryPanelController+DictationHeroCard.swift

 Помощники экрана «Диктовка». Прежняя карточка «Быстрый обзор» (чипы 9/12 pt)
 заменена DictationHeroView (редизайн 2026-11, PR 2): сводка теперь в карточке
 кнопки записи, без второго обзора в списке настроек.
*/

import AppKit

extension HistoryPanelController {

    /// Returns user-facing string для current hotkey.
    /// Settings stores enum-like strings: "right_option_toggle", "left_option_toggle", "any_option".
    func currentHotkeyLabel() -> String {
        let key = settingsProvider().hotkey
        if key.hasPrefix("right_option") { return "⌥ Right" }
        if key.hasPrefix("left_option")  { return "⌥ Left" }
        if key.hasPrefix("any_option")   { return "⌥ Any" }
        return "⌥"
    }

    /// Заголовок группы настроек (PR 5a): 17 pt semibold по `Typography.scale`,
    /// основным цветом и без капслока — читается с плохим зрением. Группу выделяет
    /// размер и начертание, а не цвет. `identifier` — для тестов раскладки.
    func makeCategoryHeader(text: String, identifier: String? = nil) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = KrabEarTheme.Typography.groupTitle
        label.textColor = KrabEarTheme.Colors.textPrimary
        label.translatesAutoresizingMaskIntoConstraints = false
        // Подпись вне стека (в обёртке): общее правило подписей её не видит — сокращаем сами.
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(250), for: .horizontal)

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        if let identifier { container.identifier = NSUserInterfaceItemIdentifier(identifier) }
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: KrabEarTheme.Metrics.standard),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        return container
    }
}
