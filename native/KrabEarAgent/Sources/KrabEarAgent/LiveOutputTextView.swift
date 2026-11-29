import AppKit

/// Текстовый плейсхолдер не попадает в результат, копирование и историю Call Assist.
/// Общего PanelStateView в базе PR 6e ещё нет; здесь только подпись внутри поля.
@MainActor
final class LiveOutputTextView: NSTextView {
    private let placeholderLabel: NSTextField

    init(placeholder: String) {
        placeholderLabel = NSTextField(wrappingLabelWithString: placeholder)
        super.init(frame: .zero)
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
