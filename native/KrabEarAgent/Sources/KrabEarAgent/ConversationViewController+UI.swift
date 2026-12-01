/*
 ConversationViewController+UI — построение интерфейса вкладки «Разговор с AI».

 Элементы:
 - statusLabel      — «🟢 Слушает» / «🟡 Думает» / «🔴 Говорит»
 - waveformPlaceholder — заглушка визуализатора (полный waveform — отдельный PR)
 - transcriptView   — скролл с расшифровкой, обновляется при stt.partial
 - startButton      — «🎙 Начать разговор» (ThemePrimaryButton)
 - interruptButton  — «Прервать AI» (ThemeSecondaryButton), скрыт пока AI не говорит
 - settingsDrawer   — свёрнутый блок: язык / движок / мозг

 Визуальный стиль — skeleton без color/font изменений (дизайн — отдельный PR через Gemini).
*/

import AppKit

extension ConversationViewController {

    // MARK: - Build UI

    func buildUI() {
        view.wantsLayer = true

        // --- Root scroll (all content inside) ---
        let outerScroll = NSScrollView()
        outerScroll.translatesAutoresizingMaskIntoConstraints = false
        outerScroll.hasVerticalScroller = true
        outerScroll.autohidesScrollers = true
        outerScroll.drawsBackground = false
        // PR 6f: flipped-клип держит короткое содержимое у верха, а не у низа высокого окна.
        outerScroll.contentView = FlippedClipView()
        view.addSubview(outerScroll)
        NSLayoutConstraint.activate([
            outerScroll.topAnchor.constraint(equalTo: view.topAnchor),
            outerScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            outerScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            outerScroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = KrabEarTheme.Metrics.spacious
        root.alignment = .leading
        root.translatesAutoresizingMaskIntoConstraints = false
        root.edgeInsets = NSEdgeInsets(
            top:    KrabEarTheme.Metrics.spacious,
            left:   KrabEarTheme.Metrics.spacious,
            bottom: KrabEarTheme.Metrics.spacious,
            right:  KrabEarTheme.Metrics.spacious
        )
        outerScroll.documentView = root
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalTo: outerScroll.widthAnchor),
        ])

        // --- Status card ---
        let statusCard = makeCard()
        let statusRow  = hStack()
        
        let statusBadge = NSView()
        statusBadge.wantsLayer = true
        statusBadge.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
        statusBadge.layer?.backgroundColor = KrabEarTheme.Colors.windowBackground.withAlphaComponent(0.05).cgColor
        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        
        let badgeStack = hStack()
        badgeStack.edgeInsets = NSEdgeInsets(
            top: KrabEarTheme.Metrics.tight,
            left: KrabEarTheme.Metrics.standard,
            bottom: KrabEarTheme.Metrics.tight,
            right: KrabEarTheme.Metrics.standard
        )
        
        // PR 6b: состояние разговора — главное на экране, читается с первого взгляда (17 pt).
        styleLabel(statusLabel, font: KrabEarTheme.Typography.groupTitle)
        badgeStack.addArrangedSubview(statusLabel)
        
        statusBadge.addSubview(badgeStack)
        NSLayoutConstraint.activate([
            badgeStack.topAnchor.constraint(equalTo: statusBadge.topAnchor),
            badgeStack.leadingAnchor.constraint(equalTo: statusBadge.leadingAnchor),
            badgeStack.trailingAnchor.constraint(equalTo: statusBadge.trailingAnchor),
            badgeStack.bottomAnchor.constraint(equalTo: statusBadge.bottomAnchor)
        ])

        statusRow.addArrangedSubview(statusBadge)
        statusRow.addArrangedSubview(NSView()) // spacer
        statusCard.contentStackView.addArrangedSubview(statusRow)
        root.addArrangedSubview(statusCard)

        // --- Waveform / level-meter card ---
        let waveCard = makeCard(title: "Визуализация")
        waveformPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        waveformPlaceholder.wantsLayer = true
        waveformPlaceholder.layer?.backgroundColor = KrabEarTheme.Colors.accent.withAlphaComponent(0.08).cgColor
        waveformPlaceholder.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
        waveCard.contentStackView.addArrangedSubview(waveformPlaceholder)
        // Голый NSView не читается VoiceOver; смысл несёт видимая подпись «Уровень микрофона» ниже.
        waveformPlaceholder.setAccessibilityElement(false)

        NSLayoutConstraint.activate([
            waveformPlaceholder.heightAnchor.constraint(equalToConstant: 48),
            waveformPlaceholder.widthAnchor.constraint(greaterThanOrEqualToConstant: 200)
        ])

