/*
 HistoryPanelController+ApplyTheme+LiveTab.swift

 Live Translation tab assembly extracted из applyVisualTheme.
 Continuing PR #327 incremental split pattern.

 Tab включает:
 - **Live перевод (поток)** — Phase 2 PR 2.3 dual-pane TranslationStreamView (top)
 - Translation settings section (build helper)
 - Voice Gateway section (with reparented toolsRow + gatewayRow + assistConfigRow)
 - Call Assist section (with reparented 5 views)
 - Realtime preview card
 - Width constraints applied to all liveStack children
*/

import AppKit
import ObjectiveC.runtime

// Swift 6 strict concurrency: associated-object keys — `nonisolated(unsafe)`
// поскольку ObjC runtime использует address как identity (статический + thread-safe
// для setAssociatedObject API). Реальная «мутация» через ObjC, не Swift.
nonisolated(unsafe) private var translationStreamSectionKey: UInt8 = 0
nonisolated(unsafe) private var translationStreamViewKey: UInt8 = 0

extension HistoryPanelController {

    // MARK: - TranslationStreamView (Phase 2 PR 2.3)

    /// Lazy TranslationStreamView — single instance per controller, reused между
    /// applyVisualTheme rebuilds. Stored через objc_associated objects (та же
    /// техника что используется для другого extension state).
    var translationStreamView: TranslationStreamView {
        if let existing = objc_getAssociatedObject(self, &translationStreamViewKey) as? TranslationStreamView {
            return existing
        }
        let view = TranslationStreamView(frame: .zero)
        // Делегируем toggle на AppDelegate.toggleLiveSubsCaptureFromMenu (Phase 2B
        // pipeline). Существующий path: SystemAudioCapture.start/stop + IPC
        // live_subs_push_chunk. UI просто отражает state.
        view.onToggleCapture = { [weak self, weak view] in
            guard let _ = self, let view else { return }
            if let app = NSApp.delegate as? AgentAppDelegate {
                app.toggleLiveSubsCaptureFromMenu()
                // Синхронизируем UI с capture state.
                let isCap = app.systemAudioCapture.isCapturing
                if let panel = NSApp.delegate as? AgentAppDelegate {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        view.isCapturing = panel.systemAudioCapture.isCapturing
                    }
                }
                _ = isCap
            }
        }
        objc_setAssociatedObject(self, &translationStreamViewKey, view, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return view
    }

