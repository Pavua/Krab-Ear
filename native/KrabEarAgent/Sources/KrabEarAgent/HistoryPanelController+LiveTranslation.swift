/*
 Расширение HistoryPanelController: Live Translation и Realtime Preview.
 Методы для пресета Live Translation, polling realtime-превью,
 форматирования длительности и переключения вкладок.
*/

import AppKit

extension HistoryPanelController {

    static let liveTranslationPresetSavedTitle = "Live Translation"
    static let liveTranslationPresetFailedTitle = "Пресет Live Translation не сохранён"

    /// Итог показываем только по подтверждённой записи: раньше «Включен пресет»
    /// появлялся сразу, даже если бэкенд запись не принял.
    @objc func onEnableLiveTranslationPreset() {
        applySettingsPatchConfirmed([
            "translation_mode": "auto",
            "translation_style": "chat",
            "translate_and_paste": false,
            "realtime_preview_enabled": true,
            "network_mode": "offline_default",
        ]) { [weak self] saved in
            guard let self else { return }
            if saved {
                self.showInfoAlert(
                    title: Self.liveTranslationPresetSavedTitle,
                    body: "Включен пресет: auto-перевод, чат-стиль, realtime preview, вставка оригинала."
                )
            } else {
                // Исход неизвестен: запись могла не дойти или не подтвердиться.
                self.showInfoAlert(
                    title: Self.liveTranslationPresetFailedTitle,
                    body: "Бэкенд не подтвердил запись настроек. Проверьте, что он запущен, и повторите."
                )
            }
        }
    }