        // Встраиваем живой level-meter внутрь waveformPlaceholder.
        // Пульс-анимация заглушки убрана — бары сами передают активность.
        setupMicLevelMeter()

        let waveHintLabel = NSTextField(labelWithString: "Уровень микрофона")
        styleLabel(waveHintLabel, font: KrabEarTheme.Typography.captionLarge)
        waveHintLabel.textColor = KrabEarTheme.Colors.textSecondary
        waveCard.contentStackView.addArrangedSubview(waveHintLabel)
        root.addArrangedSubview(waveCard)

        // --- Transcript card ---
        let transcriptCard = makeCard(title: "Диалог")
        let transcriptScroll = NSScrollView()
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.autohidesScrollers = true
        transcriptScroll.drawsBackground = false
        transcriptScroll.borderType = .noBorder
        
        transcriptScroll.wantsLayer = true
        transcriptScroll.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
        transcriptScroll.layer?.backgroundColor = KrabEarTheme.Colors.windowBackground.withAlphaComponent(0.03).cgColor
        transcriptScroll.layer?.borderColor = KrabEarTheme.Colors.border.cgColor
        transcriptScroll.layer?.borderWidth = 1.0

        transcriptView.isEditable = false
        transcriptView.isSelectable = true
        transcriptView.backgroundColor = .clear
        transcriptView.textContainerInset = NSSize(width: KrabEarTheme.Metrics.comfortable, height: KrabEarTheme.Metrics.comfortable)
        transcriptView.font = KrabEarTheme.Typography.bodyLarge
        transcriptView.textColor = KrabEarTheme.Colors.textPrimary
        transcriptView.setAccessibilityLabel("Диалог с AI")
        transcriptView.string = ""
        transcriptScroll.documentView = transcriptView
        // Высота от строк тела (было 220 pt): растёт вместе с размером шрифта.
        let lineHeight = NSLayoutManager().defaultLineHeight(for: KrabEarTheme.Typography.bodyLarge)
        let transcriptHeight = (CGFloat(Self.transcriptVisibleLines) * lineHeight
                                + 2 * transcriptView.textContainerInset.height).rounded(.up)
        transcriptScroll.heightAnchor.constraint(equalToConstant: transcriptHeight).isActive = true

        transcriptCard.contentStackView.addArrangedSubview(transcriptScroll)

        // Пустое состояние поверх поля диалога (общий компонент PR 6).
        transcriptEmptyState.translatesAutoresizingMaskIntoConstraints = false
        transcriptScroll.addSubview(transcriptEmptyState)
        NSLayoutConstraint.activate([
            transcriptEmptyState.centerXAnchor.constraint(equalTo: transcriptScroll.centerXAnchor),
            transcriptEmptyState.centerYAnchor.constraint(equalTo: transcriptScroll.centerYAnchor),
            transcriptEmptyState.widthAnchor.constraint(lessThanOrEqualTo: transcriptScroll.widthAnchor,
                                                        constant: -2 * KrabEarTheme.Metrics.comfortable),
        ])
        root.addArrangedSubview(transcriptCard)

        // --- Controls row ---
        let controlsCard = makeCard()
        let controlsRow  = hStack()

        startButton.target = self
        startButton.action = #selector(onStartStopTapped)
        startButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        controlsRow.addArrangedSubview(startButton)

        interruptButton.target = self
        interruptButton.action = #selector(onInterruptTapped)
        interruptButton.isHidden = true
        interruptButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        controlsRow.addArrangedSubview(interruptButton)
        controlsRow.addArrangedSubview(NSView()) // spacer

        controlsCard.contentStackView.addArrangedSubview(controlsRow)
        root.addArrangedSubview(controlsCard)

        // --- Brain mode row (Волна 3b) ---
        let brainModeCard = makeCard(title: "Мозг разговора")
        let brainModeRow  = hStack()

        brainModeControl.setAccessibilityLabel("Режим мозга разговора")
        brainModeControl.target = self
        brainModeControl.action = #selector(onBrainModeSegmentChanged)
        brainModeRow.addArrangedSubview(brainModeControl)

        setBrainModeDefault.target = self
        setBrainModeDefault.action = #selector(onSetBrainModeDefaultTapped)
        setBrainModeDefault.heightAnchor.constraint(equalToConstant: 28).isActive = true
        brainModeRow.addArrangedSubview(setBrainModeDefault)
        brainModeRow.addArrangedSubview(NSView()) // spacer

        brainModeCard.contentStackView.addArrangedSubview(brainModeRow)

