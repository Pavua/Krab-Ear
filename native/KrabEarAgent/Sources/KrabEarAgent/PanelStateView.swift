import AppKit

/// Нейтральный блок состояния экрана: «загрузка / пусто / ошибка» (PR 6, второй проход).
/// Только токены темы — своих цветов и форм нет: перекраска по дизайн-системе делается
/// одним PR токенов, без правки экранов. Общий для «Архива», «Автозвонков», «Разговора с AI»
/// и «Live перевода».
///
/// Загрузка не показывается первые `loadingRevealDelay` секунд: быстрый ответ не мигает
/// индикатором. Ошибка говорит, что случилось (`title`), что делать (`detail`) и даёт действие.
@MainActor
final class PanelStateView: NSView {

    enum State: Equatable {
        case hidden
        case loading(String)
        case message(symbol: String, title: String, detail: String?, actionTitle: String?)
    }

    static let loadingRevealDelay: TimeInterval = 0.15
    static let iconPointSize: CGFloat = 28
    static let maxTextWidth: CGFloat = 360
    /// Подпись индикатора, пока текст состояния не задан.
    static let loadingAccessibilityLabel = "Загрузка"

    /// Нажатие кнопки действия (например, «Повторить»).
    var onAction: (() -> Void)?
    private(set) var state: State = .hidden

    private let stack = NSStackView()
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private var revealWorkItem: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func build() {
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = KrabEarTheme.Metrics.standard
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // Дизайн-система §3 «Пусто, загрузка, ошибка»: иконка 28, пояснение не шире 360.
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Self.iconPointSize, weight: .regular)
        icon.contentTintColor = KrabEarTheme.Colors.textSecondary
        // Иконка декоративна: смысл несёт подпись. Элемент доступности NSImageView — его ячейка,
        // поэтому скрывать надо её: `icon.setAccessibilityElement(false)` дерево не меняет (замерено).
        icon.cell?.setAccessibilityElement(false)

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        // Индикатор без подписи VoiceOver читает как «индикатор выполнения»; подпись — текст состояния.
        spinner.setAccessibilityLabel(Self.loadingAccessibilityLabel)

        for label in [titleLabel, detailLabel] {
            label.alignment = .center
            label.isSelectable = false
        }
        // Переносимая подпись без желаемой ширины сжимается в столбик (стресс PanelLiveResizeTests:
        // 46 pt в поле диалога). Хотим 360, не больше 360; уже — только если не помещается контейнер.
        for label in [titleLabel, detailLabel] {
            label.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxTextWidth).isActive = true
            let preferred = label.widthAnchor.constraint(equalToConstant: Self.maxTextWidth)
            preferred.priority = .defaultLow
            preferred.isActive = true
            label.preferredMaxLayoutWidth = Self.maxTextWidth
        }
        titleLabel.font = KrabEarTheme.Typography.bodyLarge
        titleLabel.textColor = KrabEarTheme.Colors.textSecondary
        detailLabel.font = KrabEarTheme.Typography.captionLarge
        detailLabel.textColor = KrabEarTheme.Colors.textSecondary

        actionButton.bezelStyle = .rounded
        actionButton.target = self
        actionButton.action = #selector(onActionClicked)

        // По одному, явно: аудит «осиротевших» контролов не видит добавление циклом.
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(detailLabel)
        stack.addArrangedSubview(actionButton)
        apply(.hidden)
    }

    func show(_ newState: State) {
        guard newState != state else { return }
        state = newState
        apply(newState)
    }

    private func apply(_ state: State) {
        revealWorkItem?.cancel()
        revealWorkItem = nil
        spinner.stopAnimation(nil)
        switch state {
        case .hidden:
            isHidden = true
        case .loading(let text):
            isHidden = false
            stack.isHidden = true  // до задержки — пусто, без мигания
            icon.isHidden = true
            spinner.isHidden = false
            titleLabel.stringValue = text
            spinner.setAccessibilityLabel(text.isEmpty ? Self.loadingAccessibilityLabel : text)
            titleLabel.isHidden = false
            detailLabel.isHidden = true
            actionButton.isHidden = true
            let reveal = DispatchWorkItem { [weak self] in
                guard let self, case .loading = self.state else { return }
                self.stack.isHidden = false
                self.spinner.startAnimation(nil)
            }
            revealWorkItem = reveal
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.loadingRevealDelay, execute: reveal)
        case .message(let symbol, let title, let detail, let actionTitle):
            isHidden = false
            stack.isHidden = false
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.isHidden = icon.image == nil
            spinner.isHidden = true
            titleLabel.stringValue = title
            titleLabel.isHidden = false
            detailLabel.stringValue = detail ?? ""
            detailLabel.isHidden = detail == nil
            actionButton.title = actionTitle ?? ""
            actionButton.isHidden = actionTitle == nil
        }
    }

    @objc private func onActionClicked() {
        onAction?()
    }
}
