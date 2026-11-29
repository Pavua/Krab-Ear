import AppKit

/// Текстовый плейсхолдер не попадает в результат, копирование и историю Call Assist.
/// Общего PanelStateView в базе PR 6e ещё нет; здесь только подпись внутри поля.
@MainActor
final class LiveOutputTextView: NSTextView {
    private let placeholderLabel: NSTextField
    private let ownedTextStorage: NSTextStorage?

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        placeholderLabel = NSTextField(wrappingLabelWithString: "")
        // Designated init с nil не создаёт текстовую систему, в отличие от init(frame:).
        let resolvedContainer: NSTextContainer
        if let container {
            ownedTextStorage = nil
            resolvedContainer = container
        } else {
            let storage = NSTextStorage()
            // Контейнер не удерживает storage: сохраняем корень созданной текстовой системы.
            ownedTextStorage = storage
            let manager = NSLayoutManager()
            resolvedContainer = NSTextContainer(size: NSSize(width: frameRect.width, height: .greatestFiniteMagnitude))
            storage.addLayoutManager(manager)
            manager.addTextContainer(resolvedContainer)
        }
        super.init(frame: frameRect, textContainer: resolvedContainer)
        setup()
    }

    convenience init(placeholder: String) {
        self.init(frame: .zero, textContainer: nil)
        placeholderLabel.stringValue = placeholder
    }

    private func setup() {
        isHorizontallyResizable = false
        isVerticallyResizable = true
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.textColor = KrabEarTheme.Colors.textSecondary
        placeholderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -textContainerInset.width - (textContainer?.lineFragmentPadding ?? 0)),
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: textContainerInset.height),
        ])
        placeholderLabel.isHidden = !string.isEmpty
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var string: String {
        didSet { placeholderLabel.isHidden = !string.isEmpty }
    }

    func refreshTypography() {
        font = KrabEarTheme.Typography.bodyLarge
        placeholderLabel.font = KrabEarTheme.Typography.captionLarge
    }
}