        styleLabel(brainModeHintLabel, font: KrabEarTheme.Typography.captionLarge)
        brainModeHintLabel.textColor = KrabEarTheme.Colors.textSecondary
        brainModeCard.contentStackView.addArrangedSubview(brainModeHintLabel)

        root.addArrangedSubview(brainModeCard)

        // --- Settings drawer ---
        let settingsCard = makeCard()
        let disclosureRow = hStack()

        settingsDisclosure.setButtonType(.pushOnPushOff)
        settingsDisclosure.bezelStyle = .disclosure
        settingsDisclosure.title = ""
        settingsDisclosure.state = .off
        settingsDisclosure.target = self
        settingsDisclosure.action = #selector(onSettingsDisclosureTapped)

        let settingsHeaderLabel = NSTextField(labelWithString: "Настройки разговора")
        styleLabel(settingsHeaderLabel, font: KrabEarTheme.Typography.sectionTitle)
        disclosureRow.addArrangedSubview(settingsDisclosure)
        disclosureRow.addArrangedSubview(settingsHeaderLabel)
        disclosureRow.addArrangedSubview(NSView())

        settingsDrawer.orientation = .vertical
        settingsDrawer.spacing     = KrabEarTheme.Metrics.standard
        settingsDrawer.alignment   = .leading
        settingsDrawer.isHidden    = true
        settingsDrawer.translatesAutoresizingMaskIntoConstraints = false
        settingsDrawer.edgeInsets = NSEdgeInsets(
            top: KrabEarTheme.Metrics.standard,
            left: 0,
            bottom: 0,
            right: 0
        )

        buildSettingsDrawer()

        settingsCard.contentStackView.addArrangedSubview(disclosureRow)
        settingsCard.contentStackView.addArrangedSubview(settingsDrawer)
        root.addArrangedSubview(settingsCard)