    /// Единственный путь смены раздела. Источник правды — mainTabView; делегат
    /// tabView(_:didSelect:) пинует размер, зеркалит выбор в каркас и сохраняет ui_last_tab.
    func selectPanelTab(_ tab: PanelTab) {
        let index = mainTabView.indexOfTabViewItem(withIdentifier: tab.rawValue)
        guard index != NSNotFound else { return }
        // Без неявной анимации: иначе мерцают NSVisualEffectView карточек.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            ctx.allowsImplicitAnimation = false
            mainTabView.selectTabViewItem(at: index)
        }
    }

    /// Зеркалит выбор mainTabView в боковую панель и заголовок шапки.
    /// Чистое представление (без IPC и сохранения) — безопасно звать под isSyncingTabs.
    func syncTabSelectorFromTabView() {
        let raw = String(describing: mainTabView.selectedTabViewItem?.identifier ?? PanelTab.history.rawValue)
        let tab = PanelTab.from(settingsValue: raw)
        panelShell.sidebar.select(tab)
        panelShell.header.title = tab.title
        // Новый каркас (G2b) — тот же выбор в заголовок; programmatic select не зовёт onSelectTab.
        glassFocusShell?.select(tab)
        // Содержимое, собранное после applyVisualTheme (ленивые вью, пересборки), получает
        // правило подписей при показе вкладки. Повторный проход идемпотентен.
        if let view = mainTabView.selectedTabViewItem?.view { KrabEarTheme.wrapLongLabels(in: view) }
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard tabView == mainTabView else { return }
        // Таб 0 (Диктовка) — единственный видимый в момент, когда mainTabView
        // впервые получает реальный размер, поэтому его content view "бесплатно"
        // наследует корректную высоту. Для ЛЮБОГО другого таба, ставшего
        // selected программно (клик tabSelector ИЛИ silent-restore ui_last_tab в
        // syncSettingsControls), NSTabView (.noTabsNoBorder + Auto-Layout-
        // управляемые дочерние view) не гарантированно подгоняет ВЫСОТУ —
        // диагностика подтвердила frame.height == 0 при полностью корректно
        // построенном содержимом внутри. Пинуем size вручную вместо доверия
        // внутренней магии NSTabView; деактивируем предыдущую пару перед новой
        // активацией — иначе стейл-constraint на уже отсоединённом view кидает
        // NSGenericException 'no common ancestor' (KRAB-EAR-AGENT-2 класс).
        NSLayoutConstraint.deactivate(activeTabSizeConstraints)
        activeTabSizeConstraints.removeAll()
        if let contentView = tabViewItem?.view {
            let widthC = contentView.widthAnchor.constraint(equalTo: mainTabView.widthAnchor)
            let heightC = contentView.heightAnchor.constraint(equalTo: mainTabView.heightAnchor)
            widthC.isActive = true
            heightC.isActive = true
            activeTabSizeConstraints = [widthC, heightC]
            contentView.needsLayout = true
            contentView.layoutSubtreeIfNeeded()
        }
        // Зеркалим всегда (и при тихом восстановлении ui_last_tab): иначе подсветка
        // раздела расходится с показанным содержимым. Сохранение — только по действию пользователя.
        syncTabSelectorFromTabView()
        // Архив читаем при каждом показе вкладки: список живёт в backend, локальная копия может устареть.
        if String(describing: tabViewItem?.identifier ?? "") == PanelTab.archive.rawValue { archiveVC?.reload() }
        guard !isSyncingTabs, !isSyncingSettings else { return }
        let raw = String(describing: tabViewItem?.identifier ?? PanelTab.history.rawValue)
        let tab = PanelTab.from(settingsValue: raw)
        // Сохраняем последнюю вкладку вне main thread — sync IPC read() на main вызывал AppHang
        // при каждом переключении вкладки (KRAB-EAR-AGENT-N). ui_last_tab не влияет на UI,
        // поэтому syncSettingsControls здесь не нужен.
        let ipc = ipcClient
        let tabPayload = ["ui_last_tab": tab.rawValue]
        DispatchQueue.global(qos: .utility).async {
            _ = try? ipc.call(method: "set_settings", params: tabPayload)
        }
        // Обновляем индикатор STT движка при открытии вкладки «Диктовка».
        if tab == .dictation {
            fetchAndUpdateSTTEngineLabel()
            // Свежая фаза сразу, а не через тик 0.9 с: иначе после стопа хоткеем на
            // другой вкладке кнопка показывала бы прошлое «Остановить · 00:12».
            refreshRealtimePreview()
        }
    }

    func startPreviewPolling() {
        stopPreviewPolling()
        previewPollTick = 0
        previewTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshRealtimePreview()
                self.previewPollTick += 1
                // Poll Call Assist state only while a session is active — avoids
                // hammering get_call_assist_state when idle (BACKEND-T over-poll /
                // IPC rate-limit fix). callAssistActive is set on every start/stop
                // via applyCallAssistState, and the immediate refresh below + the
                // event-driven refreshes pick up an already-running session.
                if self.callAssistActive, self.previewPollTick % 3 == 0 {
                    self.refreshCallAssistState()
                }
            }
        }
        if let previewTimer {
            RunLoop.main.add(previewTimer, forMode: .common)
        }
        refreshRealtimePreview()
        refreshCallAssistState()
    }

    func stopPreviewPolling() {
        previewTimer?.invalidate()
        previewTimer = nil
        previewPollTick = 0
        invalidateDictationStateRequests()
    }

    /// Отменяет опросы в полёте и свежесть принятой фазы: ответ, заказанный до выключения нового
    /// вида, закрытия или скрытия окна, не должен выглядеть свежим после возврата.
    func invalidateDictationStateRequests() {
        dictationAppliedSequence = dictationRequestSequence
        dictationPhaseUpdatedAt = nil
        refreshGlassFocusStatus()
    }

    /// Видно ли окно панели.
    var isPanelWindowVisible: Bool { panelVisibilityOverride?() ?? (window?.isVisible == true) }

    /// Видна ли сейчас вкладка «Диктовка» (кнопке записи нужно состояние).
    var isDictationTabVisible: Bool {
        guard window?.isVisible == true else { return false }
        return (mainTabView.selectedTabViewItem?.identifier as? String) == PanelTab.dictation.rawValue
    }

    /// Снимок для карточки «Диктовка»: фаза записи + текущие настройки.
    func makeDictationHeroSnapshot() -> DictationHeroSnapshot {
        let settings = settingsProvider()
        return DictationHeroSnapshot(
            phase: dictationPhase,
            hotkey: currentHotkeyLabel(),
            profile: settings.qualityProfile.capitalized,
            autoPaste: settings.autoPaste,
            engine: sttEngineLabel.stringValue
        )
    }

    /// Обновляет карточку «Диктовка»; без изменений снимка ничего не перерисовывается.
    func refreshDictationHero() {
        dictationHero.apply(makeDictationHeroSnapshot())
        refreshGlassFocusStatus()
    }

    /// Фаза из опроса: запоминает её и время, на которое она верна, обновляет карточку и статус каркаса.
    func applyDictationPhase(_ phase: DictationPhase, at date: Date = Date()) {
        dictationPhase = phase
        dictationPhaseUpdatedAt = date
        refreshDictationHero()
    }

    /// Фаза записи из ответа get_recording_state (логика записи не меняется — только вид).
    nonisolated static func dictationPhase(from result: [String: Any]) -> DictationPhase {
        let isRecording = (result["is_recording"] as? Bool) ?? false
        let isFinalizing = (result["is_finalizing"] as? Bool) ?? false
        if isRecording { return .recording(durationSec: (result["duration_sec"] as? Double) ?? 0) }
        return isFinalizing ? .finalizing : .idle
    }

    /// Метка «Realtime» от опроса — только когда её не держит сообщение о сохранении/отказе.
    func setRealtimeStatusUnlessHeld(_ text: String) {
        if let until = realtimeStatusHoldUntil, until > Date() { return }
        realtimeStatusHoldUntil = nil
        realtimeStatusLabel.stringValue = text
    }

    func refreshRealtimePreview() {
        let settings = settingsProvider()
        let previewEnabled = settings.realtimePreviewEnabled
        if !previewEnabled {
            setRealtimeStatusUnlessHeld("Realtime: выключен")
        }
        // Каждый ход таймера: устаревшая фаза в шапке нового каркаса сменяется нейтральным
        // статусом, даже если ответа нет (замечание гейта G2b P2-1).
        refreshGlassFocusStatus()
        // Один и тот же опрос кормит превью, кнопку записи и статус нового каркаса. Когда превью
        // выключено, «Диктовка» не видна и шапку нового каркаса не видно — не опрашиваем вовсе
        // (без новой нагрузки на IPC, урок BACKEND-T). Новый каркас показывает статус записи в
        // каждом разделе, поэтому, пока он в видимом окне, опрос идёт всегда. После `orderOut`
        // (Esc) таймер продолжает идти, но ради одной шапки уже не опрашиваем.
        let heroVisible = isDictationTabVisible
        let shellStatusVisible = isGlassFocusShellInstalled && isPanelWindowVisible
        guard previewEnabled || heroVisible || shellStatusVisible else { return }

        // Wave 59: use callAsync to avoid blocking MainActor (was sync IPC every 0.9 s).
        // The timer Task { @MainActor in ... } context is already async — awaiting here
        // yields MainActor while IPC is in-flight instead of spinning the runloop.
        // Опросы не ждут друг друга, поэтому номер и время запроса фиксируются до await.
        dictationRequestSequence += 1
        let sequence = dictationRequestSequence
        let requestedAt = Date()
        let ipcClient = self.ipcClient
        Task { @MainActor in
            let response = try? await ipcClient.callAsync(
                method: "get_recording_state", params: [:])
            defer { self.dictationRepliesHandled += 1 }
            // Поздний ответ или ошибка старого запроса не откатывает статус и не трогает счётчик
            // неудач. Сравнение с принятым, а не с последним выданным: медленный, но упорядоченный
            // бэкенд не остаётся без статуса.
            guard sequence > self.dictationAppliedSequence else { return }
            self.dictationAppliedSequence = sequence
            guard
                let result = response?["result"] as? [String: Any],
                IPCWire.strictBool(result["is_recording"]) != nil
            else {
                // Нет ответа (или в нём нет булева is_recording): после двух подряд — «Нет связи».
                // Время здесь — момент отказа, иначе долгий таймаут сразу выглядел бы устаревшим.
                self.dictationStateFailures += 1
                if self.dictationStateFailures >= 2 {
                    self.applyDictationPhase(.offline)
                }
                return
            }
            self.dictationStateFailures = 0
            self.applyDictationPhase(HistoryPanelController.dictationPhase(from: result), at: requestedAt)
            guard previewEnabled else { return }

            let isRecording = (result["is_recording"] as? Bool) ?? false
            let durationSec = (result["duration_sec"] as? Double) ?? 0.0
            let previewText = ((result["preview_text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let durationText = HistoryPanelController.formatDuration(durationSec)

            if isRecording {
                self.setRealtimeStatusUnlessHeld("Realtime: запись \(durationText)")
                self.realtimeTextView.string = previewText.isEmpty
                    ? "Слушаю... первые слова появятся через ~1-2 секунды."
                    : previewText
            } else {
                self.setRealtimeStatusUnlessHeld("Realtime: idle")
                if previewText.isEmpty {
                    self.realtimeTextView.string = "Запись не активна."
                } else {
                    self.realtimeTextView.string = previewText
                }
            }
        }
    }

    nonisolated static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", minutes, secs)
    }
}
