import AppKit

/*
 Копирование из панелей с честным итогом.

 `NSPasteboard.setString` может вернуть `false` (буфер к этому моменту уже очищен), поэтому
 «скопировано» говорится только после подтверждённой записи, а сбой всегда виден пользователю.
 Оба шва — замыкания: тесты не трогают общий буфер обмена и не открывают окон.
*/

@MainActor
struct PanelClipboard {
    /// `true` — текст реально записан в буфер.
    var write: @MainActor (String) -> Bool
    /// Сообщение пользователю (тост).
    var notify: @MainActor (String) -> Void

    static let failureText = "Не удалось скопировать: буфер обмена не принял текст. Повторите."

    static let live = PanelClipboard(
        write: { text in
            let board = NSPasteboard.general
            // Отложенная автовставка не должна перетереть копию пользователя.
            InputAutomationQueue.shared.invalidatePending()
            board.clearContents()
            return board.setString(text, forType: .string)
        },
        notify: { BackendToast.shared.show($0, duration: 3.5) }
    )

    /// Копирует текст. `success` показывается только при подтверждённой записи; сбой — всегда.
    @discardableResult
    func copy(_ text: String, success: String? = nil) -> Bool {
        guard write(text) else {
            notify(Self.failureText)
            return false
        }
        if let success { notify(success) }
        return true
    }

    /// Текст окна summary: пометка о буфере соответствует фактической записи.
    static func summaryAlertBody(text: String, copied: Bool) -> String {
        "\(text)\n\n(\(copied ? "Скопировано в буфер" : "Не удалось записать в буфер обмена"))"
    }
}
