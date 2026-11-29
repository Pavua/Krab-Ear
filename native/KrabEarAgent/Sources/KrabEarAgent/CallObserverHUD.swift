import AppKit

/// Плавающая плашка звонка (spec §3 комп. 4; паттерн LiveSubtitlesOverlay).
/// Клик (mouseUp без движения) → разворот в панель; кнопки — SF Symbols
/// (класс AGENT-J/M — никаких Unicode-глифов в тайтлах).
final class CallObserverHUD: NSObject, CallObserverHUDPresenting {
    weak var coordinator: CallObserverCoordinator?

    private var panel: NSPanel?
    private let statusDot = NSBox()
    private let statusLabel = NSTextField(labelWithString: "")
    private var statusTitleText = ""
    private let badgesStack = NSStackView()
    private let linesLabel = NSTextField(wrappingLabelWithString: "")
    private let listenButton = ThemeButton()
    private let hangupButton = ThemeButton()
    private let closeButton = ThemeButton()
    private var elapsedTimer: Timer?
    private var callCreatedAt: Date?
    private var buttonActions: [ObjectIdentifier: () -> Void] = [:]
    /// Граница показа плашки: прод — AppKit, тесты — шпион (плашка не всплывает).
    private let panelOrdering: HUDPanelOrdering
    var _testUsesAppKitPanelOrdering: Bool { panelOrdering is AppKitHUDPanelOrdering }

    init(panelOrdering: HUDPanelOrdering = AppKitHUDPanelOrdering()) {
        self.panelOrdering = panelOrdering
        super.init()
    }

    var isHUDVisible: Bool { panel.map { panelOrdering.isVisible($0) } ?? false }

    static func isClick(down: NSPoint, up: NSPoint) -> Bool {
        hypot(up.x - down.x, up.y - down.y) < 4.0
    }

    func showHUD(session: VGSessionInfo) {
        if panel == nil { buildPanel() }
        // L3 (w1 final, sibling-асимметрия): VG отдаёт ISO и с долями секунды, и
        // без — общий VGSessionWatcher.parseISO уже принимает оба формата, свой
        // одноразовый ISO8601DateFormatter() здесь ловил только один из них.
        updateSessionIdentity(session)
        statusLabel.stringValue = statusTitleText

        // I-4 (координатор): ЛЮБОЙ showHUD — включая повторный для уже видимого
        // HUD — обязан очистить ранее показанный linger-текст.
        linesLabel.stringValue = "· ждём реплик…"
        linesLabel.textColor = KrabEarTheme.Colors.textSecondary
        startElapsedTimer()
        if let panel { panelOrdering.orderFrontRegardless(panel) }
    }

    func updateHUD(session: VGSessionInfo, status: String, lastEntries: [TranscriptEntry],
                   listenState: CallAudioPlayer.ListenState, listeningSessionId: String?) {
        updateSessionIdentity(session)
        refreshElapsedText()
        let statusLower = status.lowercased()
        if statusLower.contains("ring") {
            statusDot.fillColor = KrabEarTheme.Colors.warning
        } else if statusLower.contains("end") {
            statusDot.fillColor = KrabEarTheme.Colors.textDisabled
        } else {
            statusDot.fillColor = KrabEarTheme.Colors.success
        }
        
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion || statusLower.contains("end") {
            statusDot.layer?.removeAnimation(forKey: "pulse")
            statusDot.layer?.opacity = 1.0
        } else if statusDot.layer?.animation(forKey: "pulse") == nil {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.4
            anim.duration = KrabEarTheme.Motion.Duration.long
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = KrabEarTheme.Motion.Easing.easeInOut
            statusDot.layer?.add(anim, forKey: "pulse")
        }
        statusDot.layer?.shadowColor = statusDot.fillColor.cgColor
        
        var badges = [String]()
        if statusLower.contains("mute") { badges.append("mute") }
        if statusLower.contains("hold") { badges.append("hold") }
        
        badgesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for badge in badges {
            let label = NSTextField(labelWithString: badge.uppercased())
            label.font = KrabEarTheme.Typography.captionMedium
            label.textColor = KrabEarTheme.Colors.textSecondary
            label.isBordered = false
            label.drawsBackground = false
            label.isEditable = false
            label.isSelectable = false
            
            let box = NSBox()
            box.boxType = .custom
            box.borderWidth = 1.0
            box.borderColor = KrabEarTheme.Colors.border
            box.fillColor = KrabEarTheme.Colors.cardBackground
            box.cornerRadius = 6
            box.wantsLayer = true
            box.layer?.cornerRadius = 6
            box.layer?.cornerCurve = .continuous
            box.contentView = label
            box.contentViewMargins = NSSize(width: 6, height: 2)
            badgesStack.addArrangedSubview(box)
        }
        badgesStack.isHidden = badges.isEmpty

        if lastEntries.isEmpty {
            linesLabel.stringValue = "· ждём реплик…"
            linesLabel.textColor = KrabEarTheme.Colors.textSecondary
        } else {
            let lines = lastEntries.map { entry -> String in
                switch entry.kind {
                case .remote(let text, let tr):
                    return tr.map { "Он: \(text) / \($0)" } ?? "Он: \(text)"
                case .agent(let text, let ru, _, let interrupted, let spoken, _):
                    let shown = interrupted ? (spoken ?? text) + " …" : text
                    return ru.map { "Агент: \(shown) / \($0)" } ?? "Агент: \(shown)"
                case .system(let msg):
                    return "· \(msg)"
                }
            }
            linesLabel.stringValue = lines.joined(separator: "\n")
            linesLabel.textColor = KrabEarTheme.Colors.textPrimary
        }
        // T9 (2г): зелёный индикатор — только если реально слушаем ИМЕННО эту
        // карточку (listeningSessionId может отставать от hudTrackedId).
        let isListeningThisCall = listeningSessionId == session.id && listenState == .listening
        listenButton.contentTintColor = isListeningThisCall ? KrabEarTheme.Colors.success : KrabEarTheme.Colors.textSecondary
        listenButton.toolTip = listenState == .subscriberLimit
            ? "Лимит слушателей VG — попробуйте ещё раз" : "Слушать звонок"
    }

