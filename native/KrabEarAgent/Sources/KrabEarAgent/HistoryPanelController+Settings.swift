/*
 Расширение HistoryPanelController: обработчики изменения настроек.

 Содержит все @objc-методы onXxxChanged, applySettingsPatch и syncSettingsControls.
*/

import AppKit
import Foundation

// MARK: - Privacy Audit associated key

private enum PrivacyAuditAssocKeys {
    nonisolated(unsafe) static var auditViewer: UInt8 = 0
}

extension HistoryPanelController {

    // MARK: - Settings change handlers

    @objc func onQualityChanged() {
        guard !isSyncingSettings else { return }
        let qualityProfile = qualitySelector.indexOfSelectedItem == 1 ? "max" : "balanced"
        applySettingsPatch(["quality_profile": qualityProfile])
    }

    @objc func onModeChanged() {
        guard !isSyncingSettings else { return }
        let mode = modeSelector.indexOfSelectedItem == 1 ? "menubar" : "headless"
        applySettingsPatch(["mode": mode])
    }

    @objc func onCleanupProfileChanged() {
        guard !isSyncingSettings else { return }
        let profile = cleanupSelector.indexOfSelectedItem == 1 ? "strict" : "soft"
        applySettingsPatch(["cleanup_profile": profile])
    }

    @objc func onTranslationModeChanged() {
        guard !isSyncingSettings else { return }
        let mode: String
        switch translationSelector.indexOfSelectedItem {
        case 1:
            mode = "ru_to_es"
        case 2:
            mode = "es_to_ru"
        case 3:
            mode = "en_to_ru"
        case 4:
            mode = "auto"
        case 5:
            mode = "bilingual_ru_es"
        case 6:
            mode = "auto_to_ru"
        default:
            mode = "off"
        }
        applySettingsPatch(["translation_mode": mode])
    }

