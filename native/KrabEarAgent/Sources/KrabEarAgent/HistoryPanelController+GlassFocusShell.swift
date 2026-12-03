import AppKit

/// Подключение каркаса «Стекло + Фокус» к окну панели (шаг G2b). RED-заглушки: поведение —
/// следующим коммитом.
extension HistoryPanelController {
    static let glassFocusToggleIdentifier = NSUserInterfaceItemIdentifier("glass_focus_toggle")

    var glassFocusShell: GlassFocusShellView? { nil }

    func applyPanelShellMode() {}
}