    func showLinger(message: String) {
        statusLabel.stringValue = message
        elapsedTimer?.invalidate()
    }

    func hideHUD() {
        elapsedTimer?.invalidate()
        if let panel { panelOrdering.orderOut(panel) }
    }

    private func updateSessionIdentity(_ session: VGSessionInfo) {
        callCreatedAt = VGSessionWatcher.parseISO(session.createdAt)
        let caller = session.phone.isEmpty ? session.id : session.phone
        if session.isScreening {
            let didText = session.forwardedFrom.isEmpty ? "" : " на \(session.forwardedFrom)"
            statusTitleText = "Скрининг входящего · \(caller)\(didText)"
        } else {
            statusTitleText = "\(session.callDirection) \(caller)"
        }
    }

    private func refreshElapsedText() {
        guard let created = callCreatedAt else {
            statusLabel.stringValue = statusTitleText
            return
        }
        let seconds = Int(Date().timeIntervalSince(created))
        let mmss = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        statusLabel.stringValue = statusTitleText + " · " + mmss
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshElapsedText()
        }
    }

    private func buildPanel() {
        let p = NSPanel(contentRect: NSRect(x: 120, y: 120, width: 340, height: 96),
                        styleMask: [.nonactivatingPanel, .hudWindow, .utilityWindow],
                        backing: .buffered, defer: false)
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hasShadow = true

        let backdrop = HUDBackdropView()
        let content = HUDClickView()
        content.onClick = { [weak self] in self?.coordinator?.userExpandedHUD() }
        content.translatesAutoresizingMaskIntoConstraints = false

        statusDot.boxType = .custom
        statusDot.borderType = .noBorder
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
        statusDot.layer?.cornerCurve = .continuous
        statusDot.layer?.masksToBounds = false
        statusDot.layer?.shadowColor = statusDot.fillColor.cgColor
        statusDot.layer?.shadowOpacity = 0.5
        statusDot.layer?.shadowRadius = 4
        statusDot.layer?.shadowOffset = .zero
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8)
        ])

        statusLabel.textColor = KrabEarTheme.Colors.textPrimary
        statusLabel.font = KrabEarTheme.Typography.captionMedium
        
        badgesStack.orientation = .horizontal
        badgesStack.spacing = KrabEarTheme.Metrics.tight
        
        linesLabel.textColor = KrabEarTheme.Colors.textSecondary
        linesLabel.font = KrabEarTheme.Typography.body
        linesLabel.maximumNumberOfLines = 3

        configure(listenButton, symbol: "speaker.wave.2", accessibility: "Слушать") { [weak self] in
            self?.coordinator?.userToggledListen()
        }
        configure(hangupButton, symbol: "phone.down.fill", accessibility: "Положить трубку") { [weak self] in
            self?.coordinator?.userRequestedHangupFromHUD()
        }
        configure(closeButton, symbol: "xmark", accessibility: "Скрыть") { [weak self] in
            self?.coordinator?.userClosedHUD()
        }

        let buttons = NSStackView(views: [listenButton, hangupButton, closeButton])
        buttons.orientation = .horizontal
        buttons.spacing = KrabEarTheme.Metrics.tight
        
        let statusStack = NSStackView(views: [statusDot, statusLabel, badgesStack])
        statusStack.orientation = .horizontal
        statusStack.spacing = KrabEarTheme.Metrics.itemSpacing
        statusStack.alignment = .centerY
        
        let topRow = NSStackView(views: [statusStack, NSView(), buttons])
        topRow.orientation = .horizontal
        topRow.distribution = .fill
        topRow.alignment = .centerY

        let stack = NSStackView(views: [topRow, linesLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = KrabEarTheme.Metrics.itemSpacing
        stack.edgeInsets = NSEdgeInsets(
            top: KrabEarTheme.Metrics.cardPadding,
            left: KrabEarTheme.Metrics.cardPadding,
            bottom: KrabEarTheme.Metrics.cardPadding,
            right: KrabEarTheme.Metrics.cardPadding
        )
        stack.translatesAutoresizingMaskIntoConstraints = false
        
        content.addSubview(stack)
        backdrop.addSubview(content)
        
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: backdrop.topAnchor),
            content.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(KrabEarTheme.Metrics.cardPadding * 2)) // Учёт боковых отступов
        ])
        p.contentView = backdrop
        panel = p
    }

    private func configure(_ button: ThemeButton, symbol: String, accessibility: String,
                           action: @escaping () -> Void) {
        // 🔴 assumeIsolated, а не @MainActor на методе: свойства ThemeButton
        // (isTransparentStyle и др.) main-actor-изолированы, а протокол
        // CallObserverHUDPresenting — нет, и пометка каскадом ушла бы в
        // координатор. Инвариант, на котором это держится: ЕДИНСТВЕННЫЙ путь
        // сюда — showHUD() → buildPanel(), а showHUD зовёт координатор строго
        // с main (все его delegate/stream-колбэки перепрыгивают на main).
        // Нарушение инварианта = fatalError, а не тихая гонка — это осознанно.
        MainActor.assumeIsolated {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)
            button.title = ""
            button.isBordered = false
            button.isTransparentStyle = true
            button.contentTintColor = KrabEarTheme.Colors.textSecondary
            button.wantsLayer = true
            button.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
            button.layer?.cornerCurve = .continuous
            self.buttonActions[ObjectIdentifier(button)] = action
            button.target = self
            button.action = #selector(self.buttonTapped(_:))
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: KrabEarTheme.Metrics.controlHeight),
                button.heightAnchor.constraint(equalToConstant: KrabEarTheme.Metrics.controlHeight)
            ])
        }
    }

    @objc private func buttonTapped(_ sender: NSButton) {
        buttonActions[ObjectIdentifier(sender)]?()
    }

    // MARK: - Тестовые хуки
    var testHook_listenButton: NSButton { listenButton }
    var testHook_hangupButton: NSButton { hangupButton }
    var testHook_statusText: String { statusLabel.stringValue }

    func testHook_fireElapsedTimer() {
        elapsedTimer?.fire()
    }
}