    @objc func onHistoryPageSizeChanged() {
        guard !isSyncingSettings else { return }
        let raw = historyPageSizeSelector.titleOfSelectedItem ?? "50"
        let value = Int(raw) ?? 50
        // KC-S04: loadInitial читает settingsProvider().historyPageSize — до подтверждённой записи это
        // ПРЕЖНИЙ размер страницы. Перезагружаем историю только после подтверждения; при отказе
        // селектор возвращается к размеру, который знает бэкенд.
        applySettingsPatchOrRevert(
            ["history_page_size": value],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.historyPageSizeSelector.titleOfSelectedItem == raw
            },
            revert: { [weak self] confirmed in
                guard let self else { return }
                let title = "\(confirmed.historyPageSize)"
                if self.historyPageSizeSelector.indexOfItem(withTitle: title) >= 0 {
                    self.historyPageSizeSelector.selectItem(withTitle: title)
                } else {
                    self.historyPageSizeSelector.selectItem(withTitle: "50")
                }
            },
            onConfirmed: { [weak self] in self?.loadInitial() }
        )
    }

    @objc func onHistoryDensityChanged() {
        guard !isSyncingSettings else { return }
        let density = historyDensitySelector.indexOfSelectedItem == 1 ? "compact" : "normal"
        applySettingsPatch(["history_text_density": density])
        tableView.reloadData()
    }

    @objc func onNetworkModeChanged() {
        guard !isSyncingSettings else { return }
        let mode: String
        switch networkSelector.indexOfSelectedItem {
        case 1:
            mode = "offline_strict"
        case 2:
            mode = "online_opt_in"
        default:
            mode = "offline_default"
        }
        applySettingsPatch(["network_mode": mode])
    }

    @objc func onTranslationStyleChanged() {
        guard !isSyncingSettings else { return }
        let style: String
        switch translationStyleSelector.indexOfSelectedItem {
        case 1:
            style = "chat"
        case 2:
            style = "formal"
        default:
            style = "neutral"
        }
        applySettingsPatch(["translation_style": style])
    }

    @objc func onAutoPasteChanged() {
        guard !isSyncingSettings else { return }
        let autoPaste = autoPasteButton.state == .on
        applySettingsPatch(["auto_paste": autoPaste])
    }

    @objc func onPasteUndoChanged() {
        guard !isSyncingSettings else { return }
        let enabled = pasteUndoButton.state == .on
        // KC-S04: флаг сервиса меняется только по подтверждённой записи; при отказе — к подтверждённому.
        applySettingsPatchOrRevert(
            ["paste_undo_enabled": enabled],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.pasteUndoButton.state == (enabled ? .on : .off)
            },
            revert: { [weak self] confirmed in self?.syncPasteUndoToggle(enabled: confirmed.pasteUndoEnabled) },
            onConfirmed: { [weak self] in self?.syncPasteUndoToggle(enabled: enabled) }
        )
    }

    @MainActor
    func syncPasteUndoToggle(enabled: Bool) {
        pasteUndoButton.state = enabled ? .on : .off
        (NSApp.delegate as? AgentAppDelegate)?.pasteUndoService?.pasteUndoEnabled = enabled
    }

    // MARK: - Smart field-aware paste toggle

    @objc func onSmartFieldFormatChanged() {
        guard !isSyncingSettings else { return }
        let enabled = smartFieldFormatButton.state == .on
        applySettingsPatchOrRevert(
            ["smart_field_format_enabled": enabled],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.smartFieldFormatButton.state == (enabled ? .on : .off)
            },
            revert: { [weak self] confirmed in
                self?.syncSmartFieldFormatToggle(enabled: confirmed.smartFieldFormatEnabled)
            },
            onConfirmed: { [weak self] in self?.syncSmartFieldFormatToggle(enabled: enabled) }
        )
    }

    @MainActor
    func syncSmartFieldFormatToggle(enabled: Bool) {
        smartFieldFormatButton.state = enabled ? .on : .off
        (NSApp.delegate as? AgentAppDelegate)?.pasteService.smartFieldFormatEnabled = enabled
    }

    // MARK: - Streaming live paste toggle

    @objc func onStreamingPasteChanged() {
        guard !isSyncingSettings else { return }
        let enabled = streamingPasteButton.state == .on
        applySettingsPatchOrRevert(
            ["streaming_paste_enabled": enabled],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.streamingPasteButton.state == (enabled ? .on : .off)
            },
            revert: { [weak self] confirmed in
                self?.syncStreamingPasteToggle(enabled: confirmed.streamingPasteEnabled)
            },
            onConfirmed: { [weak self] in self?.syncStreamingPasteToggle(enabled: enabled) }
        )
    }

    @MainActor
    func syncStreamingPasteToggle(enabled: Bool) {
        streamingPasteButton.state = enabled ? .on : .off
        (NSApp.delegate as? AgentAppDelegate)?.streamingPasteController?.isEnabled = enabled
    }

    @objc func onQuickEditChanged() {
        guard !isSyncingSettings else { return }
        let enabled = quickEditButton.state == .on
        applySettingsPatchOrRevert(
            ["quick_edit_enabled": enabled],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.quickEditButton.state == (enabled ? .on : .off)
            },
            revert: { [weak self] confirmed in
                self?.quickEditButton.state = confirmed.quickEditEnabled ? .on : .off
                self?.applyQuickEditTimeoutRowState(enabled: confirmed.quickEditEnabled)
            },
            onConfirmed: { [weak self] in self?.applyQuickEditTimeoutRowState(enabled: enabled) }
        )
    }

    /// Dim timeout row when quick edit is disabled.
    func applyQuickEditTimeoutRowState(enabled: Bool) {
        let alpha = enabled ? 1.0 : KrabEarTheme.Interaction.disabledOpacity
        quickEditTimeoutStepper.isEnabled = enabled
        quickEditTimeoutStepper.alphaValue = alpha
        quickEditTimeoutValueLabel.alphaValue = alpha
    }

    @objc func onQuickEditTimeoutChanged(_ sender: NSStepper) {
        guard !isSyncingSettings else { return }
        let seconds = Double(sender.integerValue)
        quickEditTimeoutValueLabel.stringValue = "\(sender.integerValue) сек"
        applySettingsPatch(["quick_edit_timeout_sec": seconds])
    }

    @objc func onStartSoundChanged() {
        guard !isSyncingSettings else { return }
        let playStartSound = startSoundButton.state == .on
        applySettingsPatch(["play_start_sound": playStartSound])
    }

    @objc func onRealtimePreviewChanged() {
        guard !isSyncingSettings else { return }
        let enabled = realtimePreviewButton.state == .on
        // «Выключен» — только по подтверждённой записи: applySettingsPatch пишет «выстрелил и
        // забыл», и метка врала, если бэкенд значение отверг (превью продолжало работать).
        // Опрос превью тикает каждые 0,9 с и затирал бы метку: держим её до ответа бэкенда.
        realtimeStatusHoldUntil = .distantFuture
        realtimeStatusLabel.stringValue = Self.realtimePreviewSavingStatus
        // KC-S03: ON-OFF-ON — ответы приходят по порядку записей, поэтому запоздалый итог первой записи
        // видел бы «своё» значение в чекбоксе и откатывал более новый выбор, снимая hold. Итогом,
        // меткой и hold владеет только ПОСЛЕДНЯЯ запись; устаревшие итоги UI не трогают.
        realtimePreviewWriteSeq += 1
        let writeSeq = realtimePreviewWriteSeq
        applySettingsPatchConfirmed(["realtime_preview_enabled": enabled]) { [weak self] saved in
            guard let self, writeSeq == self.realtimePreviewWriteSeq else { return }
            guard saved else {
                // Контрол возвращаем к ПОДТВЕРЖДЁННОМУ значению (settingsProvider держит последнее
                // сверенное с бэкендом), а не инвертируем клик: прежний клик мог тоже не пройти.
                let confirmed = self.settingsProvider().realtimePreviewEnabled
                if self.realtimePreviewButton.state != (confirmed ? .on : .off) {
                    self.isSyncingSettings = true
                    self.realtimePreviewButton.state = confirmed ? .on : .off
                    self.isSyncingSettings = false
                }
                self.realtimeStatusLabel.stringValue = Self.realtimePreviewNotSavedStatus
                self.realtimeStatusHoldUntil = Date().addingTimeInterval(Self.realtimeFailureHoldSeconds)
                return
            }
            self.realtimeStatusHoldUntil = nil
            if !enabled {
                self.realtimeStatusLabel.stringValue = "Realtime: выключен"
                self.realtimeTextView.string = "Realtime preview отключен в настройках."
            } else {
                self.refreshRealtimePreview()
            }
        }
    }

    /// Сколько владелец видит «не сохранено», прежде чем опрос вернёт обычную метку.
    static let realtimeFailureHoldSeconds: TimeInterval = 5

    static let realtimePreviewSavingStatus = "Realtime: сохраняю…"
    static let realtimePreviewNotSavedStatus = "Realtime: не сохранено — бэкенд не подтвердил запись"

    /// Оверлей превью либо стоит там, куда его поставил владелец, либо едет за
    /// курсором. Позиция, выставленная перетаскиванием, всегда сильнее — этот
    /// флаг влияет только на оверлей, которого ещё не двигали руками.
    @objc func onOverlayFollowCursorChanged() {
        guard !isSyncingSettings else { return }
        applySettingsPatch(["overlay_follow_cursor": overlayFollowCursorButton.state == .on])
    }

    @objc func onTranslateAndPasteChanged() {
        guard !isSyncingSettings else { return }
        let enabled = translateAndPasteButton.state == .on
        applySettingsPatch(["translate_and_paste": enabled])
    }

    @objc func onClipboardModeChanged() {
        guard !isSyncingSettings else { return }
        let mode: String
        switch clipboardModeSelector.indexOfSelectedItem {
        case 1:
            mode = "copy_on_fail"
        case 2:
            mode = "never_copy"
        default:
            mode = "always_copy"
        }
        applySettingsPatch(["clipboard_mode": mode])
    }

    @objc func onAudioDuckingChanged() {
        guard !isSyncingSettings else { return }
        let enabled = audioDuckingButton.state == .on
        applySettingsPatch(["audio_ducking_enabled": enabled])
    }

    @objc func onAudioDuckingPercentChanged() {
        guard !isSyncingSettings else { return }
        let percent = Int(audioDuckingSlider.doubleValue.rounded())
        audioDuckingValueLabel.stringValue = "\(percent)%"
        applySettingsPatch(["audio_ducking_percent": percent])
    }

    @objc func onDiarizationChanged() {
        guard !isSyncingSettings else { return }
        let enabled = diarizationButton.state == .on
        applySettingsPatch(["diarization_enabled": enabled])
    }

    @objc func onLlmRewriteChanged() {
        guard !isSyncingSettings else { return }
        let enabled = llmRewriteButton.state == .on
        llmModelSelector.isEnabled = enabled
        applySettingsPatch(["llm_rewrite_enabled": enabled])
    }

    @objc func onLlmModelChanged() {
        guard !isSyncingSettings else { return }
        guard let selectedModel = llmModelSelector.titleOfSelectedItem else { return }
        // Skip separator items (they have no meaningful title content)
        if selectedModel.trimmingCharacters(in: .whitespaces).isEmpty { return }
        applySettingsPatch(["llm_model": selectedModel])
    }

    // MARK: - LLM Model Dropdown Population

    /// Проверенные / рекомендованные модели — всегда наверху dropdown.
    /// Обновлять по результатам bench-сессий (см. комментарии в HistoryPanelController.swift).
    ///
    /// Порядок — по замеру 2026-08-27 на 12 живых диктовках владельца
    /// (прод-промпт и параметры, латентность = медиана):
    ///   huihui-qwen3-14b-abl  8.4 с — единственная средняя, что сохраняет текст
    ///                                  дословно (9/9 матерных слов, как 26B)
    ///   gemma-4-e4b           4.8 с — быстрее всех, но срезает слова автора (6/9)
    ///   gemma-4-26b-a4b      24.7 с — та же точность, что 14b, + 65 с загрузки
    /// Пять имён из прежнего списка (Qwen3-8B-MLX-4bit, qwen3.5-9b@6bit,
    /// Qwen3.5-27B-4bit, Aya-Expanse-32B-abliterated, Hermes-3-Llama-8B)
    /// в каталоге отсутствуют — их прятал фильтр по available, а не факт наличия.
    /// gigachat3.1-10b намеренно НЕ включён: вдвое быстрее e4b, но на длинных
    /// русских текстах переводит их на английский и пересказывает мат.
    private static let recommendedRewriterModels: [String] = [
        "huihui-qwen3-14b-abl-v2",
        "gemma-4-e4b-it-mlx",
        "gemma-4-26b-a4b-it@4bit",
        "huihui-qwen3-4b-instruct-2507-abliterated-hi-mlx",
        "huihui-qwen3-30b-a3b-instruct-2507-abliterated-dwq4-mlx",
        "qwen2.5-14b-uncensored-mlx",
        "aya-expanse-8b",
    ]

    /// Заполняет dropdown llmModelSelector:
    /// 1. Рекомендованные модели наверху.
    /// 2. Разделитель.
    /// 3. Дополнительные модели из LM Studio (не вошедшие в рекомендованные).
    /// 4. Гарантирует наличие currentModel в списке (даже если пользовательская).
    @MainActor
    func populateLLMModelDropdown(currentModel: String, lmStudioModels: [String]) {
        // Вызывается и из середины syncSettingsControls (кэш каталога): возвращаем прежнее значение флага,
        // а не безусловный false, иначе синхронизация продолжилась бы с выключенной защитой.
        let wasSyncing = isSyncingSettings
        isSyncingSettings = true
        defer { isSyncingSettings = wasSyncing }

        llmModelSelector.removeAllItems()

        // 1. Recommended at top — но только те, что РЕАЛЬНО есть в LM Studio.
        // 🔴 Список рекомендованных статичен и отражает прошлые bench-сессии:
        // модели переименовываются и удаляются с диска, а dropdown продолжал
        // предлагать несуществующие — выбор такой строки давал молчаливый отказ
        // рерайта. Fail-open: если каталог не получен (LM Studio выключен),
        // фильтровать нечем — показываем рекомендованные как есть, иначе
        // список опустеет целиком.
        let available = Set(lmStudioModels)
        let recommended = available.isEmpty
            ? HistoryPanelController.recommendedRewriterModels
            : HistoryPanelController.recommendedRewriterModels.filter { available.contains($0) }
        llmModelSelector.addItems(withTitles: recommended)

        // 2. Extras from LM Studio not already in recommended list
        let extras = lmStudioModels.filter { !recommended.contains($0) }
        if !extras.isEmpty {
            let separator = NSMenuItem.separator()
            llmModelSelector.menu?.addItem(separator)
            llmModelSelector.addItems(withTitles: extras)
        }

        // 3. Ensure currentModel is always selectable (e.g. user-typed custom value)
        let allTitles = llmModelSelector.itemTitles
        if !currentModel.isEmpty && !allTitles.contains(currentModel) {
            // Текущая модель обязана оставаться выбираемой, даже если её нет
            // ни в рекомендованных, ни в каталоге (пользователь ввёл вручную
            // или LM Studio сейчас недоступен).
            if extras.isEmpty {
                // No extras section yet — add separator before custom model
                let separator = NSMenuItem.separator()
                llmModelSelector.menu?.addItem(separator)
            }
            llmModelSelector.addItem(withTitle: currentModel)
        }

        llmModelSelector.selectItem(withTitle: currentModel)
    }

    /// Как долго каталог моделей LM Studio считается свежим (KC-S06): list_llm_models ходит в LM Studio по HTTP
    /// (до 3 с на endpoint), а syncSettingsControls зовётся после изменения ЛЮБОЙ настройки.
    static let llmCatalogTTL: TimeInterval = 60
    /// Неудачная загрузка (LM Studio выключен) кэшируется коротко, чтобы не долбить недоступный сервис на каждый клик.
    static let llmCatalogFailureTTL: TimeInterval = 10

    /// Заполняет dropdown моделей каталогом LM Studio (list_llm_models).
    /// * Свежий кэш — список строится сразу, без IPC (KC-S06); `forceRefresh` его обходит.
    /// * Не больше одного запроса в полёте: ответы не могут прийти не по порядку.
    /// * Модель для выбора берётся в МОМЕНТ применения ответа (`llmWantedModel` — последняя, запрошенная
    ///   синхронизацией), а не захватывается при старте запроса: запоздалый ответ со старой моделью A не
    ///   перетирает свежий выбор B (KC-S05).
    /// Graceful fallback: недоступный каталог — пустой список (рекомендованные показываются как есть).
    func fetchAndPopulateLLMModels(currentModel: String, forceRefresh: Bool = false) {
        llmWantedModel = currentModel
        if !forceRefresh, let models = llmCatalogModels, let fetchedAt = llmCatalogFetchedAt {
            let ttl = models.isEmpty ? Self.llmCatalogFailureTTL : Self.llmCatalogTTL
            if Date().timeIntervalSince(fetchedAt) < ttl {
                populateLLMModelDropdown(currentModel: currentModel, lmStudioModels: models)
                return
            }
        }
        // Запрос уже идёт: его ответ применит самую свежую llmWantedModel.
        guard !llmCatalogFetchInFlight else { return }
        llmCatalogFetchInFlight = true
        let loader = llmCatalogLoader
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let loaded = loader()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.llmCatalogFetchInFlight = false
                let lmModels = loaded ?? []
                self.llmCatalogModels = lmModels
                self.llmCatalogFetchedAt = Date()
                self.populateLLMModelDropdown(currentModel: self.llmWantedModel, lmStudioModels: lmModels)
            }
        }
    }

    @objc func onOverlayOpacityChanged() {
        guard !isSyncingSettings else { return }
        let percent = Int(overlayOpacitySlider.doubleValue.rounded())
        overlayOpacityValueLabel.stringValue = "\(percent)%"
        applySettingsPatch(["overlay_opacity_percent": percent])
    }

    @objc func onAutostartChanged() {
        guard !isSyncingSettings else { return }
        let autoStartEnabled = autoStartButton.state == .on
        applySettingsPatch(["auto_start_enabled": autoStartEnabled])
    }

    @objc func onDockChanged() {
        guard !isSyncingSettings else { return }
        let showDockIcon = dockIconButton.state == .on
        applySettingsPatch(["show_dock_icon": showDockIcon])
    }

    @objc func onHotkeyChanged() {
        guard !isSyncingSettings else { return }
        let idx = hotkeySelector.indexOfSelectedItem
        let val: String
        switch idx {
        case 1: val = "left_option"
        case 2: val = "any_option"
        default: val = "right_option"
        }
        applySettingsPatch(["hotkey": val])
    }

    @objc func onHotkeyProfileChanged() {
        guard !isSyncingSettings else { return }
        let idx = hotkeyProfileSelector.indexOfSelectedItem
        let val: String
        switch idx {
        case 1: val = "meeting"
        case 2: val = "translation"
        default: val = "default"
        }
        applySettingsPatch(["hotkey_profile": val])
    }

    @objc func onHotkeyModeChanged() {
        guard !isSyncingSettings else { return }
        let mode = hotkeyModeHoldRadio.state == .on ? "hold" : "toggle"
        applySettingsPatch(["hotkey_mode": mode])
    }

    @objc func onCaptureSourceModeChanged() {
        guard !isSyncingSettings else { return }
        applySettingsPatch(["capture_source_mode": selectedCaptureSourceMode()])
    }

    @objc func onCallNotifyChanged() {
        guard !isSyncingSettings else { return }
        let enabled = callNotifyButton.state == .on
        applySettingsPatch(["call_notify_default": enabled])
    }

    @objc func onCallAutoSummaryChanged() {
        guard !isSyncingSettings else { return }
        let enabled = callAutoSummaryButton.state == .on
        applySettingsPatch(["call_auto_summary": enabled])
    }

    @objc func onVoiceGatewayURLChanged() {
        guard !isSyncingSettings else { return }
        let raw = voiceGatewayURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // KC-S04: конфиг «Разговора с AI» получает адрес только после подтверждённой записи; при отказе
        // поле возвращается к адресу, который знает бэкенд.
        applySettingsPatchOrRevert(
            ["voice_gateway_url": raw],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.voiceGatewayURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) == raw
            },
            revert: { [weak self] confirmed in self?.voiceGatewayURLField.stringValue = confirmed.voiceGatewayURL },
            onConfirmed: { [weak self] in self?.refreshConversationGatewayConfig(gatewayURL: raw) }
        )
    }

    @objc func onVoiceGatewayAPIKeyChanged() {
        guard !isSyncingSettings else { return }
        let raw = voiceGatewayAPIKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // Единый подтверждаемый путь с карточкой подключения (статус «сохранён» — по ответу бэкенда).
        commitVoiceGatewayKey(raw)
    }

    /// Кнопка проверки старой строки: тот же честный итог, что в карточке
    /// (раньше показывала сырой JSON /health как «Gateway доступен», хотя /health — без ключа).
    @objc func onCheckVoiceGateway() {
        selectVoiceGatewayCardTab()
        runVoiceGatewayCheck()
    }

    /// Открывает вкладку «Разговор с AI», где живёт карточка подключения.
    @objc func selectVoiceGatewayCardTab() {
        mainTabView.selectTabViewItem(withIdentifier: PanelTab.conversation.rawValue)
    }

    // MARK: - applySettingsPatch

    func applySettingsPatch(_ patch: [String: Any]) {
        let updated = settingsUpdater(patch)
        syncSettingsControls(using: updated)
    }

    /// Записывает патч и отдаёт итог только по подтверждённой записи.
    /// `applySettingsPatch` пишет «выстрелил и забыл» и возвращает старые
    /// настройки, поэтому сообщать после него «включено/сохранено» нельзя.
    /// Контролы панели синхронизирует сам refreshSettings после записи.
    /// Нет committer — итог `false` (подтверждать нечем).
    func applySettingsPatchConfirmed(
        _ patch: [String: Any], completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let settingsCommitter, !patch.isEmpty else {
            completion(false)
            return
        }
        let operation = settingsCommitter(patch)
        Task { @MainActor in
            completion(await operation.value)
        }
    }

    /// Для контролов, которых НЕТ в syncSettingsControls. Общий путь `applySettingsPatch`
    /// после отказа бэкенда возвращает к факту только то, что синхронизирует
    /// syncSettingsControls (refreshSettings после мутации), а такие контролы оставались
    /// в положении, которое бэкенд не принял. Здесь запись с подтверждением; при отказе
    /// контрол возвращается к факту — только если владелец не успел изменить его снова
    /// (`stillShowsAttempt`), иначе откат затёр бы более новый ввод. Уведомление об отказе
    /// то же, что у общего пути (persistSettingsPayload).
    func applySettingsPatchOrRevert(
        _ patch: [String: Any],
        stillShowsAttempt: @escaping @MainActor () -> Bool,
        revert: @escaping @MainActor (AgentSettings) -> Void,
        completion: (@MainActor (Bool) -> Void)? = nil,
        onConfirmed: (@MainActor () -> Void)? = nil
    ) {
        // Поколение записи по ключам патча: отказ устаревшей записи не откатывает контрол, который
        // владелец уже переключил снова на то же значение (ABA, KC-S04).
        let seqKey = patch.keys.sorted().joined(separator: ",")
        let seq = (settingsPatchWriteSeq[seqKey] ?? 0) + 1
        settingsPatchWriteSeq[seqKey] = seq
        applySettingsPatchConfirmed(patch) { [weak self] saved in
            guard let self else { return }
            if !saved {
                if stillShowsAttempt(), self.settingsPatchWriteSeq[seqKey] == seq {
                    self.isSyncingSettings = true
                    revert(self.settingsProvider())
                    self.isSyncingSettings = false
                }
                (NSApplication.shared.delegate as? AgentAppDelegate)?
                    .notify(title: "Krab Ear", body: Self.settingsWriteUnconfirmedMessage)
            }
            // Локальный эффект подтверждённого значения — только от ПОСЛЕДНЕЙ записи ключа: итог устаревшей
            // записи (ON-OFF-ON) не должен переключать контрол/сервис на уже заменённое значение.
            if saved, self.settingsPatchWriteSeq[seqKey] == seq { onConfirmed?() }
            completion?(saved)
        }
    }

    static let settingsWriteUnconfirmedMessage = "Не удалось подтвердить сохранение настроек"

    // MARK: - syncSettingsControls

    func syncSettingsControls(using value: AgentSettings? = nil) {
        let settings = value ?? settingsProvider()

        // Секция «Автозвонки» строится один раз в applyVisualTheme, а панель
        // открывается многократно — без вызова отсюда её контролы навсегда
        // остались бы с литералами конструктора.
        syncCallAutomationControls(using: settings)

        isSyncingSettings = true
        qualitySelector.selectItem(at: settings.qualityProfile == "max" ? 1 : 0)
        cleanupSelector.selectItem(at: settings.cleanupProfile == "strict" ? 1 : 0)
        switch settings.translationMode {
        case "ru_to_es":
            translationSelector.selectItem(at: 1)
            swapRuEsButton.title = "Swap: RU -> ES"
        case "es_to_ru":
            translationSelector.selectItem(at: 2)
            swapRuEsButton.title = "Swap: ES -> RU"
        case "en_to_ru":
            translationSelector.selectItem(at: 3)
            swapRuEsButton.title = "Swap RU<->ES"
        case "auto":
            translationSelector.selectItem(at: 4)
            swapRuEsButton.title = "Swap RU<->ES"
        case "bilingual_ru_es":
            translationSelector.selectItem(at: 5)
            swapRuEsButton.title = "Swap RU<->ES"
        case "auto_to_ru":
            translationSelector.selectItem(at: 6)
            swapRuEsButton.title = "Swap RU<->ES"
        default:
            translationSelector.selectItem(at: 0)
            swapRuEsButton.title = "Swap RU<->ES"
        }
        swapRuEsButton.isEnabled = settings.translationMode == "ru_to_es"
            || settings.translationMode == "es_to_ru"
            || settings.translationMode == "auto"
            || settings.translationMode == "bilingual_ru_es"
        let normalizedPageSize = normalizePageSize(settings.historyPageSize)
        let idx = historyPageSizeSelector.indexOfItem(withTitle: "\(normalizedPageSize)")
        if idx >= 0 {
            historyPageSizeSelector.selectItem(at: idx)
        } else {
            historyPageSizeSelector.selectItem(withTitle: "50")
        }
        historyDensitySelector.selectItem(at: settings.historyTextDensity == "compact" ? 1 : 0)
        switch settings.networkMode {
        case "offline_strict":
            networkSelector.selectItem(at: 1)
        case "online_opt_in":
            networkSelector.selectItem(at: 2)
        default:
            networkSelector.selectItem(at: 0)
        }
        switch settings.translationStyle {
        case "chat":
            translationStyleSelector.selectItem(at: 1)
        case "formal":
            translationStyleSelector.selectItem(at: 2)
        default:
            translationStyleSelector.selectItem(at: 0)
        }
        modeSelector.selectItem(at: settings.mode == "menubar" ? 1 : 0)
        autoPasteButton.state = settings.autoPaste ? .on : .off
        quickEditButton.state = settings.quickEditEnabled ? .on : .off
        let safeTimeout = max(1, min(Int(settings.quickEditTimeoutSec), 30))
        quickEditTimeoutStepper.integerValue = safeTimeout
        quickEditTimeoutValueLabel.stringValue = "\(safeTimeout) сек"
        let timeoutAlpha = settings.quickEditEnabled ? 1.0 : KrabEarTheme.Interaction.disabledOpacity
        quickEditTimeoutStepper.isEnabled = settings.quickEditEnabled
        quickEditTimeoutStepper.alphaValue = timeoutAlpha
        quickEditTimeoutValueLabel.alphaValue = timeoutAlpha
        syncVoiceCommandsToggles(enabled: settings.voiceCommandsEnabled, strictMode: settings.voiceCommandsStrictMode)
        syncRetentionSettings(enabled: settings.autoPurgeEnabled, retentionDays: settings.autoPurgeRetentionDays)
        if let t = objc_getAssociatedObject(self, &STTVocabAssocKeys.autoLearnToggle) as? NSButton {
            t.state = settings.autoLearnCorrectionsEnabled ? .on : .off
        }
        if let t = objc_getAssociatedObject(self, &STTVocabAssocKeys.cdAutoLearnToggle) as? NSButton {
            t.state = settings.autoLearnCorrectionsEnabled ? .on : .off
        }
        syncTextSnippetsToggles(enabled: settings.textSnippetsEnabled)
        syncPhoneticVocabToggles(enabled: settings.phoneticVocabEnabled)
        syncPasteUndoToggle(enabled: settings.pasteUndoEnabled)
        syncSmartFieldFormatToggle(enabled: settings.smartFieldFormatEnabled)
        syncStreamingPasteToggle(enabled: settings.streamingPasteEnabled)
        // Статус шифрования получаем из backend напрямую (не из AgentSettings),
        // потому что available зависит от состояния Keychain, а не только от флага.
        loadEncryptionStatus()
        startSoundButton.state = settings.playStartSound ? .on : .off
        realtimePreviewButton.state = settings.realtimePreviewEnabled ? .on : .off
        overlayFollowCursorButton.state = settings.overlayFollowCursor ? .on : .off
        translateAndPasteButton.state = settings.translateAndPaste ? .on : .off
        autoStartButton.state = settings.autoStartEnabled ? .on : .off
        dockIconButton.state = settings.showDockIcon ? .on : .off
        callNotifyButton.state = settings.callNotifyDefault ? .on : .off
        callAutoSummaryButton.state = settings.callAutoSummary ? .on : .off
        voiceGatewayURLField.stringValue = settings.voiceGatewayURL
        voiceGatewayAPIKeyField.stringValue = settings.voiceGatewayAPIKey
        selectCaptureSourceMode(settings.captureSourceMode)
        switch settings.clipboardMode {
        case "copy_on_fail":
            clipboardModeSelector.selectItem(at: 1)
        case "never_copy":
            clipboardModeSelector.selectItem(at: 2)
        default:
            clipboardModeSelector.selectItem(at: 0)
        }
        audioDuckingButton.state = settings.audioDuckingEnabled ? .on : .off
        audioDuckingSlider.isEnabled = settings.audioDuckingEnabled
        let duckingAlpha = settings.audioDuckingEnabled ? 1.0 : KrabEarTheme.Interaction.disabledOpacity
        audioDuckingSlider.alphaValue = duckingAlpha
        audioDuckingValueLabel.alphaValue = duckingAlpha
        let safeDuckPercent = max(0, min(settings.audioDuckingPercent, 100))
        audioDuckingSlider.doubleValue = Double(safeDuckPercent)
        audioDuckingValueLabel.stringValue = "\(safeDuckPercent)%"
        let safeOverlayPercent = max(15, min(settings.overlayOpacityPercent, 90))
        overlayOpacitySlider.doubleValue = Double(safeOverlayPercent)
        overlayOpacityValueLabel.stringValue = "\(safeOverlayPercent)%"
        // D.10a: AI Settings Sync
        diarizationButton.state = settings.diarizationEnabled ? .on : .off

        // PR #20: sub-caption под диарезацией (tag 202401) — dim к 0.4 при off.
        // UI ONLY: backend читает diarization_enabled только на старте, runtime re-init TBD в follow-up.
        if let subCaption = self.window?.contentView?.viewWithTag(202401) as? NSTextField {
            KrabEarTheme.Motion.animate(
                duration: KrabEarTheme.Motion.Duration.short,
                easing: KrabEarTheme.Motion.Easing.easeOut
            ) {
                subCaption.alphaValue = settings.diarizationEnabled ? 1.0 : 0.4
            }
        }

        syncCloudRewriterControls(settings: settings)
        // mlxAvailable здесь всегда false: этот путь синхронизации не имеет
        // доступа к последнему ответу list_stt_engines (тот приходит только
        // из fetchAndRebuildSTTEnginesCard, см. Task 3 Step 5). syncSettingsControls
        // покрывает значение пикера (subprocess/mlx) и бейдж по последнему
        // ИЗВЕСТНОМУ mlxAvailable — актуализация после факта идёт через
        // completion в Task 3 Step 5, который зовёт syncGigaamTransportControls
        // повторно с настоящим значением.
        syncGigaamTransportControls(settings: settings, mlxAvailable: lastKnownGigaamMlxAvailable)
        llmRewriteButton.state = settings.llmRewriteEnabled ? .on : .off
        // Ensure current model is always visible; fetch LM Studio models async to expand dropdown.
        let currentModel = settings.llmModel
        if llmModelSelector.itemTitles.contains(currentModel) {
            llmModelSelector.selectItem(withTitle: currentModel)
        } else if !currentModel.isEmpty {
            // Model not in dropdown yet — add it immediately so the user sees it selected,
            // async fetch will rebuild the full list shortly.
            if !llmModelSelector.itemTitles.contains(currentModel) {
                llmModelSelector.addItem(withTitle: currentModel)
            }
            llmModelSelector.selectItem(withTitle: currentModel)
        }
        fetchAndPopulateLLMModels(currentModel: currentModel)
        llmModelSelector.isEnabled = settings.llmRewriteEnabled
        llmModelSelector.alphaValue = settings.llmRewriteEnabled ? 1.0 : KrabEarTheme.Interaction.disabledOpacity
        glossaryStatusLabel.stringValue = "Глоссарий: \(settings.translationGlossary.count)"
        // Reload glossary search list with current filter query.
        reloadGlossaryList(
            glossary: settings.translationGlossary,
            query: glossarySearchField.stringValue
        )

        switch settings.hotkey {
        case "left_option":
            hotkeySelector.selectItem(at: 1)
        case "any_option":
            hotkeySelector.selectItem(at: 2)
        default:
            hotkeySelector.selectItem(at: 0)
        }

        switch settings.hotkeyProfile {
        case "meeting":
            hotkeyProfileSelector.selectItem(at: 1)
        case "translation":
            hotkeyProfileSelector.selectItem(at: 2)
        default:
            hotkeyProfileSelector.selectItem(at: 0)
        }

        // Sync hotkey mode radio buttons
        if settings.hotkeyMode == "hold" {
            hotkeyModeHoldRadio.state = .on
            hotkeyModeToggleRadio.state = .off
        } else {
            hotkeyModeToggleRadio.state = .on
            hotkeyModeHoldRadio.state = .off
        }

        isSyncingTabs = true

        // Тихое восстановление: под isSyncingTabs делегат зеркалит выбор, но не сохраняет его.
        selectPanelTab(PanelTab.from(settingsValue: settings.uiLastTab))
        isSyncingTabs = false
        applyHistoryFocusMode(settings.historyFocusMode)
        applyHistoryTextDensity(settings.historyTextDensity)
        syncVoiceAssistantControls()
        syncSelectionTranslatorControls()
        isSyncingSettings = false
        updateLoadMoreButtonCaption()
        refreshCaptureSourceHint()
        refreshCallAssistState()
    }

    // MARK: - Gemini 3.1 Pro Design Helpers (Settings Redesign)

    /// Унифицированная строка настройки: лейбл слева, опциональный badge рядом с лейблом,
    /// контрол прижат вправо, описание снизу мелким шрифтом.
    @MainActor
    func makeSettingRow(
        label: String,
        description: String? = nil,
        control: NSView,
        badge: NSView? = nil
    ) -> NSView {
        let labelField = NSTextField(labelWithString: label)
        labelField.font = KrabEarTheme.Typography.body
        labelField.textColor = KrabEarTheme.Colors.textPrimary

        let labelStack = NSStackView()
        labelStack.orientation = .horizontal
        labelStack.spacing = KrabEarTheme.Metrics.tight
        labelStack.alignment = .centerY
        labelStack.addArrangedSubview(labelField)
        if let badge {
            labelStack.addArrangedSubview(badge)
        }

        // Spacer: suppressed from accessibility and focus traversal — it is a purely
        // visual layout element; allowing Tab to land here wastes a key press.
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setAccessibilityElement(false)

        let hStack = AdaptiveRowStackView()  // строка встаёт столбиком на узком окне
        hStack.orientation = .horizontal
        hStack.distribution = .fill
        hStack.alignment = .centerY
        hStack.spacing = KrabEarTheme.Metrics.standard
        hStack.addArrangedSubview(labelStack)
        hStack.addArrangedSubview(spacer)
        hStack.addArrangedSubview(control)

        if let desc = description {
            let descLabel = NSTextField(labelWithString: desc)
            descLabel.font = KrabEarTheme.Typography.caption
            descLabel.textColor = KrabEarTheme.Colors.textDisabled
            descLabel.lineBreakMode = .byWordWrapping
            descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let vStack = NSStackView()
            vStack.orientation = .vertical
            vStack.alignment = .leading
            vStack.spacing = KrabEarTheme.Metrics.tight
            vStack.addArrangedSubview(hStack)
            vStack.addArrangedSubview(descLabel)
            // No explicit widthAnchor constraint needed: NSStackView with .leading
            // alignment already stretches arranged subviews to match the stack's
            // width. An explicit hStack↔vStack constraint activated before vStack
            // is parented causes "no common ancestor" NSGenericException (KRAB-EAR-AGENT-2).
            return vStack
        }
        return hStack
    }

    /// Тонкий горизонтальный разделитель для разбивки карточек на зоны.
    /// Использует NSBox.separator (AppKit-managed rendering) вместо bare NSView,
    /// чтобы цвет разделителя применялся корректно до того как view добавляется в окно.
    @MainActor
    func makeSeparator() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        return separator
    }

    /// Лейбл-бейдж: малый текст, цвет из KrabEarTheme, опциональный тултип.
    @MainActor
    func makeBadge(text: String, color: NSColor, tooltip: String? = nil, symbol: String? = nil) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
        
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.alignment = .centerY
        
        if let symbol = symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let imageView = NSImageView(image: image)
            imageView.contentTintColor = color
            imageView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            stack.addArrangedSubview(imageView)
        }
        
        let label = NSTextField(labelWithString: text)
        label.font = KrabEarTheme.Typography.captionMedium.tabular()
        label.textColor = color
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        stack.addArrangedSubview(label)
        
        container.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6)
        ])
        
        if let tooltip = tooltip {
            container.toolTip = tooltip
        }
        
        return container
    }

    /// Тонкий подзаголовок для группировки внутри карточки.
    @MainActor
    func makeSubhead(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = KrabEarTheme.Typography.captionMedium
        label.textColor = KrabEarTheme.Colors.textSecondary
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        return label
    }

    /// Строка с NSButton.switch в стиле Liquid Glass + лейбл + опциональный badge.
    @MainActor
    func makeSwitchRow(
        label: String,
        description: String? = nil,
        button: NSButton,
        statusBadge: NSView? = nil
    ) -> NSView {
        KrabEarTheme.styleCheckbox(button)
        return makeSettingRow(label: label, description: description, control: button, badge: statusBadge)
    }

    // MARK: - Audio Pipeline Section (PR #20 — Gemini 3.1 Pro)
    //
    // UI ONLY — IPC runtime apply (settings_service + engine.py diarization re-init
    // on-the-fly) является follow-up Claude PR. Эта PR wires toggle/picker через
    // applySettingsPatch → значение персистит в settings.json, НО backend читает
    // diarization_enabled / quality_profile только на старте.
    //
    // AudioEngine.__init__ кэширует pyannote pipeline, hot-swap out of scope для MVP.
    // User-facing restart hint показывается явно.
    func buildAudioPipelineSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "dictation_audio_pipeline",
            title: "Аудио-пайплайн",
            isExpanded: true,
            iconSymbol: "waveform"
        )

        let card = ThemeCardView()

        // 1. Diarization Toggle Row — Gemini design: makeSwitchRow + GPU-crash badge.
        //    Reparents global `diarizationButton` (был в aiSettingsRow1 / AI секции)
        //    в новую секцию. AppKit автоматически удаляет view из старого superview
        //    при addArrangedSubview в новый stack.
        diarizationButton.title = ""
        diarizationButton.setButtonType(.switch)
        diarizationButton.setAccessibilityLabel(
            "Включить разделение говорящих (диарезация pyannote через Metal). Требует перезапуск backend."
        )

        let gpuCrashBadge = makeBadge(
            text: "бета",
            color: KrabEarTheme.Colors.warning, // предупреждение, не ошибка — orange через токен
            tooltip: "Может вызывать сбой GPU на Apple Silicon. Отключите при нестабильной работе.",
            symbol: "exclamationmark.triangle.fill"
        )

        let diarSubCaption = NSTextField(labelWithString:
            "pyannote.audio через Metal. На M4 + macOS 26 возможен краш инициализации — выключайте, если backend падает на старте."
        )
        diarSubCaption.font = KrabEarTheme.Typography.caption
        diarSubCaption.textColor = KrabEarTheme.Colors.textDisabled
        diarSubCaption.lineBreakMode = .byWordWrapping
        diarSubCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        diarSubCaption.tag = 202401 // Linked к syncSettingsControls alpha animation
        diarSubCaption.setAccessibilityLabel(
            "Подсказка: pyannote.audio через Metal, возможен краш на M4+macOS 26"
        )

        // Оборачиваем в вертикальный стек: строка-toggle + sub-caption
        let diarRowInner = makeSwitchRow(
            label: "Разделение говорящих",
            button: diarizationButton,
            statusBadge: gpuCrashBadge
        )
        let diarRow = NSStackView()
        diarRow.orientation = .vertical
        diarRow.alignment = .leading
        diarRow.spacing = KrabEarTheme.Metrics.tight
        diarRow.addArrangedSubview(diarRowInner)
        diarRow.addArrangedSubview(diarSubCaption)

        // 2. Quality Profile Row — Gemini design: makeSettingRow.
        //    Reparents global `qualitySelector` (был в settingsRow1 / Recording секции).
        qualitySelector.setAccessibilityLabel(
            "Выбор профиля качества STT: Balanced для скорости, Max для точности"
        )

        let qualRow = makeSettingRow(
            label: "Качество распознавания",
            description: "Balanced — whisper-large-v3-turbo, быстро. Max — candidate chain (v3 → turbo), точнее на сложных записях, ~2× медленнее.",
            control: qualitySelector
        )

        // 3. GigaAM-RNNT v2 toggle — RU специализированная модель (опционально).
        //    Pre-flight check на venv (~/.venv_krab_ear_gigaam) делается в handler.
        gigaamEnabledButton.title = ""
        gigaamEnabledButton.setButtonType(.switch)
        gigaamEnabledButton.setAccessibilityLabel(
            "Включить GigaAM-RNNT v2 для русского STT — ~2.5× выше точность на разговорной речи. Требует установки venv через scripts/install_gigaam_venv.command."
        )

        let gigaamBetaBadge = makeBadge(
            text: "RU only",
            color: KrabEarTheme.Colors.accent,
            tooltip: "Работает только для русского. Для en/es остаётся whisper."
        )

        let gigaamSubCaption = NSTextField(labelWithString:
            "WER ~3.8% vs whisper ~9.8% на русском. Hard-limit ~25 сек на одну диктовку (long-form пока не поддерживается). Требует install_gigaam_venv.command (одноразово)."
        )
        gigaamSubCaption.font = KrabEarTheme.Typography.caption
        gigaamSubCaption.textColor = KrabEarTheme.Colors.textDisabled
        gigaamSubCaption.lineBreakMode = .byWordWrapping
        gigaamSubCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let gigaamRowInner = makeSwitchRow(
            label: "GigaAM-RNNT v2 для русского",
            button: gigaamEnabledButton,
            statusBadge: gigaamBetaBadge
        )
        let gigaamRow = NSStackView()
        gigaamRow.orientation = .vertical
        gigaamRow.alignment = .leading
        gigaamRow.spacing = KrabEarTheme.Metrics.tight
        gigaamRow.addArrangedSubview(gigaamRowInner)
        gigaamRow.addArrangedSubview(gigaamSubCaption)

        // 4. STT engine indicator — read-only label showing last active engine.
        sttEngineLabel.font = KrabEarTheme.Typography.body
        sttEngineLabel.textColor = KrabEarTheme.Colors.accent
        sttEngineLabel.setContentHuggingPriority(.required, for: .horizontal)
        sttEngineLabel.setAccessibilityLabel("Последний использованный STT движок")

        let engineRow = makeSettingRow(
            label: "Активный STT движок",
            description: "Движок, использованный при последней транскрибации. Обновляется автоматически.",
            control: sttEngineLabel
        )

        // Assemble card (ThemeCardView content stack уже vertical + leading).
        card.contentStackView.addArrangedSubview(diarRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(qualRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(gigaamRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(engineRow)

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - Translation Section

    /// Секция «Перевод» в Live Translation tab.
    /// Строки: режим перевода, сеть, стиль, swap, глоссарий.
    /// Переписана через makeSettingRow / makeSwitchRow / makeSeparator (Path A).
    func buildTranslationSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "live_translation_settings",
            title: "Настройки перевода",
            isExpanded: true,
            iconSymbol: "globe"
        )
        let card = ThemeCardView()

        // 1. Translation mode
        translationSelector.setAccessibilityLabel("Режим перевода: направление или выключен")
        let modeRow = makeSettingRow(
            label: "Перевод",
            description: "Off — без перевода. Auto — определяет язык автоматически. Bilingual — добавляет оба языка в вывод.",
            control: translationSelector
        )

        // 2. Network mode
        networkSelector.setAccessibilityLabel("Режим сети: offline или online")
        let networkRow = makeSettingRow(
            label: "Сеть",
            description: "Offline default — STT только локально. Offline strict — никаких внешних запросов. Online opt-in — разрешить облако явно.",
            control: networkSelector
        )

        // 3. Translation style
        translationStyleSelector.setAccessibilityLabel("Стиль перевода: нейтральный, разговорный или официальный")
        let styleRow = makeSettingRow(
            label: "Стиль перевода",
            description: "Neutral — стандартный. Chat — разговорный. Formal — официальный.",
            control: translationStyleSelector
        )

        card.contentStackView.addArrangedSubview(modeRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(networkRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(styleRow)

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - LLM Section

    /// Секция «LLM постобработка» в Dictation tab.
    /// Строки: toggle LLM rewrite + модель.
    /// Переписана через makeSwitchRow / makeSettingRow / makeSeparator (Path A).
    func buildLLMSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "dictation_llm",
            title: "LLM постобработка",
            isExpanded: false,
            iconSymbol: "brain"
        )
        let card = ThemeCardView()

        // 1. LLM rewrite toggle
        llmRewriteButton.title = ""
        llmRewriteButton.setButtonType(.switch)
        llmRewriteButton.setAccessibilityLabel("Включить LLM постобработку текста транскрипции через LM Studio")
        let llmBetaBadge = makeBadge(
            text: "бета",
            color: KrabEarTheme.Colors.warning,
            tooltip: "LM Studio должен быть запущен локально с совместимой моделью.",
            symbol: "exclamationmark.triangle.fill"
        )
        let llmToggleRow = makeSwitchRow(
            label: "LLM постобработка",
            description: "Пропускает транскрипт через локальную LLM (LM Studio) для улучшения читаемости. Требует запущенный LM Studio.",
            button: llmRewriteButton,
            statusBadge: llmBetaBadge
        )

        // 2. Model selector
        llmModelSelector.setAccessibilityLabel("Выбор LLM-модели для постобработки")
        let modelRow = makeSettingRow(
            label: "Модель LLM",
            description: "Должна совпадать с именем загруженной модели в LM Studio.",
            control: llmModelSelector
        )

        card.contentStackView.addArrangedSubview(llmToggleRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(modelRow)

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - Hotkey Section

    /// Секция «Горячие клавиши» в Dictation tab.
    /// Строки: hotkey selector + hotkey mode (toggle/hold) + hotkey profile.
    /// Переписана через makeSettingRow / makeSeparator (Path A).
    func buildHotkeySection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "dictation_hotkeys",
            title: "Горячие клавиши",
            isExpanded: false,
            iconSymbol: "keyboard"
        )
        let card = ThemeCardView()

        // 1. Hotkey key selector
        hotkeySelector.setAccessibilityLabel("Выбор клавиши-триггера: Right Option, Left Option или любой Option")
        let hotkeyRow = makeSettingRow(
            label: "Клавиша записи",
            description: "Выберите клавишу для управления записью.",
            control: hotkeySelector
        )

        // 2. Hotkey mode: toggle vs hold
        hotkeyModeToggleRadio.target = self
        hotkeyModeToggleRadio.action = #selector(onHotkeyModeChanged)
        hotkeyModeToggleRadio.setAccessibilityLabel("Режим Toggle: нажать — старт, нажать снова — стоп")
        hotkeyModeHoldRadio.target = self
        hotkeyModeHoldRadio.action = #selector(onHotkeyModeChanged)
        hotkeyModeHoldRadio.setAccessibilityLabel("Режим Hold: зажать — пишет, отпустить — стоп")
        // Группируем в вертикальный стек
        let radioStack = NSStackView(views: [hotkeyModeToggleRadio, hotkeyModeHoldRadio])
        radioStack.orientation = .vertical
        radioStack.alignment = .leading
        radioStack.spacing = 4
        let modeRow = makeSettingRow(
            label: "Режим клавиши",
            description: "Toggle — классический режим. Hold — зажал клавишу → пишет, отпустил → транскрибирует.",
            control: radioStack
        )

        // 3. Hotkey profile
        hotkeyProfileSelector.setAccessibilityLabel("Профиль горячей клавиши: Default, Meeting или Translation")
        let profileRow = makeSettingRow(
            label: "Профиль",
            description: "Default — стандартные параметры. Meeting — оптимизация для совещаний. Translation — автоматический перевод.",
            control: hotkeyProfileSelector
        )

        card.contentStackView.addArrangedSubview(hotkeyRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(modeRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(profileRow)

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - System Section

    /// Секция «Система» в Dictation tab.
    /// Строки: audioDucking toggle + slider, overlay opacity slider, autoStart toggle, dockIcon toggle.
    /// Переписана через makeSwitchRow / makeSettingRow / makeSeparator (Path A).
    @MainActor
    private func makeClaudeDesignToggle() -> NSButton {
        let abToggle = NSButton(checkboxWithTitle: "", target: self, action: #selector(onUseClaudeDesignChanged))
        abToggle.setButtonType(.switch)
        abToggle.state = UserDefaults.standard.useClaudeDesignVariant ? .on : .off
        abToggle.tag = 202501
        return abToggle
    }

    // MARK: - Размер текста (PR 5c)

    /// Готовит общий для обоих вариантов переключатель «Размер текста».
    @MainActor
    func configureTextSizeSelector() {
        textSizeSelector.target = self
        textSizeSelector.action = #selector(onTextSizeChanged(_:))
        textSizeSelector.font = KrabEarTheme.Typography.body
        textSizeSelector.segmentStyle = .rounded
        textSizeSelector.setAccessibilityLabel("Размер текста")
        if let idx = TextSizeLevel.allCases.firstIndex(of: UserDefaults.standard.textSizeLevel) {
            textSizeSelector.selectedSegment = idx
        }
    }

    /// Честная подпись под переключателем (≥ 12 pt, переносится по словам).
    /// Ширину задаёт `pinTextSizeNoteWidth` — уже после addArrangedSubview.
    @MainActor
    func makeTextSizeNote() -> NSTextField {
        let note = NSTextField(wrappingLabelWithString: TextSizeLevel.honestNote)
        note.font = KrabEarTheme.Typography.captionLarge
        note.textColor = KrabEarTheme.Colors.textSecondary
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        note.setAccessibilityIdentifier("text_size_note")
        return note
    }

    /// Ширина подписи — по ширине стека карточки (оба уже в одной иерархии).
    @MainActor
    func pinTextSizeNoteWidth(_ note: NSTextField, in stack: NSStackView) {
        let width = note.widthAnchor.constraint(equalTo: stack.widthAnchor)
        width.isActive = true
    }

    @objc func onTextSizeChanged(_ sender: NSSegmentedControl) {
        let all = TextSizeLevel.allCases
        guard all.indices.contains(sender.selectedSegment) else { return }
        let level = all[sender.selectedSegment]
        guard level != UserDefaults.standard.textSizeLevel else { return }
        UserDefaults.standard.textSizeLevel = level
        KrabEarTheme.Typography.applyTextSize(level)
        // Пересборка — на следующем витке run loop: контрол не снимаем из иерархии
        // посреди его собственного action. Окно не перезапускается.
        DispatchQueue.main.async { [weak self] in self?.applyVisualTheme() }
    }

    func buildSystemSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "dictation_system_settings",
            title: "Система",
            isExpanded: false,
            iconSymbol: "gearshape"
        )
        let card = ThemeCardView()

        // 1. Audio ducking toggle
        audioDuckingButton.title = ""
        audioDuckingButton.setButtonType(.switch)
        audioDuckingButton.setAccessibilityLabel("Приглушать системный звук во время записи")
        let duckingToggleRow = makeSwitchRow(
            label: "Приглушение звука при записи",
            description: "Снижает громкость системного аудио во время диктовки — уменьшает обратную связь и эхо.",
            button: audioDuckingButton
        )

        // 2. Audio ducking percent slider (complex layout — not helper-ified)
        //    Slider + value label together don't fit makeSettingRow's single-control model;
        //    assembled manually consistent with the existing pattern used in buildAudioPipelineSection.
        let duckLabelField = NSTextField(labelWithString: "Громкость при записи")
        duckLabelField.font = KrabEarTheme.Typography.body
        duckLabelField.textColor = KrabEarTheme.Colors.textPrimary
        let duckSpacer = NSView()
        duckSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        duckSpacer.setAccessibilityElement(false)
        let duckSliderStack = NSStackView()
        duckSliderStack.orientation = .horizontal
        duckSliderStack.spacing = KrabEarTheme.Metrics.tight
        duckSliderStack.alignment = .centerY
        audioDuckingValueLabel.font = KrabEarTheme.Typography.monospace.tabular()
        duckSliderStack.addArrangedSubview(audioDuckingSlider)
        duckSliderStack.addArrangedSubview(audioDuckingValueLabel)
        let duckRow = NSStackView()
        duckRow.orientation = .horizontal
        duckRow.distribution = .fill
        duckRow.alignment = .centerY
        duckRow.spacing = KrabEarTheme.Metrics.standard
        duckRow.addArrangedSubview(duckLabelField)
        duckRow.addArrangedSubview(duckSpacer)
        duckRow.addArrangedSubview(duckSliderStack)

        // 3. Overlay opacity slider (same complex layout)
        let overlayLabelField = NSTextField(labelWithString: "Прозрачность Live Preview")
        overlayLabelField.font = KrabEarTheme.Typography.body
        overlayLabelField.textColor = KrabEarTheme.Colors.textPrimary
        let overlaySpacer = NSView()
        overlaySpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        overlaySpacer.setAccessibilityElement(false)
        let overlaySliderStack = NSStackView()
        overlaySliderStack.orientation = .horizontal
        overlaySliderStack.spacing = KrabEarTheme.Metrics.tight
        overlaySliderStack.alignment = .centerY
        overlayOpacityValueLabel.font = KrabEarTheme.Typography.monospace.tabular()
        overlaySliderStack.addArrangedSubview(overlayOpacitySlider)
        overlaySliderStack.addArrangedSubview(overlayOpacityValueLabel)
        let overlayRow = NSStackView()
        overlayRow.orientation = .horizontal
        overlayRow.distribution = .fill
        overlayRow.alignment = .centerY
        overlayRow.spacing = KrabEarTheme.Metrics.standard
        overlayRow.addArrangedSubview(overlayLabelField)
        overlayRow.addArrangedSubview(overlaySpacer)
        overlayRow.addArrangedSubview(overlaySliderStack)

        // 4. Autostart toggle
        autoStartButton.title = ""
        autoStartButton.setButtonType(.switch)
        autoStartButton.setAccessibilityLabel("Запускать Krab Ear автоматически при входе в систему")
        let autoStartRow = makeSwitchRow(
            label: "Автозапуск при старте macOS",
            description: "Krab Ear запускается автоматически через LaunchAgent при входе в систему.",
            button: autoStartButton
        )

        // 5. Dock icon toggle
        dockIconButton.title = ""
        dockIconButton.setButtonType(.switch)
        dockIconButton.setAccessibilityLabel("Показывать иконку в Dock")
        let dockRow = makeSwitchRow(
            label: "Иконка в Dock",
            description: "Показывать иконку приложения в Dock. По умолчанию Krab Ear работает только в строке меню.",
            button: dockIconButton
        )

        // 6. A/B variant toggle — Claude Design compact layout
        let abToggle = makeClaudeDesignToggle()
        let abRow = makeSwitchRow(
            label: "Использовать компактную вёрстку (Claude Design A/B)",
            description: "Переключает панель настроек между Gemini-дизайном (по умолчанию) и компактным Claude Design. Изменение вступает в силу при следующем открытии панели.",
            button: abToggle
        )

        card.contentStackView.addArrangedSubview(makeSubhead("ЗВУК"))
        card.contentStackView.addArrangedSubview(duckingToggleRow)
        card.contentStackView.addArrangedSubview(duckRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(makeSubhead("ИНТЕРФЕЙС И ЗАПУСК"))
        card.contentStackView.addArrangedSubview(overlayRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(autoStartRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(dockRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        // 7. Размер текста (PR 5c)
        configureTextSizeSelector()
        let textSizeRow = makeSettingRow(label: "Размер текста", control: textSizeSelector)
        let textSizeNote = makeTextSizeNote()

        card.contentStackView.addArrangedSubview(makeSubhead("ДИЗАЙН"))
        card.contentStackView.addArrangedSubview(textSizeRow)
        card.contentStackView.addArrangedSubview(textSizeNote)
        pinTextSizeNoteWidth(textSizeNote, in: card.contentStackView)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(abRow)
        // 8. Новый вид «Стекло + Фокус» (шаг G2b): по умолчанию выключен.
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(makeSwitchRow(
            label: "Новый вид «Стекло + Фокус»",
            description: HistoryPanelController.glassFocusToggleNote,
            button: makeGlassFocusToggle()
        ))

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - Voice Assistant Section (PR 1.5, Path A refactor)

    /// Секция «Разговор с AI» в Settings tab.
    /// Содержит:
    ///   1. Toggle «Включить горячую клавишу» (Right Option double-tap)
    ///   2. Toggle «Детектор пробуждения Краб» (Porcupine, default OFF)
    ///   3. Dropdown «Предпочтительный движок» (auto / moshi / seamless)
    ///   4. Dropdown «Мозг LLM» (auto / qwen3-30b / qwen3-4b)
    /// Переписана через makeSwitchRow / makeSettingRow / makeSeparator (Path A).
    func buildVoiceAssistantSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "settings_voice_assistant",
            title: "Разговор с AI",
            isExpanded: false,
            iconSymbol: "sparkles"
        )

        let card = ThemeCardView()

        // 1. Hotkey double-tap toggle
        vaHotkeyToggle.title = ""
        vaHotkeyToggle.setButtonType(.switch)
        vaHotkeyToggle.setAccessibilityLabel("Включить запуск разговора с AI двойным тапом Right Option")
        let hotkeyToggleRow = makeSwitchRow(
            label: "Горячая клавиша (двойной тап Right Option)",
            description: "Двойной тап Right Option за 300 мс запускает или останавливает разговор с AI. Одиночный hold сохраняет диктовку.",
            button: vaHotkeyToggle
        )

        // 2. Wake word toggle (openWakeWord в backend, IPC-поллинг — spec 2026-07-05)
        vaWakeWordToggle.title = ""
        vaWakeWordToggle.setButtonType(.switch)
        vaWakeWordToggle.setAccessibilityLabel("Включить детектор слова-пробуждения (openWakeWord)")
        let wakePrivacyBadge = makeBadge(
            text: "приватность",
            color: KrabEarTheme.Colors.textSecondary,
            tooltip: "Слушает только слово-пробуждение локально (openWakeWord, Apache-2.0, без ключей). Ставится на паузу при записи, разговоре и в privacy mode. По умолчанию выключен.",
            symbol: "lock.fill"
        )
        let wakeWordRow = makeSwitchRow(
            label: "Детектор слова-пробуждения",
            description: "openWakeWord в backend — без ключей и регистраций. Скажи слово-пробуждение — откроется «Разговор с AI». По умолчанию выключен — приватность.",
            button: vaWakeWordToggle,
            statusBadge: wakePrivacyBadge
        )

        // 2a. Статус движка
        vaWakeWordStatusLabel.font = KrabEarTheme.Typography.captionLarge
        vaWakeWordStatusLabel.textColor = KrabEarTheme.Colors.textSecondary
        vaWakeWordStatusLabel.lineBreakMode = .byTruncatingTail
        let wakeStatusRow = makeSettingRow(
            label: "Статус",
            description: "Установлен ли openWakeWord в Python-окружении backend.",
            control: vaWakeWordStatusLabel
        )

        // 2b. Модель (слово-пробуждение)
        vaWakeWordModelSelector.removeAllItems()
        vaWakeWordModelSelector.addItems(withTitles: ["hey_jarvis", "alexa", "hey_mycroft"])
        vaWakeWordModelSelector.setAccessibilityLabel("Модель слова-пробуждения")
        let savedWakeModel = UserDefaults.standard.string(forKey: "KrabEar_WakeWordModel") ?? "hey_jarvis"
        vaWakeWordModelSelector.selectItem(withTitle: savedWakeModel)
        let wakeModelRow = makeSettingRow(
            label: "Слово-пробуждение",
            description: "Встроенные модели openWakeWord (англ.). Кастомная «Краб» (.onnx в wake_word_models/) появится в списке автоматически.",
            control: vaWakeWordModelSelector
        )

        // 2c. Порог уверенности
        vaWakeWordThresholdSlider.isContinuous = false
        vaWakeWordThresholdSlider.setAccessibilityLabel("Порог уверенности детектора слова-пробуждения")
        let savedWakeThreshold = UserDefaults.standard.double(forKey: "KrabEar_WakeWordThreshold")
        vaWakeWordThresholdSlider.doubleValue = savedWakeThreshold > 0 ? savedWakeThreshold : 0.5
        let wakeThresholdRow = makeSettingRow(
            label: "Порог уверенности",
            description: "Ниже — чувствительнее (больше ложных срабатываний), выше — строже. По умолчанию 0.5.",
            control: vaWakeWordThresholdSlider
        )

        // 3. Engine selector
        vaEngineSelector.removeAllItems()
        vaEngineSelector.addItems(withTitles: ["Авто", "Moshi (EN, 160 мс)", "SeamlessM4T (RU/ES, 1–2 с)"])
        vaEngineSelector.setAccessibilityLabel("Предпочтительный движок для разговора с AI")
        let engineRow = makeSettingRow(
            label: "Движок",
            description: "Moshi — для английского, быстрее. SeamlessM4T — для русского и других языков.",
            control: vaEngineSelector
        )

        // 4. Режим мозга (порядок провайдеров). Выбор КОНКРЕТНОЙ модели убран:
        // Voice Gateway не читает параметр `brain`, а модель берёт из своего
        // глобального env — прежний селектор был декоративным.
        vaBrainModeSelector.removeAllItems()
        vaBrainModeSelector.addItems(withTitles: [
            "Авто — Краб первым, быстрый откат",   // "auto"
            "Быстрый — локальная модель первой",   // "fast"
            "Краб — ждать основной мозг",          // "krab"
        ])
        vaBrainModeSelector.setAccessibilityLabel("Режим выбора мозга для разговора с AI")
        let brainRow = makeSettingRow(
            label: "Режим мозга",
            description: "Авто — сначала Краб, при задержке уходим к запасным. "
                + "Быстрый — сразу локальная модель. Краб — дожидаемся основного мозга.",
            control: vaBrainModeSelector
        )

        card.contentStackView.addArrangedSubview(hotkeyToggleRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(wakeWordRow)
        card.contentStackView.addArrangedSubview(wakeStatusRow)
        card.contentStackView.addArrangedSubview(wakeModelRow)
        card.contentStackView.addArrangedSubview(wakeThresholdRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        for row in makeWakeEngineRows() {
            card.contentStackView.addArrangedSubview(row)
        }
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(engineRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(brainRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        for row in makeIdleEndRows() {
            card.contentStackView.addArrangedSubview(row)
        }

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    /// Автозавершение по тишине: тумблер и порог (10 с – 5 мин).
    @MainActor
    func makeIdleEndRows() -> [NSView] {
        configureIdleEndControls()
        let toggleRow = makeSwitchRow(
            label: "Завершать разговор после тишины",
            description: "Если вы молчите и AI не говорит, разговор закрывается сам и микрофон освобождается. "
                + "Так ассистент не «просыпается» от шума после «Прервать».",
            button: vaIdleEndToggle
        )
        let secondsRow = makeSettingRow(
            label: "Тишина до завершения",
            description: "Отсчёт идёт, только пока ассистент слушает.",
            control: vaIdleEndSelector
        )
        let maxRow = makeSettingRow(
            label: "Максимальная длительность разговора",
            description: "Страховка: даже при шуме или ролике в комнате разговор закроется сам и микрофон освободится. "
                + "Если потолок наступил посреди ответа, ассистент договорит (не дольше минуты).",
            control: vaMaxDurationSelector
        )
        let voiceEndRow = makeSwitchRow(
            label: "Завершать разговор голосом",
            description: "Скажите «отключись» или «заверши разговор» (также «до свидания», «пока»), и разговор закроется, "
                + "а микрофон освободится. Без этого ассистент отвечал «хорошо», но продолжал слушать.",
            button: vaVoiceEndToggle
        )
        return [toggleRow, secondsRow, maxRow, voiceEndRow]
    }

    @MainActor
    func configureIdleEndControls() {
        vaIdleEndToggle.title = ""
        vaIdleEndToggle.setButtonType(.switch)
        vaIdleEndToggle.setAccessibilityLabel("Завершать разговор с AI после тишины")
        vaVoiceEndToggle.title = ""
        vaVoiceEndToggle.setButtonType(.switch)
        vaVoiceEndToggle.setAccessibilityLabel("Завершать разговор с AI по голосовой команде")
        if vaIdleEndSelector.numberOfItems == 0 {
            vaIdleEndSelector.addItems(withTitles: ConversationIdleEndSettings.choices.map(ConversationIdleEndSettings.choiceTitle))
        }
        vaIdleEndSelector.setAccessibilityLabel("Сколько секунд тишины до завершения разговора")
        if vaMaxDurationSelector.numberOfItems == 0 {
            vaMaxDurationSelector.addItems(withTitles: ConversationMaxDurationSettings.choices.map(ConversationMaxDurationSettings.title))
        }
        vaMaxDurationSelector.setAccessibilityLabel("Максимальная длительность разговора с AI")
        syncIdleEndControls()
    }

    func syncIdleEndControls() {
        let defaults = UserDefaults.standard
        let enabled = ConversationIdleEndSettings.isEnabled(in: defaults)
        vaIdleEndToggle.state = enabled ? .on : .off
        vaVoiceEndToggle.state = ConversationVoiceEndSettings.isEnabled(in: defaults) ? .on : .off
        let seconds = ConversationIdleEndSettings.seconds(in: defaults)
        let choices = ConversationIdleEndSettings.choices
        let nearest = choices.indices.min { abs(choices[$0] - seconds) < abs(choices[$1] - seconds) } ?? 2
        vaIdleEndSelector.selectItem(at: nearest)
        vaIdleEndSelector.isEnabled = enabled
        let maxSeconds = ConversationMaxDurationSettings.seconds(in: defaults)
        let maxChoices = ConversationMaxDurationSettings.choices
        let maxNearest = maxChoices.indices.min { abs(maxChoices[$0] - maxSeconds) < abs(maxChoices[$1] - maxSeconds) } ?? 1
        vaMaxDurationSelector.selectItem(at: maxNearest)
    }

    @objc func onVAMaxDurationChanged() {
        let choices = ConversationMaxDurationSettings.choices
        let idx = vaMaxDurationSelector.indexOfSelectedItem
        guard choices.indices.contains(idx) else { return }
        UserDefaults.standard.set(choices[idx], forKey: ConversationMaxDurationSettings.secondsKey)
    }

    @objc func onVAVoiceEndToggleChanged() {
        UserDefaults.standard.set(vaVoiceEndToggle.state == .on, forKey: ConversationVoiceEndSettings.enabledKey)
    }

    @objc func onVAIdleEndToggleChanged() {
        UserDefaults.standard.set(vaIdleEndToggle.state == .on, forKey: ConversationIdleEndSettings.enabledKey)
        vaIdleEndSelector.isEnabled = vaIdleEndToggle.state == .on
    }

    @objc func onVAIdleEndSecondsChanged() {
        let choices = ConversationIdleEndSettings.choices
        let idx = vaIdleEndSelector.indexOfSelectedItem
        guard choices.indices.contains(idx) else { return }
        UserDefaults.standard.set(choices[idx], forKey: ConversationIdleEndSettings.secondsKey)
    }

    // MARK: - VA Settings handlers

    @objc func onVAHotkeyToggleChanged() {
        let enabled = vaHotkeyToggle.state == .on
        UserDefaults.standard.set(enabled, forKey: ConversationHotkeyPolicy.defaultsKey)
        // Применить немедленно через applyConversationHotkeyEnabled
        if let appDelegate = NSApp.delegate as? AgentAppDelegate {
            appDelegate.applyConversationHotkeyEnabled(enabled)
        }
    }

    @objc func onVAWakeWordToggleChanged() {
        let enabled = vaWakeWordToggle.state == .on
        UserDefaults.standard.set(enabled, forKey: "KrabEar_WakeWordEnabled")
        if let appDelegate = NSApp.delegate as? AgentAppDelegate {
            appDelegate.applyWakeWordEnabled(enabled)
            // Зеркало в backend-настройку: он гейтит wake_word_start по
            // wake_word_enabled (F5, 2026-07-29). Без этого тумблер менял бы
            // только локальный UserDefaults, а settings.json продолжал бы
            // расходиться с реальным поведением микрофона.
            appDelegate.syncWakeWordEnabledToBackend(enabled)
        }
        refreshWakeWordStatusRow()
    }

    @objc func onVAWakeWordModelChanged() {
        let model = vaWakeWordModelSelector.titleOfSelectedItem ?? "hey_jarvis"
        UserDefaults.standard.set(model, forKey: "KrabEar_WakeWordModel")
        restartWakeWordIfEnabled()
    }

    @objc func onVAWakeWordThresholdChanged() {
        UserDefaults.standard.set(vaWakeWordThresholdSlider.doubleValue, forKey: "KrabEar_WakeWordThreshold")
        restartWakeWordIfEnabled()
    }

    /// Смена модели/порога на лету: пере-старт wake word сессии, если тумблер включён.
    private func restartWakeWordIfEnabled() {
        guard UserDefaults.standard.bool(forKey: "KrabEar_WakeWordEnabled"),
              let appDelegate = NSApp.delegate as? AgentAppDelegate else { return }
        appDelegate.wakeWordPoller?.deactivate()
        appDelegate.setupWakeWordListenerIfEnabled()
    }

    /// Off-main запрос wake_word_status + wake_word_list_models для статус-строки
    /// и актуального списка моделей (кастомные .onnx из wake_word_models/).
    /// `includeModels == false` — только статус: автоповтор во время прогрева движка
    /// (каждые 2 с) не трогает список моделей, пока пользователь, возможно, в нём.
    func refreshWakeWordStatusRow(failedEngine: WakeEngine? = nil, includeModels: Bool = true) {
        let ipc = self.ipcClient
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = try? ipc.call(method: "wake_word_status", params: [:])
            let models = includeModels ? try? ipc.call(method: "wake_word_list_models", params: [:]) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                let result = status?["result"] as? [String: Any]
                self.applyWakeEngineStatus(result, failedEngine: failedEngine)
                let available = result?["engine_available"] as? Bool ?? false
                self.vaWakeWordStatusLabel.stringValue = available
                    ? "openWakeWord: установлен"
                    : "openWakeWord: не установлен. Установка: pip install -r KrabEar/requirements-wakeword.txt"
                if let list = (models?["result"] as? [String: Any])?["models"] as? [[String: Any]] {
                    let names = list.compactMap { $0["name"] as? String }
                    // Тот же список — не пересобираем: пересборка закрыла бы открытое меню.
                    if !names.isEmpty, names != self.vaWakeWordModelSelector.itemTitles {
                        let selected = self.vaWakeWordModelSelector.titleOfSelectedItem
                        self.vaWakeWordModelSelector.removeAllItems()
                        self.vaWakeWordModelSelector.addItems(withTitles: names)
                        if let selected, names.contains(selected) {
                            self.vaWakeWordModelSelector.selectItem(withTitle: selected)
                        }
                    }
                }
            }
        }
    }

    @objc func onVAEngineSelectorChanged() {
        let idx = vaEngineSelector.indexOfSelectedItem
        let value: String
        switch idx {
        case 1: value = "moshi"
        case 2: value = "seamless"
        default: value = "auto"
        }
        UserDefaults.standard.set(value, forKey: "KrabEar_ConversationEngine")
    }

    @objc func onVABrainModeSelectorChanged() {
        // Значения — allowlist Voice Gateway: {"auto", "fast", "krab"};
        // неизвестное значение они тихо откатывают к дефолту, поэтому
        // отправляем только эти три.
        let idx = vaBrainModeSelector.indexOfSelectedItem
        let value: String
        switch idx {
        case 1: value = "fast"
        case 2: value = "krab"
        default: value = "auto"
        }
        UserDefaults.standard.set(value, forKey: "KrabEar_ConversationBrainMode")
    }

    /// Синхронизировать состояние VA-контролей с UserDefaults.
    func syncVoiceAssistantControls() {
        // Та же политика, что применяет startup-фабрика HotkeyManager: отсутствующий
        // ключ означает ON, а явно сохранённый false обязан остаться OFF.
        vaHotkeyToggle.state = ConversationHotkeyPolicy.isEnabled(in: .standard) ? .on : .off

        syncIdleEndControls()
        let wakeWordEnabled = UserDefaults.standard.bool(forKey: "KrabEar_WakeWordEnabled")
        vaWakeWordToggle.state = wakeWordEnabled ? .on : .off
        refreshWakeWordStatusRow()

        let engine = UserDefaults.standard.string(forKey: "KrabEar_ConversationEngine") ?? "auto"
        switch engine {
        case "moshi":    vaEngineSelector.selectItem(at: 1)
        case "seamless": vaEngineSelector.selectItem(at: 2)
        default:         vaEngineSelector.selectItem(at: 0)
        }

        // 🔴 Читаем НОВЫЙ ключ. Старый KrabEar_ConversationBrain хранил имя
        // модели, которое всё равно никуда не отправлялось (VG не читает
        // параметр `brain`), поэтому мигрировать нечего — начинаем с "auto".
        let brainMode = UserDefaults.standard.string(forKey: "KrabEar_ConversationBrainMode") ?? "auto"
        switch brainMode {
        case "fast": vaBrainModeSelector.selectItem(at: 1)
        case "krab": vaBrainModeSelector.selectItem(at: 2)
        default:     vaBrainModeSelector.selectItem(at: 0)
        }
    }

    // MARK: - Quick Preset Section

    @MainActor
    func makeQuickPresetButtonStack() -> NSStackView {
        let buttonStack = NSStackView()
        buttonStack.orientation = .horizontal
        buttonStack.distribution = .fillEqually
        buttonStack.spacing = KrabEarTheme.Metrics.standard
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        let presetIds = ["default", "meeting", "translation", "call_recording"]
        let presetLabels = ["Default (D)", "Meeting (M)", "Translation (T)", "Call (C)"]
        let activePreset = UserDefaults.standard.string(forKey: "KrabEar_ActivePreset") ?? "default"
        for tag in 0..<presetIds.count {
            let btn = NSButton()
            btn.title = presetLabels[tag]
            btn.bezelStyle = .rounded
            btn.tag = tag
            btn.target = self
            btn.action = #selector(onQuickPresetButtonClicked(_:))
            btn.state = presetIds[tag] == activePreset ? .on : .off
            buttonStack.addArrangedSubview(btn)
        }
        return buttonStack
    }

    func buildQuickPresetSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "settings_quick_presets",
            title: "Пресеты записи",
            isExpanded: true,
            iconSymbol: "slider.horizontal.3"
        )
        let card = ThemeCardView()
        let buttonStack = makeQuickPresetButtonStack()
        let descLabel = NSTextField(labelWithString: "Cmd+Shift+P — следующий пресет")
        descLabel.font = KrabEarTheme.Typography.caption
        descLabel.textColor = KrabEarTheme.Colors.textSecondary
        descLabel.translatesAutoresizingMaskIntoConstraints = false
        card.contentStackView.addArrangedSubview(buttonStack)
        card.contentStackView.addArrangedSubview(descLabel)
        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - Quick Capture Section (C3a Task 3 + C3b Task 2)

    /// Настройки «Быстрые заметки» (спека 2026-07-16-c3-quick-capture-design.md §3.3
    /// + 2026-07-16-c3b-scratchpad-panel.md): opt-in дублирование сохранённой заметки
    /// в Apple Notes / Obsidian, выбор комбинации хоткея старт/стоп, автопоказ
    /// панели-скретчпада. Ни один из четырёх ключей НЕ хранится в кэшируемой
    /// AgentSettings — main+QuickCapture.swift читает их живьём через get_settings
    /// (чекбокс должен действовать сразу, без ожидания следующего цикла обновления
    /// кэша), поэтому эта секция сама гидратирует свои контролы отдельным off-main
    /// запросом (refreshQuickCaptureSectionState, образец refreshWakeWordStatusRow).
    func buildQuickCaptureSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "settings_quick_capture",
            title: "Быстрые заметки",
            isExpanded: true,
            iconSymbol: "note.text.badge.plus"
        )
        let card = ThemeCardView()

        quickCaptureNotesButton.title = ""
        quickCaptureNotesButton.setButtonType(.switch)
        quickCaptureNotesButton.target = self
        quickCaptureNotesButton.action = #selector(onQuickCaptureNotesChanged)
        quickCaptureNotesButton.setAccessibilityLabel("Дублировать сохранённую быструю заметку в Apple Notes")
        let notesRow = makeSwitchRow(
            label: "Дублировать в Apple Notes",
            description: "После сохранения заметки создаёт копию в Notes.app (папка «Krab Ear»). "
                + "Режим приватности блокирует отправку.",
            button: quickCaptureNotesButton
        )

        quickCaptureObsidianButton.title = ""
        quickCaptureObsidianButton.setButtonType(.switch)
        quickCaptureObsidianButton.target = self
        quickCaptureObsidianButton.action = #selector(onQuickCaptureObsidianChanged)
        quickCaptureObsidianButton.setAccessibilityLabel("Синхронизировать сохранённую быструю заметку с Obsidian vault")
        let obsidianRow = makeSwitchRow(
            label: "Синхронизировать в Obsidian",
            description: "Форс-синк заметки в настроенный Obsidian vault. Без настроенного vault синк молча пропускается.",
            button: quickCaptureObsidianButton
        )

        // Глиф-гейт (feedback_glyph_gate_swift_workers): символ Command и символ
        // Option уже рендерятся в проекте (DictationHeroCard "⌥ Right",
        // LiveSubsSettings "Cmd+⌥+Shift+L"), но символы Shift и Control — 0
        // вхождений во всём native/ до этого коммита → НЕ вводим их, используем
        // ASCII "Shift"/"Ctrl" по прецеденту "Cmd+Shift+P" (buildQuickPresetSection)
        // и "Cmd+Ctrl+Z" (pasteUndoButton title).
        quickCaptureHotkeySelector.addItems(withTitles: ["Cmd+Shift+N", "Cmd+⌥+N", "Ctrl+Shift+N"])
        quickCaptureHotkeySelector.target = self
        quickCaptureHotkeySelector.action = #selector(onQuickCaptureHotkeyChanged)
        quickCaptureHotkeySelector.setAccessibilityLabel("Комбинация хоткея старт/стоп быстрой заметки")
        let hotkeyRow = makeSettingRow(
            label: "Хоткей заметки",
            description: "Cmd+Shift+N по умолчанию затеняет «Новую папку» в Finder — при конфликте выберите другую комбинацию.",
            control: quickCaptureHotkeySelector
        )

        // C3b Task 2: плавающая панель-скретчпад — визуальная обратная связь
        // (статус записи, live-текст партиалов, список последних заметок) во
        // время быстрой заметки. Панель всегда доступна вручную из меню-бара
        // («Открыть скретчпад») — этот чекбокс только про АВТОПОКАЗ на старте.
        quickCaptureShowPanelButton.title = ""
        quickCaptureShowPanelButton.setButtonType(.switch)
        quickCaptureShowPanelButton.target = self
        quickCaptureShowPanelButton.action = #selector(onQuickCaptureShowPanelChanged)
        quickCaptureShowPanelButton.setAccessibilityLabel("Показывать плавающую панель-скретчпад при старте быстрой заметки")
        let showPanelRow = makeSwitchRow(
            label: "Показывать скретчпад при записи",
            description: "Плавающая панель с live-текстом и списком последних заметок появляется автоматически при старте заметки.",
            button: quickCaptureShowPanelButton
        )

        card.contentStackView.addArrangedSubview(notesRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(obsidianRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(hotkeyRow)
        card.contentStackView.addArrangedSubview(makeSeparator())
        card.contentStackView.addArrangedSubview(showPanelRow)

        section.contentStackView.addArrangedSubview(card)
        refreshQuickCaptureSectionState()
        return section
    }

    /// Фиксированный порядок ID хоткеев — индекс совпадает с порядком пунктов
    /// дропдауна (Cmd+Shift+N / Cmd+⌥+N / Ctrl+Shift+N) и с allowlist в
    /// settings_validator.py _ENUM_FIELDS["quick_capture_hotkey"].
    private static let quickCaptureHotkeyIds = ["cmd_shift_n", "cmd_opt_n", "ctrl_shift_n"]

    /// Запись настроек Quick Capture идёт через `quickCaptureSync` (QuickCaptureSettingsSync.swift).
    /// Раньше `try?` глотал ошибку set_settings (KEM08-01/-05); затем каждая запись уходила в
    /// параллельную глобальную очередь, откат чекбокса ИНВЕРТИРОВАЛ текущее состояние, а устаревший
    /// `get_settings` безусловно перезаписывал все четыре контрола (KC-S02): быстрые клики и перекрывающиеся
    /// записи показывали владельцу не то состояние экспорта заметок (Apple Notes / Obsidian — наружу).
    /// Теперь: записи и чтения сериализованы; у каждой записи ключа своё поколение; при отказе
    /// ПОСЛЕДНЕЙ записи контрол возвращается к подтверждённому значению (а не инвертируется), отказ
    /// устаревшей записи UI не трогает; ответ `get_settings` не применяется к ключу, по которому после
    /// его запуска началась запись; отсутствующий в ответе ключ контрол не меняет.
    @objc func onQuickCaptureNotesChanged() {
        quickCaptureSync.write(.notes, .flag(quickCaptureNotesButton.state == .on))
    }

    @objc func onQuickCaptureObsidianChanged() {
        quickCaptureSync.write(.obsidian, .flag(quickCaptureObsidianButton.state == .on))
    }

    /// C3b Task 2: живьё читается из main+QuickCapture.swift::showQuickCapturePanelIfEnabled
    /// на каждом старте заметки — здесь только персист значения (тот же паттерн,
    /// что onQuickCaptureNotesChanged/onQuickCaptureObsidianChanged выше).
    @objc func onQuickCaptureShowPanelChanged() {
        quickCaptureSync.write(.showPanel, .flag(quickCaptureShowPanelButton.state == .on))
    }

    /// Смена комбинации → set_settings off-main → пере-арм монитора на новую
    /// комбинацию (stop затем start; start сам живьём перечитает
    /// quick_capture_hotkey через get_settings — см. main+QuickCapture.swift).
    /// KEM08-05: монитор перезапускается ТОЛЬКО после подтверждённой записи —
    /// иначе start перечитал бы старое значение, а UI показывал бы новое.
    @objc func onQuickCaptureHotkeyChanged() {
        let ids = HistoryPanelController.quickCaptureHotkeyIds
        let idx = quickCaptureHotkeySelector.indexOfSelectedItem
        guard idx >= 0, idx < ids.count else { return }
        quickCaptureSync.write(.hotkey, .hotkey(ids[idx])) {
            guard let appDelegate = NSApp.delegate as? AgentAppDelegate else { return }
            appDelegate.stopQuickCaptureHotkeyMonitor()
            appDelegate.startQuickCaptureHotkeyMonitor()
        }
    }

    /// Показывает в контроле подтверждённое/откатываемое значение ключа Quick Capture.
    /// Вызывается только из `quickCaptureSync` (применение ответа get_settings и откат отказа).
    func applyQuickCaptureValue(_ key: QuickCaptureSettingKey, _ value: QuickCaptureSettingValue) {
        switch (key, value) {
        case (.notes, .flag(let on)):
            quickCaptureNotesButton.state = on ? .on : .off
        case (.obsidian, .flag(let on)):
            quickCaptureObsidianButton.state = on ? .on : .off
        case (.showPanel, .flag(let on)):
            quickCaptureShowPanelButton.state = on ? .on : .off
        case (.hotkey, .hotkey(let id)):
            let idx = HistoryPanelController.quickCaptureHotkeyIds.firstIndex(of: id) ?? 0
            quickCaptureHotkeySelector.selectItem(at: idx)
        default:
            break
        }
    }

    /// Гидратирует чекбоксы/дропдаун реальным состоянием backend'а (get_settings
    /// живьём, off-main) — без этого шага контролы показывали бы стейл дефолт
    /// (off / Cmd+Shift+N) после каждого пересоздания панели, даже если
    /// пользователь ранее включил чекбокс в предыдущей сессии.
    func refreshQuickCaptureSectionState() {
        quickCaptureSync.refresh()
    }

    @objc func onQuickPresetButtonClicked(_ sender: NSButton) {
        let presetIds = ["default", "meeting", "translation", "call_recording"]
        guard sender.tag >= 0, sender.tag < presetIds.count else { return }
        let presetId = presetIds[sender.tag]
        (NSApp.delegate as? AgentAppDelegate)?.applyRecordingPreset(presetId, source: "settings")
    }

    // MARK: - STT Engine Indicator

    /// Преобразует сырое значение engine (из get_diagnostics stt.last_engine) в читаемое имя.
    nonisolated func humanReadableSTTEngine(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "—" }
        if raw.hasPrefix("gigaam-") {
            let mode = raw.replacingOccurrences(of: "gigaam-", with: "").uppercased()
            return "GigaAM (\(mode))"
        }
        if raw.contains("whisper-large-v3-mlx") { return "Whisper Large v3 (MLX)" }
        if raw.contains("russian") || raw.contains("antony66") { return "Whisper RU fine-tune" }
        if raw.contains("turbo") { return "Whisper Turbo (MLX)" }
        if raw.contains("whisper") { return "Whisper (MLX)" }
        if raw == "remote" { return "Whisper Remote" }
        if raw == "vad_skip" { return "VAD пропуск (тишина)" }
        return raw
    }

    /// Асинхронно запрашивает get_diagnostics и обновляет sttEngineLabel на main thread.
    /// Вызывается при открытии вкладки Settings и после каждой записи.
    func fetchAndUpdateSTTEngineLabel() {
        let ipc = ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let engineRaw: String?
            do {
                let resp = try ipc.call(method: "get_diagnostics", params: [:])
                let result = resp["result"] as? [String: Any]
                let stt = result?["stt"] as? [String: Any]
                engineRaw = stt?["last_engine"] as? String
            } catch {
                engineRaw = nil
            }
            let label = self.humanReadableSTTEngine(engineRaw)
            DispatchQueue.main.async { [weak self] in
                self?.sttEngineLabel.stringValue = label
                self?.refreshDictationHero()
            }
        }
    }


    // MARK: - CD Builders

    @MainActor
    func cdBuildAudioPipelineSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_dictation_audio_pipeline",
            title: "Аудио-пайплайн",
            isExpanded: false
        )
        let card = CDSettingsCardView()

        // Единственный CD-владелец переключателя: подпись даёт строка.
        diarizationButton.title = ""
        diarizationButton.setButtonType(.switch)
        let diarRow = cdMakeRow(label: "Разделение говорящих", control: diarizationButton, badge: cdMakeBadge(text: "бета", color: KrabEarTheme.Colors.warning))
        let qualRow = cdMakeRow(label: "Качество распознавания", control: qualitySelector)
        let gigaamRow = cdMakeRow(label: "GigaAM-RNNT v2 для русского", control: gigaamEnabledButton, badge: cdMakeBadge(text: "RU only", color: KrabEarTheme.Colors.accent))
        let engineRow = cdMakeRow(label: "Активный STT движок", control: sttEngineLabel)

        card.contentStackView.addArrangedSubview(diarRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(qualRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(gigaamRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(engineRow)

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    @MainActor
    func cdBuildSystemSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_settings_system",
            title: "Система",
            isExpanded: false
        )
        let card = CDSettingsCardView()

        // Единственный CD-владелец этих переключателей: подпись даёт строка.
        for toggle in [audioDuckingButton, autoStartButton, dockIconButton] {
            toggle.title = ""
            toggle.setButtonType(.switch)
        }
        let duckingToggleRow = cdMakeRow(label: "Приглушение звука при записи", control: audioDuckingButton)
        let duckRow = cdMakeSliderRow(label: "Громкость при записи", slider: audioDuckingSlider, valueLabel: audioDuckingValueLabel)
        let overlayRow = cdMakeSliderRow(label: "Прозрачность Live Preview", slider: overlayOpacitySlider, valueLabel: overlayOpacityValueLabel)
        let autoStartRow = cdMakeRow(label: "Автозапуск при старте macOS", control: autoStartButton)
        let dockRow = cdMakeRow(label: "Иконка в Dock", control: dockIconButton)
        let abRow = cdMakeRow(label: "Использовать компактную вёрстку (Claude Design A/B)", control: makeClaudeDesignToggle())
        // Размер текста (PR 5c): тот же экземпляр, что в Gemini-варианте.
        configureTextSizeSelector()
        let textSizeRow = cdMakeRow(label: "Размер текста", control: textSizeSelector)
        let textSizeNote = makeTextSizeNote()

        card.contentStackView.addArrangedSubview(duckingToggleRow)
        card.contentStackView.addArrangedSubview(duckRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(overlayRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(autoStartRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(dockRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(textSizeRow)
        card.contentStackView.addArrangedSubview(textSizeNote)
        pinTextSizeNoteWidth(textSizeNote, in: card.contentStackView)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(abRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(
            cdMakeRow(label: "Новый вид «Стекло + Фокус»", control: makeGlassFocusToggle()))

        section.contentStackView.addArrangedSubview(card)
        return section
    }

    @MainActor
    func cdBuildQuickCaptureSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_settings_quick_capture",
            title: "Быстрые заметки",
            isExpanded: false
        )
        let card = CDSettingsCardView()

        let hotkeyRow = cdMakeRow(label: "Хоткей заметки", control: quickCaptureHotkeySelector)
        let showPanelRow = cdMakeRow(label: "Скретчпад при записи", control: quickCaptureShowPanelButton)
        let notesRow = cdMakeRow(label: "Дублировать в Apple Notes", control: quickCaptureNotesButton)
        let obsidianRow = cdMakeRow(label: "Синхронизировать в Obsidian", control: quickCaptureObsidianButton)

        pasteUndoButton.title = ""
        pasteUndoButton.setButtonType(.switch)
        pasteUndoButton.target = self
        pasteUndoButton.action = #selector(onPasteUndoChanged)
        let undoRow = cdMakeRow(label: "Откат вставки (Cmd+Ctrl+Z)", control: pasteUndoButton)

        card.contentStackView.addArrangedSubview(hotkeyRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(showPanelRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(notesRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(obsidianRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(undoRow)

        section.contentStackView.addArrangedSubview(card)
        refreshQuickCaptureSectionState()
        return section
    }

    @MainActor
    func cdBuildQuickPresetSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_settings_quick_presets",
            title: "Пресеты записи",
            isExpanded: true
        )
        let card = CDSettingsCardView()
        
        let stack = makeQuickPresetButtonStack()
        
        let descLabel = NSTextField(labelWithString: "Cmd+Shift+P — следующий пресет")
        descLabel.font = KrabEarTheme.Typography.caption
        descLabel.textColor = KrabEarTheme.Colors.textSecondary
        descLabel.translatesAutoresizingMaskIntoConstraints = false
        
        card.contentStackView.addArrangedSubview(stack)
        card.contentStackView.addArrangedSubview(descLabel)
        section.contentStackView.addArrangedSubview(card)
        return section
    }

    @MainActor
    func cdBuildVoiceAssistantSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_settings_voice_assistant",
            title: "Разговор с AI",
            isExpanded: false
        )
        let card = CDSettingsCardView()

        vaHotkeyToggle.title = ""
        vaHotkeyToggle.setButtonType(.switch)
        let hkRow = cdMakeRow(label: "Горячая клавиша", control: vaHotkeyToggle)

        vaWakeWordToggle.title = ""
        vaWakeWordToggle.setButtonType(.switch)
        let wakeRow = cdMakeRow(label: "Слово-пробуждение", control: vaWakeWordToggle, badge: cdMakeBadge(text: "приватность", color: KrabEarTheme.Colors.textSecondary))

        let statusRow = cdMakeRow(label: "Статус", control: vaWakeWordStatusLabel)
        let modelRow = cdMakeRow(label: "Модель", control: vaWakeWordModelSelector)
        let threshRow = cdMakeSliderRow(label: "Порог", slider: vaWakeWordThresholdSlider, valueLabel: NSTextField(labelWithString: ""))
        let engineRow = cdMakeRow(label: "Движок", control: vaEngineSelector)
        let brainRow = cdMakeRow(label: "Провайдер", control: vaBrainModeSelector)

        card.contentStackView.addArrangedSubview(hkRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(wakeRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(statusRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(modelRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(threshRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        for row in cdMakeWakeEngineRows() {
            card.contentStackView.addArrangedSubview(row)
        }
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(engineRow)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(brainRow)
        configureIdleEndControls()
        card.contentStackView.addArrangedSubview(cdMakeSeparator())
        card.contentStackView.addArrangedSubview(cdMakeRow(label: "Завершать после тишины", control: vaIdleEndToggle))
        card.contentStackView.addArrangedSubview(cdMakeRow(label: "Тишина до завершения", control: vaIdleEndSelector))
        card.contentStackView.addArrangedSubview(cdMakeRow(label: "Максимум разговора", control: vaMaxDurationSelector))
        card.contentStackView.addArrangedSubview(cdMakeRow(label: "Завершать голосом", control: vaVoiceEndToggle))

        section.contentStackView.addArrangedSubview(card)
        return section
    }

}