    /// Assemble Live Translation tab. Mutates self.liveStack +
    /// self.themeWidthConstraints. Caller просто зовёт после dictation tab
    /// готов; sequence важен потому что некоторые views reparent'ятся из
    /// других мест.
    func setupLiveTranslationTab() {
        // Wire targets/actions для controls used in buildTranslationSection().
        translationSelector.target = self
        translationSelector.action = #selector(onTranslationModeChanged)
        networkSelector.target = self
        networkSelector.action = #selector(onNetworkModeChanged)
        translationStyleSelector.target = self
        translationStyleSelector.action = #selector(onTranslationStyleChanged)
        let translationSection = buildTranslationSection()

        // Phase 2 PR 2.3 — dual-pane TranslationStreamView вверху таба.
        let streamView = self.translationStreamView
        streamView.removeFromSuperview()
        let streamCard = ThemeCardView()
        streamCard.title = ""
        streamCard.contentStackView.addArrangedSubview(streamView)
        let streamSection = CollapsibleSectionView(
            sectionId: "live_stream_translation",
            title: "Live перевод (поток)",
            isExpanded: true
        )
        streamSection.contentStackView.addArrangedSubview(streamCard)
        objc_setAssociatedObject(self, &translationStreamSectionKey, streamSection, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Voice Gateway section — reparenting tools + gateway + call assist config rows.
        let gatewayCard = ThemeCardView()
        gatewayCard.title = ""
        toolsRow.removeFromSuperview()
        gatewayCard.contentStackView.addArrangedSubview(toolsRow)
        voiceGatewayRow.removeFromSuperview()
        gatewayCard.contentStackView.addArrangedSubview(voiceGatewayRow)
        callAssistConfigRow.removeFromSuperview()
        gatewayCard.contentStackView.addArrangedSubview(callAssistConfigRow)
        let gatewaySection = CollapsibleSectionView(
            sectionId: "live_gateway",
            title: "Voice Gateway",
            isExpanded: true
        )
        gatewaySection.contentStackView.addArrangedSubview(gatewayCard)
        // Адрес и ключ шлюза переехали в «Разговор с AI» (строка здесь скрыта) — оставляем ссылку.
        let gatewayMovedButton = NSButton(
            title: "Адрес и ключ Voice Gateway — во вкладке «Разговор с AI»",
            target: self, action: #selector(selectVoiceGatewayCardTab))
        gatewayMovedButton.setAccessibilityLabel("Открыть настройки подключения Voice Gateway")
        gatewayMovedButton.bezelStyle = .rounded
        gatewayMovedButton.controlSize = .large
        gatewayCard.contentStackView.addArrangedSubview(gatewayMovedButton)

        // Call Assist section — reparenting 5 control rows + output scroll.
        let callAssistCard = ThemeCardView()
        callAssistCard.title = ""
        callAssistControlRow.removeFromSuperview()
        callAssistCard.contentStackView.addArrangedSubview(callAssistControlRow)
        callPhrasePresetRow.removeFromSuperview()
        callAssistCard.contentStackView.addArrangedSubview(callPhrasePresetRow)
        callPhraseActionRow.removeFromSuperview()
        callAssistCard.contentStackView.addArrangedSubview(callPhraseActionRow)
        callTimelineRow.removeFromSuperview()
        callAssistCard.contentStackView.addArrangedSubview(callTimelineRow)
        callAssistOutputScroll.removeFromSuperview()
        callAssistCard.contentStackView.addArrangedSubview(callAssistOutputScroll)
        let callAssistSection = CollapsibleSectionView(
            sectionId: "live_call_assist",
            title: "Call Assist",
            isExpanded: false
        )
        callAssistSection.contentStackView.addArrangedSubview(callAssistCard)
        self.liveCallAssistSection = callAssistSection

        // Glossary search section (feat/phase-d-batch9 glossary search).
        let glossarySection = setupGlossarySearchSection()

        // Assemble liveStack — Phase 2 stream view вверху, потом header + sections.
        let pageTitle = NSTextField(labelWithString: "Live перевод")
        pageTitle.font = KrabEarTheme.Typography.pageTitle
        pageTitle.identifier = NSUserInterfaceItemIdentifier("live_page_title")
        liveStack.addArrangedSubview(pageTitle)
        liveStack.addArrangedSubview(streamSection)
        liveStack.addArrangedSubview(translationSection)
        liveStack.addArrangedSubview(glossarySection)
        liveStack.addArrangedSubview(gatewaySection)
        liveStack.addArrangedSubview(callAssistSection)

        let realtimeCard = ThemeCardView()
        if liveHeaderRow.arrangedSubviews.isEmpty {
            liveHeaderRow.orientation = .horizontal
            liveHeaderRow.spacing = KrabEarTheme.Metrics.standard
            liveHeaderRow.alignment = .centerY
            liveHeaderRow.translatesAutoresizingMaskIntoConstraints = false
            liveHeaderRow.addArrangedSubview(NSTextField(labelWithString: "Realtime preview"))
            liveHeaderRow.addArrangedSubview(NSView())
            liveHeaderRow.addArrangedSubview(realtimeStatusLabel)
        }
        liveHeaderRow.removeFromSuperview()
        realtimeCard.contentStackView.addArrangedSubview(liveHeaderRow)
        realtimeCard.contentStackView.addArrangedSubview(realtimeScroll)
        liveStack.addArrangedSubview(realtimeCard)

        refreshLivePresentation()

        // Width constraints для всех live translation children
        // (consistent с historyStack pattern).
        for child in liveStack.arrangedSubviews {
            let c = child.widthAnchor.constraint(equalTo: liveStack.widthAnchor)
            c.isActive = true
            themeWidthConstraints.append(c)
        }
    }
    /// Один проход представления для первой сборки и смены темы/размера текста.
    /// Не меняет содержимое результатов, IPC, target/action и состояние сессии.
    func refreshLivePresentation() {
        func visit(_ view: NSView) {
            // Поток сам задаёт роли шрифтов: табличные цифры таймера и заголовки карточек.
            if let stream = view as? TranslationStreamView {
                stream.refreshTypography()
                return
            }
            if let text = view as? NSTextView {
                text.font = KrabEarTheme.Typography.bodyLarge
            } else if let control = view as? NSControl {
                if let field = control as? NSTextField, !field.isEditable {
                    field.font = field.identifier?.rawValue == "live_glossary_term"
                        ? KrabEarTheme.Typography.bodyLarge : KrabEarTheme.Typography.captionLarge
                } else {
                    control.font = KrabEarTheme.Typography.bodyLarge
                }
                if let button = control as? NSButton, button.action != nil,
                   (button.accessibilityLabel() ?? "").isEmpty, !button.title.isEmpty {
                    button.setAccessibilityLabel(button.title)
                }
            }
            // Декоративные SF Symbols не должны дублировать соседний текст в VoiceOver.
            (view as? NSImageView)?.cell?.setAccessibilityElement(false)
            for child in view.subviews { visit(child) }
            if let section = view as? CollapsibleSectionView {
                section.titleLabel.font = KrabEarTheme.Typography.groupTitle
                for button in section.headerStack.subviews.compactMap({ $0 as? NSButton }) {
                    button.setAccessibilityLabel("Развернуть или свернуть раздел «\(section.titleLabel.stringValue)»")
                }
            }
            if view.identifier?.rawValue == "live_page_title", let title = view as? NSTextField {
                title.font = KrabEarTheme.Typography.pageTitle
            }
        }
        visit(liveStack)
        configureCallAssistAccessibility()
        translationSelector.setAccessibilityLabel("Выбрать направление перевода")
        networkSelector.setAccessibilityLabel("Выбрать режим сети для перевода")
        translationStyleSelector.setAccessibilityLabel("Выбрать стиль перевода")
        voiceGatewayURLField.setAccessibilityLabel("Ввести адрес Voice Gateway")
        voiceGatewayAPIKeyField.setAccessibilityLabel("Ввести ключ Voice Gateway")
        callAssistOutputView.refreshTypography()
        realtimeTextView.refreshTypography()
        callAssistOutputView.setAccessibilityLabel("Результаты Call Assist")
        realtimeTextView.setAccessibilityLabel("Промежуточный текст записи")

        // Строки внутри карточки получают её внутреннюю ширину, а не ширину всей вкладки.
        // Активируем только после addArrangedSubview (KRAB-EAR-AGENT-2).
        for row in [translationStreamView, toolsRow, voiceGatewayRow, callAssistConfigRow, callAssistControlRow,
                    callPhrasePresetRow, callPhraseActionRow, callTimelineRow,
                    callAssistOutputScroll, liveHeaderRow, realtimeScroll] as [NSView] {
            guard let stack = row.superview as? NSStackView else { continue }
            // Этот проход зовётся ещё раз после общего оформления кнопок; ширины не дублируем.
            if !themeWidthConstraints.contains(where: { $0.firstItem === row && $0.secondItem === stack }) {
                let width = row.widthAnchor.constraint(equalTo: stack.widthAnchor)
                width.isActive = true
                themeWidthConstraints.append(width)
            }
        }
        NSLayoutConstraint.deactivate(liveOutputHeightConstraints)
        liveOutputHeightConstraints = [
            callAssistOutputScroll.heightAnchor.constraint(equalToConstant: liveOutputHeight(callAssistOutputView, lines: 6)),
            realtimeScroll.heightAnchor.constraint(equalToConstant: liveOutputHeight(realtimeTextView, lines: 7)),
        ]
        NSLayoutConstraint.activate(liveOutputHeightConstraints)
    }

    private func liveOutputHeight(_ text: NSTextView, lines: Int) -> CGFloat {
        let font = KrabEarTheme.Typography.bodyLarge
        let lineHeight = text.layoutManager?.defaultLineHeight(for: font) ?? (font.ascender - font.descender + font.leading)
        return ceil(lineHeight * CGFloat(lines) + 2 * text.textContainerInset.height)
    }

}