        // Явные ширины (урок #2240, класс «схлопнутой карточки»): вертикальный стек с
        // alignment .leading ставит детей по их intrinsic size — «Диалог» был 72 pt из 652.
        // Карточки — во всю ширину корня минус поля; строки и блоки внутри карточек —
        // во всю ширину содержимого карточки (подписи оставляем по своему размеру).
        // Приоритет 490 (< windowSizeStayPut 500): заполняем ширину, но широкий ряд кнопок
        // не распирает окно (замер: окно 640 оставалось 960 pt на «Разговоре»).
        let inset = root.edgeInsets.left + root.edgeInsets.right
        func fill(_ v: NSView, _ container: NSView, _ constant: CGFloat) {
            let c = v.widthAnchor.constraint(equalTo: container.widthAnchor, constant: constant)
            c.priority = NSLayoutConstraint.Priority(490)
            c.isActive = true
        }
        for card in root.arrangedSubviews {
            fill(card, root, -inset)
            guard let themed = card as? ThemeCardView else { continue }
            for child in themed.contentStackView.arrangedSubviews where !(child is NSTextField) {
                fill(child, themed.contentStackView, 0)
            }
        }
    }

    // MARK: - Settings drawer content

    private func buildSettingsDrawer() {
        // Подписи строк настроек делят одну ширину колонки (не меньше 120 pt, по самой длинной):
        // фиксированные 120 pt обрезали бы подпись при тексте 15 pt и множителе «Размер текста».
        var settingsLabelColumn: [NSTextField] = []
        // Language hint row
        let langRow = hStack()
        let langLabel = NSTextField(labelWithString: "Язык подсказки:")
        styleLabel(langLabel, font: KrabEarTheme.Typography.bodyLarge)
        langLabel.textColor = KrabEarTheme.Colors.textSecondary
        settingsLabelColumn.append(langLabel)
        langHintSelector.addItems(withTitles: ["Авто (как RU)", "RU", "EN", "ES"])
        langHintSelector.selectItem(at: ConversationViewController.languageHintValues.firstIndex(of: config.languageHint) ?? 0)
        langHintSelector.target  = self
        langHintSelector.action  = #selector(onLangHintChanged)
        langRow.addArrangedSubview(langLabel)
        langRow.addArrangedSubview(langHintSelector)
        langRow.addArrangedSubview(NSView())
        settingsDrawer.addArrangedSubview(langRow)

        // Engine row
        let engineRow = hStack()
        let engineLabel = NSTextField(labelWithString: "Движок:")
        styleLabel(engineLabel, font: KrabEarTheme.Typography.bodyLarge)
        engineLabel.textColor = KrabEarTheme.Colors.textSecondary
        settingsLabelColumn.append(engineLabel)
        engineSelector.addItems(withTitles: ["Авто", "moshi", "seamless"])
        engineSelector.target = self
        engineSelector.action = #selector(onEngineChanged)
        engineRow.addArrangedSubview(engineLabel)
        engineRow.addArrangedSubview(engineSelector)
        engineRow.addArrangedSubview(NSView())
        settingsDrawer.addArrangedSubview(engineRow)

        // Brain row
        let brainRow = hStack()
        let brainLabel = NSTextField(labelWithString: "LLM-модель:")
        styleLabel(brainLabel, font: KrabEarTheme.Typography.bodyLarge)
        brainLabel.textColor = KrabEarTheme.Colors.textSecondary
        settingsLabelColumn.append(brainLabel)
        // Список моделей убран: выбор не доезжал до Voice Gateway (см.
        // BrainModeSelectorTests). Оставляем один пункт-заглушку, чтобы не
        // ломать вёрстку строки; реальный выбор режима — в настройках.
        brainSelector.addItems(withTitles: ["Авто"])
        brainSelector.target = self
        brainSelector.action = #selector(onBrainChanged)
        brainRow.addArrangedSubview(brainLabel)
        brainRow.addArrangedSubview(brainSelector)
        brainRow.addArrangedSubview(NSView())
        settingsDrawer.addArrangedSubview(brainRow)

        // Gateway URL (read-only, from config)
        let urlRow = hStack()
        let urlLabel = NSTextField(labelWithString: "Gateway URL:")
        styleLabel(urlLabel, font: KrabEarTheme.Typography.bodyLarge)
        urlLabel.textColor = KrabEarTheme.Colors.textSecondary
        settingsLabelColumn.append(urlLabel)
        let urlValue = NSTextField(labelWithString: config.wsURLString)
        styleLabel(urlValue, font: .monospacedSystemFont(
            ofSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .regular))
        urlValue.textColor = KrabEarTheme.Colors.textDisabled
        urlValue.lineBreakMode = .byTruncatingMiddle
        urlRow.addArrangedSubview(urlLabel)
        urlRow.addArrangedSubview(urlValue)
        urlRow.addArrangedSubview(NSView())
        settingsDrawer.addArrangedSubview(urlRow)

        for label in settingsLabelColumn {
            label.lineBreakMode = .byTruncatingTail
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
            if let first = settingsLabelColumn.first, label !== first {
                label.widthAnchor.constraint(equalTo: first.widthAnchor).isActive = true
            }
        }

        // VoiceOver: у контролов без своей подписи рядом читается осмысленное имя.
        langHintSelector.setAccessibilityLabel("Язык подсказки")
        engineSelector.setAccessibilityLabel("Движок разговора")
        brainSelector.setAccessibilityLabel("LLM-модель")
    }

    // MARK: - Settings actions

    @objc func onLangHintChanged() {
        let titles = ConversationViewController.languageHintValues
        let idx = langHintSelector.indexOfSelectedItem
        config.languageHint = (idx >= 0 && idx < titles.count) ? titles[idx] : "auto"
        ConversationViewController.saveLanguageHint(config.languageHint, in: userDefaults)
    }

    @objc func onEngineChanged() {
        let titles = ["auto", "moshi", "seamless"]
        let idx = engineSelector.indexOfSelectedItem
        config.engine = (idx >= 0 && idx < titles.count) ? titles[idx] : "auto"
    }

    @objc func onBrainChanged() {
        // Выбор модели мозга VG не поддерживает (параметра `brain` у него нет),
        // поэтому значение всегда "auto" — сохраняем поле ради совместимости
        // конфига, но никакого выбора пользователю не обещаем.
        config.brain = "auto"
    }

    // MARK: - Private helpers

    private func makeCard(title: String = "") -> ThemeCardView {
        let card = ThemeCardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.title = title
        card.contentStackView.orientation = .vertical
        card.contentStackView.spacing = KrabEarTheme.Metrics.standard
        card.contentStackView.alignment = .leading
        // Stretch card full width
        card.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return card
    }

    private func hStack() -> NSStackView {
        let s = AdaptiveRowStackView()  // ряд кнопок встаёт столбиком на узком окне
        s.orientation = .horizontal
        s.spacing     = KrabEarTheme.Metrics.standard
        s.alignment   = .centerY
        s.translatesAutoresizingMaskIntoConstraints = false
        s.setHuggingPriority(.defaultLow, for: .horizontal)
        return s
    }

    private func styleLabel(_ label: NSTextField, font: NSFont) {
        label.font              = font
        label.isEditable        = false
        label.isBordered        = false
        label.drawsBackground   = false
        label.translatesAutoresizingMaskIntoConstraints = false
    }
}