/// Клик-vs-драг: mouseUp < 4pt от mouseDown = клик (isMovableByWindowBackground
/// перехватывает драг сам, но короткий mouseDown/Up доходит).
private final class HUDClickView: NSView {
    var onClick: (() -> Void)?
    private var downPoint: NSPoint?

    override func mouseDown(with event: NSEvent) {
        downPoint = event.locationInWindow
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let down = downPoint,
           CallObserverHUD.isClick(down: down, up: event.locationInWindow) {
            onClick?()
        }
        downPoint = nil
        super.mouseUp(with: event)
    }
}

private class HUDBackdropView: NSVisualEffectView {
    private let bgLayer = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        material = .popover
        blendingMode = .behindWindow
        state = .active
        
        layer?.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        
        if let l = layer { KrabEarTheme.Elevation.applyCard(to: l) }
        
        bgLayer.backgroundColor = KrabEarTheme.Colors.cardBackground.cgColor
        layer?.insertSublayer(bgLayer, at: 0)
        
        updateColors()
    }
    
    required init?(coder: NSCoder) { fatalError("init(coder:) не поддерживается") }
    
    override func layout() {
        super.layout()
        bgLayer.frame = bounds
        bgLayer.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        bgLayer.cornerCurve = .continuous
    }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }
    
    private func updateColors() {
        layer?.borderColor = KrabEarTheme.Colors.border.cgColor
        bgLayer.backgroundColor = KrabEarTheme.Colors.cardBackground.cgColor
    }
}
