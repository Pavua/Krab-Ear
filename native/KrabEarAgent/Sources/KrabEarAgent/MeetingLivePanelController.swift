/*
 MeetingLivePanelController — C2c (спека §2.7 + §2.7a): плавающая панель живой встречи.

 Владение: AgentAppDelegate (main+MeetingPanel.swift, Task 3). Панель показывает
 live-состояние meeting-сессии backend'а; закрытие панели саму сессию НЕ трогает
 (meeting_start/meeting_stop управляются отдельно).

 Task 1 — каркас панели + чистый рендер `render(state:)` (dict → UI, БЕЗ IPC/сети).

 Task 2 — данные: SSE (общий SSESessionDelegate, паттерн LiveSubtitlesOverlay) +
 silence-watchdog + poll-фоллбэк + meeting_stop (IPC строго off-main, AGENT-3) +
 финализация через onFinished колбэк владельца.

 Panel-boilerplate — портирован 1-в-1 из ConversationStatusOverlay (styleMask/level/
 collectionBehavior/drag/savePosition/restorePosition/isOnScreen≥80%) с новым
 positionKey и добавленной resizable-способностью (контент длиннее статус-HUD).

 Глиф-гейт (AGENT-J/M, CLAUDE.md): черновой префикс-глиф задачи из плана (пустой
 круг, HOLLOW BULLET) НЕ встречается в native/Sources (0 хитов) — заменён на «→»
 (297 хитов, established). «✓» уже established (ActionItems/SecuritySettings/
 Diagnostics). «?» — ASCII, гейт не касается.
*/

import AppKit
import Foundation

@MainActor
final class MeetingLivePanelController: NSObject, NSWindowDelegate {

    enum UIState: Equatable {
        case idle        // сессии нет
        case live        // сессия активна, рендерим state
        case startRecovery  // recovery_pending: встреча не запущена, нужен stop (не sticky)
        case finalizing  // meeting_stop отправлен, ждём отчёт (sticky)
        case recoveryPending  // stop не terminal; разрешён явный повтор той же G1
        case privacy     // privacy_mode_active
    }

    private let panel: NSPanel
    private let positionKey = "KrabEar_MeetingLivePanelPosition"

    // --- секции UI (все на KrabEarTheme-токенах) ---
    private let headerTimerLabel = NSTextField(labelWithString: "00:00")
    private let recordIndicator = RecordingIndicator()
    private let degradedBadgeContainer = NSStackView()
    private let degradedBadge = NSTextField(labelWithString: "деградация")
    private let speakersRow = NSStackView()
    private let itemsStack = NSStackView()
    private let transcriptTailLabel = NSTextField(wrappingLabelWithString: "")
    private let transcriptContainer = NSView()
    private let stopButton = ThemeSecondaryButton(title: "Завершить встречу", target: nil, action: nil)
    
    private let statusContainer = NSStackView()
    private let statusIcon = NSImageView()
    private let statusSpinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")

    private(set) var uiState: UIState = .idle
    private var startedAt: TimeInterval?

    /// Идёт ли живая встреча. Нужен агентским сторожам, которым НЕЛЬЗЯ
    /// перезапускать backend посреди встречи: амендмент 2026-07-16 (d18c5e56)
    /// — агент kickstart'ил backend посреди финальной транскрипции, item был
    /// потерян. Локальные `isRecording`/`activeGenerationOwner` для этого не
    /// годятся: при promoted-встрече они намеренно очищаются
    /// (`completePromotedMeetingHandoff` → `.clearCurrentGeneration`).
    var isMeetingLive: Bool { startedAt != nil && !finishedDelivered }
    private var timerTick: Timer?

    // MARK: - Данные (Task 2)

    /// Инжектируется владельцем (main+MeetingPanel.swift, Task 3). Опционален — панель
    /// не крашится, если её показали до готовности AgentAppDelegate.
    var ipcClient: IPCClient?
    /// item_id финализированной встречи (может быть nil при отчёте без id) — владелец
    /// панели решает, как открыть/показать отчёт (главный или standalone путь).
    var onFinished: ((String?) -> Void)?
    /// One-shot гард финализации: SSE meeting.finished и IPC-ответ meeting_stop
    /// оба несут item_id — без гарда владелец открыл бы ДВА окна отчёта.
    /// Взводится заново при входе в новую live-сессию (setUIState).
    private var finishedDelivered = false
    /// Opaque generation из meeting_start/live-state; UUID на клиенте запрещён.
    private var generationToken: String?
    /// Token последнего one-shot finished нужен владельцу как fence для
    /// асинхронной загрузки отчёта после очистки live-route.
    private(set) var lastDeliveredGenerationToken: String?
    /// Fence от позднего ответа stop после SSE-finished или нового действия.
    private var activeStopRequestID: UUID?

    private func deliverFinished(_ itemID: String?) {
        guard !finishedDelivered else { return }
        finishedDelivered = true
        activeStopRequestID = nil
        lastDeliveredGenerationToken = generationToken
        generationToken = nil
        invalidatePollRequests()
        setUIState(.idle)
        onFinished?(itemID)
    }

    private let restBaseURL = "http://127.0.0.1:5005"
    private var sseTask: URLSessionDataTask?
    private var sseDelegate: SSESessionDelegate?
    private var sseSession: URLSession?
    /// Отсекает callbacks уже отменённого SSE-соединения после старта нового.
    private var sseStreamEpoch: UInt64 = 0
    private var pendingSSEEventType: String?
    private var lastSSEActivity: TimeInterval = 0
    private var pollTimer: Timer?
    /// Last-write-wins fence для конкурирующих poll-ответов.
    private var pollRequestSequence: UInt64 = 0
    private var silenceTimer: Timer?
    private(set) var pollFallbackActive = false
    private var transientErrorActive = false
    private var transientErrorTimer: Timer?

    /// SSE-фильтр — ровно ПЯТЬ meeting.*-событий backend'а (C2a/C2b контракт).
    private static let meetingEventTypes: Set<String> = [
        "meeting.transcript_appended", "meeting.items_updated",
        "meeting.speakers_updated", "meeting.finalizing", "meeting.finished",
    ]

    // MARK: - Test hooks (паттерн ConversationStatusOverlay)

    var _testPanelLevel: NSWindow.Level { panel.level }
    var _testPanelIsDraggable: Bool { panel.isMovableByWindowBackground }
    var _testUIState: UIState { uiState }
    var _testSpeakerChipCount: Int { speakersRow.arrangedSubviews.count }
    var _testSpeakerChipTitles: [String] {
        speakersRow.arrangedSubviews.compactMap { ($0 as? SpeakerChipView)?.testTitle }
    }
    var _testItemRowCount: Int { itemsStack.arrangedSubviews.count }
    var _testTranscriptTailText: String { transcriptTailLabel.stringValue }
    var _testDegradedBadgeVisible: Bool { !degradedBadge.isHidden }
    var _testPanelStyleMask: NSWindow.StyleMask { panel.styleMask }
    var _testTitlebarAppearsTransparent: Bool { panel.titlebarAppearsTransparent }
    var _testTitleVisibility: NSWindow.TitleVisibility { panel.titleVisibility }
    var _testIsReleasedWhenClosed: Bool { panel.isReleasedWhenClosed }
    var _testPanelDelegateIsController: Bool { panel.delegate === self }
    var _testHeaderTimerActive: Bool { timerTick != nil }
    var _testGenerationToken: String? { generationToken }
    var _testStopButtonEnabled: Bool { stopButton.isEnabled }
    var _testStopButtonTitle: String { stopButton.title }
    var _testStatusText: String { statusLabel.stringValue }
    var _testRecordIndicatorHidden: Bool { recordIndicator.isHidden }
    var hasUnresolvedMeetingStop: Bool {
        uiState == .finalizing || uiState == .recoveryPending
    }
    func _testEnterStopRecovery() {
        enterMeetingStopRecovery("Тестовое восстановление")
    }
    func _testSimulateWindowWillClose() {
        windowWillClose(Notification(name: NSWindow.willCloseNotification, object: panel))
    }
    var _testPollFallbackActive: Bool { pollFallbackActive }

    /// Прямой вызов SSE-парсера строки — без реального сетевого стрима.
    func _testHandleSSELine(_ line: String) {
        handleSSELine(line, streamEpoch: sseStreamEpoch)
    }

    @discardableResult
    func _testBeginSSEStreamEpoch() -> UInt64 {
        beginSSEStreamEpoch()
    }

    func _testHandleSSELine(_ line: String, streamEpoch: UInt64) {
        handleSSELine(line, streamEpoch: streamEpoch)
    }

    @discardableResult
    func _testBeginPollRequest() -> UInt64 {
        beginPollRequest()
    }

    func _testHandlePollState(
        _ state: [String: Any],
        requestSequence: UInt64
    ) {
        handlePollState(state, requestSequence: requestSequence)
    }

    /// Сдвигает `lastSSEActivity` в прошлое и дёргает watchdog-тик напрямую —
    /// БЕЗ реального ожидания (тест не крутит RunLoop 15+ секунд).
    func _testSimulateSSESilence(seconds: TimeInterval) {
        lastSSEActivity = Date().timeIntervalSince1970 - seconds
        checkSilenceWatchdog()
    }

    // MARK: - Init

    override init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 520),
            styleMask: [.nonactivatingPanel, .hudWindow, .utilityWindow],
            backing: .buffered, defer: false)
        super.init()
        setupPanel()
        // Ревью №1: панель закрываема крестиком и переиспользуема —
        // isReleasedWhenClosed=false обязателен, иначе повторный show()
        // после закрытия обращается к деаллоцированному окну (крэш).
        panel.styleMask.insert(.closable)
        // C3b Fable-ревью (2026-07-19, унаследованный баг): `.closable` БЕЗ
        // `.titled` не рендерит НИКАКОЙ видимый крестик закрытия (AX на живой
        // QuickCapturePanelController подтвердил 0 кнопок AXCloseButton, тот
        // же panel-boilerplate портирован сюда 1-в-1). `.titled` даёт реальную
        // нативную кнопку; titlebarAppearsTransparent + titleVisibility=.hidden
        // убирают саму полосу тайтлбара визуально (безрамочный HUD).
        panel.styleMask.insert(.titled)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        buildLayout()
        setUIState(.idle)
    }

    // MARK: - Public API

    /// Показывает панель на сохранённой (или дефолтной топ-правой) позиции.
    /// nonactivatingPanel — НЕ активирует приложение, фокус остаётся у текущего.
    func show() {
        restorePosition()
        panel.orderFront(nil)
    }

    func hide() {
        stopUpdates()
        panel.orderOut(nil)
    }

    /// Ревью №1: закрытие панели крестиком глушит обновления и таймеры;
    /// сессия backend'а ПРОДОЛЖАЕТСЯ (спека §3) — панель переоткрывается
    /// из меню с полным состоянием.
    func windowWillClose(_ notification: Notification) {
        stopUpdates()
    }

    /// Разовый off-main poll (get_meeting_live_state → render), затем SSE+watchdog.
    /// Владелец зовёт после show(); повторный show() → снова startUpdates().
    func startUpdates() {
        lastSSEActivity = Date().timeIntervalSince1970
        pollOnce()
        startSSE()
        armSilenceWatchdog()
    }

    /// Снимает SSE-стрим и все таймеры. Сессию backend'а НЕ трогает — вызывается
    /// из hide(), панель просто перестаёт тянуть данные, пока скрыта.
    func stopUpdates() {
        stopSSE()
        invalidatePollRequests()
        pollTimer?.invalidate(); pollTimer = nil
        silenceTimer?.invalidate(); silenceTimer = nil
        deactivatePollFallback()
        stopTimer()  // ревью №4: header-таймер не должен тикать за закрытой панелью
    }

    /// Единственная точка входа данных: полный снапшот get_meeting_live_state
    /// ИЛИ склеенный из SSE-событий (Task 2). Чистая функция состояния → UI.
    func render(state: [String: Any]) {
        if uiState == .finalizing || uiState == .recoveryPending {
            return  // sticky до terminal finished/reset
        }
        if let token = state["generation_token"] as? String, !token.isEmpty {
            adoptGenerationToken(token)
        }
        if (state["privacy_mode_active"] as? Bool) == true { setUIState(.privacy); return }
        guard (state["active"] as? Bool) == true else { setUIState(.idle); return }
        if MeetingRecoveryReply.isStartRecoveryPending(state) {
            // active остаётся true ради кнопки остановки, но транскрипт не идёт:
            // ни индикатора записи, ни таймера, ни содержимого. startedAt храним —
            // isMeetingLive обязан и дальше удерживать backend от перезапуска.
            startedAt = Self.doubleValue(state["started_at"]) ?? startedAt
            clearMeetingContent()
            setUIState(.startRecovery)
            return
        }
        setUIState(.live)
        startedAt = state["started_at"] as? TimeInterval ?? Self.doubleValue(state["started_at"])
        renderSpeakers(state["speakers"] as? [[String: Any]] ?? [])
        renderItems(items: state["items"] as? [[String: Any]] ?? [],
                    decisions: state["decisions"] as? [String] ?? [],
                    questions: state["questions"] as? [String] ?? [])
        transcriptTailLabel.stringValue = state["transcript_tail"] as? String ?? ""
        let degraded = state["degraded"] as? [String: Any] ?? [:]
        let isDegraded = ((degraded["llm"] as? Bool ?? false) || (degraded["diarization"] as? Bool ?? false))
        degradedBadge.isHidden = !isDegraded
        degradedBadgeContainer.isHidden = !isDegraded
    }

    func enterFinalizing() { setUIState(.finalizing) }
    func resetToIdle() {
        activeStopRequestID = nil
        generationToken = nil
        invalidatePollRequests()
        setUIState(.idle)
    }

    /// Асинхронный отчёт старой сессии не вправе сбрасывать уже принятую G2.
    func isFinishedCompletionCurrent(
        expectedGenerationToken: String?
    ) -> Bool {
        generationToken == nil || generationToken == expectedGenerationToken
    }

    @discardableResult
    func resetToIdleAfterFinished(
        expectedGenerationToken: String?
    ) -> Bool {
        guard isFinishedCompletionCurrent(
            expectedGenerationToken: expectedGenerationToken
        ) else {
            return false
        }
        resetToIdle()
        return true
    }

    /// Принять opaque-token непосредственно из meeting_start до первого poll.
    func acceptGenerationToken(_ token: String?) {
        guard let token, !token.isEmpty else { return }
        guard !hasUnresolvedMeetingStop else { return }
        adoptGenerationToken(token)
    }

    /// Возвращает только факт принятия opaque-token текущей панелью. Нужен
    /// Hotkey reconciliation, чтобы снять pending promote лишь когда callback
    /// meeting_start уже доказанно дошёл до того же G1.
    func hasAcceptedGenerationToken(_ expectedToken: String) -> Bool {
        generationToken == expectedToken
    }

    private func adoptGenerationToken(_ token: String) {
        guard generationToken != token else { return }
        generationToken = token
        finishedDelivered = false
        // До появления token SSE уже мог принять lifecycle старой сессии.
        // Новый transport epoch отбрасывает его отложенные callbacks.
        if sseTask != nil {
            startSSE()
        }
    }

    /// meeting_stop через единый async coordinator. Каждый ручной recovery тап
    /// получает новый bounded budget, но предъявляет тот же generation_token.
    func requestStop() {
        guard activeStopRequestID == nil else { return }
        enterFinalizing()
        guard let client = ipcClient else {
            enterMeetingStopRecovery(
                "Нет соединения с backend'ом — повторите остановку"
            )
            return
        }
        let requestID = UUID()
        activeStopRequestID = requestID
        let stopToken = generationToken
        Task { @MainActor [weak self] in
            await self?.performMeetingStop(
                client: client,
                requestID: requestID,
                generationToken: stopToken
            )
        }
    }

    private func performMeetingStop(
        client: IPCClient,
        requestID: UUID,
        generationToken: String?
    ) async {
        var params: [String: Any] = [:]
        if let generationToken, !generationToken.isEmpty {
            params["generation_token"] = generationToken
        }
        let request = RecordingStopRequest(
            method: "meeting_stop",
            params: params,
            timeoutSec: 120
        )
        let outcome = await RecordingStopCoordinator.execute(
            request: request,
            operation: { repeatedRequest in
                try await client.callAsync(
                    method: repeatedRequest.method,
                    params: repeatedRequest.params,
                    timeoutSec: repeatedRequest.timeoutSec
                )
            }
        )

        guard activeStopRequestID == requestID else {
            return  // SSE/new state уже терминализировали этот запрос
        }
        activeStopRequestID = nil

        switch outcome.decision {
        case .surfaceAsIs where outcome.hasTerminalResponse:
            applyTerminalStopResult(outcome.result)
        case .recoveryPending:
            enterMeetingStopRecovery(
                "Аудио ещё восстанавливается — повторите остановку"
            )
        case .finalizationSlow:
            enterMeetingStopRecovery(
                "Финализация затянулась — результат появится в истории"
            )
        case .giveUpRescuePending:
            enterMeetingStopRecovery(
                "Остановка не подтверждена; запись восстановится при следующем запуске"
            )
        case .foreignOwner:
            self.generationToken = nil
            showTransientError(
                "Запись принадлежит другому режиму и не была остановлена"
            )
            deliverFinished(nil)
            setUIState(.idle)
        case .surfaceAsIs:
            enterMeetingStopRecovery(
                outcome.backendRefusalMessage.map {
                    "Backend отклонил остановку: \($0) — повторите действие"
                } ?? "Ответ остановки не получен — повторите действие"
            )
        case .retry, .retryRecorderStop, .pollAgain:
            enterMeetingStopRecovery(
                "Остановка не подтверждена — повторите действие"
            )
        }
    }

    /// Полученный обычный ответ meeting_stop (конверт `ok: true`).
    func applyTerminalStopResult(_ result: [String: Any]?) {
        switch MeetingRecoveryReply.stop(result) {
        case .stillPending:
            // Раньше этот отказ оставлял панель в «Финализирую…» без выхода:
            // снимок остаётся active, а sticky-состояние его не принимает.
            enterMeetingStopRecovery("Откат встречи не завершён — повторите")
        case .rolledBack:
            deliverFinished(nil)
            showTransientError("Встреча не запускалась: откат выполнен")
        case .unrelated:
            if let itemID = result?["item_id"] as? String, !itemID.isEmpty {
                deliverFinished(itemID)
            }
            // Без item_id остаёмся finalizing до SSE/poll inactive.
        }
    }

    private func enterMeetingStopRecovery(_ message: String) {
        setUIState(.recoveryPending)
        showTransientError(message)
    }

    /// Временное сообщение об ошибке в statusLabel (~5с). Не переключает uiState —
    /// переживает setUIState()/render()/resetToIdle(), пока не истечёт свой таймер
    /// (иначе resetToIdle(), вызванный сразу следом на ошибочных путях, немедленно
    /// стёр бы текст ошибки штатным «Встреча не идёт»).
    func showTransientError(_ text: String) {
        transientErrorTimer?.invalidate()
        transientErrorActive = true
        statusLabel.stringValue = text
        statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        statusIcon.contentTintColor = KrabEarTheme.Colors.error
        statusIcon.isHidden = false
        statusSpinner.stopAnimation(nil)
        statusSpinner.isHidden = true
        statusContainer.isHidden = false
        transientErrorTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.transientErrorActive = false
                self.applyStatusText(for: self.uiState)
            }
        }
    }

    // MARK: - Render helpers (чистые — без IPC/сети)

    private func renderSpeakers(_ speakers: [[String: Any]]) {
        speakersRow.arrangedSubviews.forEach { speakersRow.removeArrangedSubview($0); $0.removeFromSuperview() }
        let now = Date().timeIntervalSince1970
        for (index, speaker) in speakers.enumerated() {
            let label = speaker["label"] as? String ?? "?"
            let talkSec = Self.doubleValue(speaker["talk_sec"]) ?? 0
            let lastActive = Self.doubleValue(speaker["last_active_ts"]) ?? now
            let staleSec = max(0, now - lastActive)
            
            let fullTitle = Self.speakerChipTitle(label: label, talkSec: talkSec, staleSec: staleSec)
            
            let totalTalk = max(0, Int(talkSec))
            let mins = totalTalk / 60
            let secs = totalTalk % 60
            let talkStr = mins > 0 ? "\(mins)м \(secs)с" : "\(secs)с"
            
            let totalStale = max(0, Int(staleSec))
            let staleStr = totalStale < 60 ? "\(totalStale)с назад" : "\(totalStale / 60)мин назад"
            
            let isActive = staleSec < 5.0
            let chip = SpeakerChipView(testTitle: fullTitle, labelStr: label, talkStr: talkStr, staleStr: staleStr, isActive: isActive, colorIndex: index)
            speakersRow.addArrangedSubview(chip)
        }
    }

    private func renderItems(items: [[String: Any]], decisions: [String], questions: [String]) {
        itemsStack.arrangedSubviews.forEach { itemsStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for item in items {
            addItemRow(prefix: "→", text: item["text"] as? String ?? "")
        }
        for decision in decisions {
            addItemRow(prefix: "✓", text: decision)
        }
        for question in questions {
            addItemRow(prefix: "?", text: question)
        }
    }

    private func clearMeetingContent() {
        renderSpeakers([])
        renderItems(items: [], decisions: [], questions: [])
        transcriptTailLabel.stringValue = ""
        headerTimerLabel.stringValue = "00:00"
        degradedBadge.isHidden = true
        degradedBadgeContainer.isHidden = true
    }

    private func addItemRow(prefix: String, text: String) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = KrabEarTheme.Metrics.tight
        row.alignment = .top
        
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        
        let symbolName: String
        let tint: NSColor
        if prefix == "→" {
            symbolName = "arrow.right"
            tint = KrabEarTheme.Colors.accent
        } else if prefix == "✓" {
            symbolName = "checkmark"
            tint = KrabEarTheme.Colors.success
        } else {
            symbolName = "questionmark"
            tint = KrabEarTheme.Colors.warning
        }
        
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        iconView.image = image
        iconView.contentTintColor = tint
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = KrabEarTheme.Typography.body
        label.textColor = KrabEarTheme.Colors.textPrimary
        label.isBordered = false
        label.drawsBackground = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        
        row.addArrangedSubview(iconView)
        row.addArrangedSubview(label)
        
        itemsStack.addArrangedSubview(row)
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        return nil
    }

    /// Заголовок чипа спикера: «label» · Xм Yс наговорено · возраст последней активности.
    /// nonisolated static — чистая функция, тестируема без instance.
    nonisolated static func speakerChipTitle(label: String, talkSec: Double, staleSec: Double) -> String {
        let totalTalk = max(0, Int(talkSec))
        let mins = totalTalk / 60
        let secs = totalTalk % 60
        let talkStr = mins > 0 ? "\(mins)м \(secs)с" : "\(secs)с"

        let totalStale = max(0, Int(staleSec))
        let staleStr = totalStale < 60 ? "\(totalStale)с назад" : "\(totalStale / 60)мин назад"

        return "«\(label)» · \(talkStr) · \(staleStr)"
    }

    // MARK: - UI state machine

    private func setUIState(_ newState: UIState) {
        if newState == .idle || newState == .privacy {
            activeStopRequestID = nil
            generationToken = nil
        }
        if (newState == .live || newState == .startRecovery)
            && uiState != .live
            && uiState != .startRecovery
            && uiState != .finalizing
            && uiState != .recoveryPending {
            finishedDelivered = false  // новая сессия — гард финализации заново
        }
        uiState = newState
        let contentVisible = (
            newState == .live
            || newState == .finalizing
            || newState == .recoveryPending
        )
        speakersRow.isHidden = !contentVisible
        itemsStack.isHidden = !contentVisible
        transcriptContainer.isHidden = !contentVisible
        headerTimerLabel.isHidden = !contentVisible
        recordIndicator.isHidden = !contentVisible
        if newState == .live {
            recordIndicator.startPulsing()
        } else {
            recordIndicator.stopPulsing()
        }

        // Активная transient-ошибка (showTransientError) переживает переключение
        // состояния — её собственный таймер решает, когда вернуть штатный текст.
        if !transientErrorActive {
            applyStatusText(for: newState)
        }
        stopButton.isEnabled = (
            newState == .live
            || newState == .startRecovery
            || newState == .recoveryPending
        )
        switch newState {
        case .recoveryPending:
            stopButton.title = "Повторить остановку"
        case .startRecovery:
            stopButton.title = "Завершить восстановление"
        case .idle, .live, .finalizing, .privacy:
            stopButton.title = "Завершить встречу"
        }

        if newState == .live {
            startTimer()
        } else {
            stopTimer()
        }
    }

    private func applyStatusText(for state: UIState) {
        statusSpinner.stopAnimation(nil)
        statusIcon.isHidden = false
        statusSpinner.isHidden = true
        statusIcon.contentTintColor = KrabEarTheme.Colors.textSecondary
        
        switch state {
        case .idle:
            statusLabel.stringValue = "Встреча не идёт"
            statusIcon.image = NSImage(systemSymbolName: "mic.slash", accessibilityDescription: nil)
            statusContainer.isHidden = false
        case .privacy:
            statusLabel.stringValue = "Privacy-режим"
            statusIcon.image = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: nil)
            statusContainer.isHidden = false
        case .finalizing:
            statusLabel.stringValue = "Финализирую…"
            statusIcon.isHidden = true
            statusSpinner.isHidden = false
            statusSpinner.startAnimation(nil)
            statusContainer.isHidden = false
        case .recoveryPending:
            statusLabel.stringValue = "Нужно повторить остановку"
            statusIcon.image = NSImage(
                systemSymbolName: "arrow.clockwise.circle",
                accessibilityDescription: nil
            )
            statusContainer.isHidden = false
        case .startRecovery:
            statusLabel.stringValue = "Встреча не запустилась"
            statusIcon.image = NSImage(
                systemSymbolName: "exclamationmark.triangle",
                accessibilityDescription: nil
            )
            statusIcon.contentTintColor = KrabEarTheme.Colors.error
            statusContainer.isHidden = false
        case .live:
            statusContainer.isHidden = true
        }
    }

    // MARK: - Poll (get_meeting_live_state)

    private func beginPollRequest() -> UInt64 {
        pollRequestSequence &+= 1
        return pollRequestSequence
    }

    private func invalidatePollRequests() {
        pollRequestSequence &+= 1
    }

    private func pollOnce() {
        let requestSequence = beginPollRequest()
        guard let client = ipcClient else { return }
        // AGENT-3: ipcClient.call строго off-main.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                nonisolated(unsafe) let response = try client.call(
                    method: "get_meeting_live_state", params: [:])
                nonisolated(unsafe) let result = response["result"] as? [String: Any] ?? response
                DispatchQueue.main.async {
                    self?.handlePollState(
                        result,
                        requestSequence: requestSequence
                    )
                }
            } catch {
                // Poll — best-effort фоллбэк; SSE остаётся основным каналом,
                // одиночная неудача poll'а не показывается пользователю.
            }
        }
    }

    /// Ревью №2: единая обработка poll-снапшота. В .finalizing render — no-op
    /// (sticky), но inactive-снапшот означает «meeting.finished потерян» —
    /// доставляем финализацию с nil (отчёт без item_id не построить; запись
    /// доступна в истории), выводя панель из вечного «Финализирую…».
    private func handlePollState(_ state: [String: Any]) {
        if (
            uiState == .finalizing
            || uiState == .recoveryPending
        ) && (state["active"] as? Bool) != true {
            deliverFinished(state["item_id"] as? String)  // почти всегда nil
            return
        }
        render(state: state)
    }

    private func handlePollState(
        _ state: [String: Any],
        requestSequence: UInt64
    ) {
        guard requestSequence == pollRequestSequence else { return }
        handlePollState(state)
    }

    func _testHandlePollState(_ state: [String: Any]) { handlePollState(state) }

    /// Немедленный внеплановый poll (владелец зовёт после успешного meeting_start —
    /// иначе панель, открытая до старта сессии, ждала бы 15с watchdog'а в idle).
    func pollNow() { pollOnce() }

    // MARK: - SSE (общий SSESessionDelegate, паттерн LiveSubtitlesOverlay)

    private func beginSSEStreamEpoch() -> UInt64 {
        sseStreamEpoch &+= 1
        pendingSSEEventType = nil
        return sseStreamEpoch
    }

    private func startSSE() {
        stopSSE()
        let streamEpoch = beginSSEStreamEpoch()
        let filter = Self.meetingEventTypes.sorted().joined(separator: ",")
        // sorted() — детерминированный URL для тестов/логов; backend принимает
        // comma-list в любом порядке (rest_server.py:1649).
        guard let url = URL(string: "\(restBaseURL)/v1/events?filter=\(filter)") else { return }
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        RestAuth.apply(to: &request)
        let delegate = SSESessionDelegate { [weak self] line in
            Task { @MainActor [weak self] in
                self?.handleSSELine(line, streamEpoch: streamEpoch)
            }
        }
        let session = URLSession(
            configuration: .default,
            delegate: delegate,
            delegateQueue: nil
        )
        sseDelegate = delegate
        sseSession = session
        let task = session.dataTask(with: request)
        sseTask = task
        task.resume()
    }

    private func stopSSE() {
        _ = beginSSEStreamEpoch()
        sseTask?.cancel()
        sseTask = nil
        sseSession?.invalidateAndCancel()
        sseSession = nil
        sseDelegate = nil
    }

    /// Паттерн LiveSubtitlesOverlay.handleSSELine: `event: ` трекает тип, `data: `
    /// диспатчит по нему. lastSSEActivity обновляется на КАЖДОЙ строке (в т.ч.
    /// строках-разделителях) — это единственный сигнал watchdog'а о живом стриме.
    private func handleSSELine(_ line: String, streamEpoch: UInt64) {
        guard streamEpoch == sseStreamEpoch else { return }
        lastSSEActivity = Date().timeIntervalSince1970
        if pollFallbackActive { deactivatePollFallback() }

        if line.hasPrefix("event: ") {
            pendingSSEEventType = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data: ") {
            let type = pendingSSEEventType
            pendingSSEEventType = nil
            guard let type, Self.meetingEventTypes.contains(type) else { return }
            dispatchSSEEvent(type: type, json: String(line.dropFirst(6)))
        } else if line.isEmpty {
            pendingSSEEventType = nil
        }
    }

    private func dispatchSSEEvent(type: String, json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        // Конверт {type, data: {...}} ИЛИ плоский {...} — как parseSSEData в LiveSubs.
        let eventData = obj["data"] as? [String: Any] ?? obj
        switch type {
        case "meeting.transcript_appended":
            guard eventMatchesGeneration(eventData) else { return }
            appendTranscriptChunk(eventData["chunk_text"] as? String ?? "")
        case "meeting.items_updated":
            guard eventMatchesGeneration(eventData) else { return }
            renderItems(items: eventData["items"] as? [[String: Any]] ?? [],
                        decisions: eventData["decisions"] as? [String] ?? [],
                        questions: eventData["questions"] as? [String] ?? [])
        case "meeting.speakers_updated":
            guard eventMatchesGeneration(eventData) else { return }
            renderSpeakers(eventData["speakers"] as? [[String: Any]] ?? [])
        case "meeting.finalizing":
            guard eventMatchesGeneration(eventData) else { return }
            enterFinalizing()
        case "meeting.finished":
            guard eventMatchesGeneration(eventData) else { return }
            deliverFinished(eventData["item_id"] as? String)
        default:
            break  // недостижимо — фильтр handleSSELine уже отсёк чужие типы
        }
    }

    /// R2 backend прикладывает opaque-token к terminal lifecycle events.
    /// Отсутствие поля оставляет совместимость со старым backend; смена
    /// transport epoch при новом token закрывает его накопленные callbacks.
    private func eventMatchesGeneration(
        _ eventData: [String: Any]
    ) -> Bool {
        if let eventToken = eventData["generation_token"] as? String,
           !eventToken.isEmpty {
            guard let generationToken else { return false }
            return eventToken == generationToken
        }
        // Legacy backend не выдаёт token ни start/live-state, ни SSE. Если
        // локальный R2 token уже известен, tokenless event недостоверен.
        return generationToken == nil
    }

    /// Хвост транскрипта копится инкрементально по SSE-чанкам; обрезаем спереди,
    /// чтобы label не рос неограниченно на длинной встрече.
    private func appendTranscriptChunk(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        transcriptTailLabel.stringValue += chunk + " "
        let maxLen = 600
        if transcriptTailLabel.stringValue.count > maxLen {
            transcriptTailLabel.stringValue = String(transcriptTailLabel.stringValue.suffix(maxLen))
        }
    }

    // MARK: - Silence watchdog + poll-фоллбэк

    private func armSilenceWatchdog() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSilenceWatchdog() }
        }
    }

    /// Тикает каждые 5с (или напрямую из _testSimulateSSESilence). SSE молчит >15с
    /// при активной сессии → включаем poll-фоллбэк и пересоздаём SSE-стрим.
    private func checkSilenceWatchdog() {
        // Ревью №2 + живой смок 16-07: watchdog работает в ЛЮБОМ состоянии,
        // пока обновления запущены. .finalizing — потерянный meeting.finished
        // вешал «Финализирую…» навечно; .idle — панель, открытая до завершения
        // meeting_start, залипала в «Встреча не идёт» при живой сессии.
        let now = Date().timeIntervalSince1970
        if now - lastSSEActivity > 15 {
            activatePollFallback()
        }
    }

    private func activatePollFallback() {
        guard !pollFallbackActive else { return }
        pollFallbackActive = true
        stopSSE()
        startSSE()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollOnce() }
        }
    }

    /// Любая живая SSE-строка (см. handleSSELine) снимает фоллбэк.
    private func deactivatePollFallback() {
        guard pollFallbackActive else { return }
        pollFallbackActive = false
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Header-таймер (mm:ss от started_at, только в .live)

    private func startTimer() {
        stopTimer()
        updateTimer()
        timerTick = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateTimer() }
        }
    }

    private func stopTimer() {
        timerTick?.invalidate()
        timerTick = nil
    }

    private func updateTimer() {
        guard uiState == .live, let startedAt else { return }
        let elapsed = max(0, Int(Date().timeIntervalSince1970 - startedAt))
        headerTimerLabel.stringValue = String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
    }

    // MARK: - Panel setup (паттерн ConversationStatusOverlay)

    private func setupPanel() {
        panel.styleMask.insert(.resizable)
        panel.minSize = NSSize(width: 300, height: 360)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isOpaque = false
        panel.alphaValue = 0.97
    }

    private func buildLayout() {
        headerTimerLabel.font = KrabEarTheme.Typography.display.tabular()
        headerTimerLabel.textColor = KrabEarTheme.Colors.textPrimary
        headerTimerLabel.isBordered = false
        headerTimerLabel.drawsBackground = false

        degradedBadge.font = KrabEarTheme.Typography.captionMedium
        degradedBadge.textColor = KrabEarTheme.Colors.warning
        degradedBadge.isBordered = false
        degradedBadge.drawsBackground = false

        degradedBadgeContainer.orientation = .horizontal
        degradedBadgeContainer.wantsLayer = true
        degradedBadgeContainer.layer?.cornerRadius = 4
        degradedBadgeContainer.layer?.backgroundColor = KrabEarTheme.Colors.warning.withAlphaComponent(0.15).cgColor
        degradedBadgeContainer.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        degradedBadgeContainer.addArrangedSubview(degradedBadge)
        degradedBadgeContainer.isHidden = true

        let headerRow = NSStackView(views: [recordIndicator, headerTimerLabel, degradedBadgeContainer, NSView()])
        headerRow.orientation = .horizontal
        headerRow.spacing = KrabEarTheme.Metrics.standard
        headerRow.alignment = .centerY

        speakersRow.orientation = .horizontal
        speakersRow.spacing = KrabEarTheme.Metrics.standard
        speakersRow.alignment = .centerY

        itemsStack.orientation = .vertical
        itemsStack.spacing = KrabEarTheme.Metrics.itemSpacing
        itemsStack.alignment = .leading
        itemsStack.translatesAutoresizingMaskIntoConstraints = false

        let itemsScroll = NSScrollView()
        itemsScroll.hasVerticalScroller = true
        itemsScroll.drawsBackground = false
        itemsScroll.documentView = itemsStack
        itemsScroll.translatesAutoresizingMaskIntoConstraints = false
        itemsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        transcriptTailLabel.font = KrabEarTheme.Typography.caption
        transcriptTailLabel.textColor = KrabEarTheme.Colors.textSecondary
        transcriptTailLabel.isBordered = false
        transcriptTailLabel.drawsBackground = false
        transcriptTailLabel.maximumNumberOfLines = 3

        transcriptContainer.wantsLayer = true
        transcriptContainer.layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
        transcriptContainer.layer?.backgroundColor = KrabEarTheme.Colors.cardBackground.cgColor
        transcriptContainer.layer?.borderColor = KrabEarTheme.Colors.border.cgColor
        transcriptContainer.layer?.borderWidth = 1.0
        
        transcriptContainer.addSubview(transcriptTailLabel)
        transcriptTailLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            transcriptTailLabel.topAnchor.constraint(equalTo: transcriptContainer.topAnchor, constant: KrabEarTheme.Metrics.standard),
            transcriptTailLabel.bottomAnchor.constraint(equalTo: transcriptContainer.bottomAnchor, constant: -KrabEarTheme.Metrics.standard),
            transcriptTailLabel.leadingAnchor.constraint(equalTo: transcriptContainer.leadingAnchor, constant: KrabEarTheme.Metrics.standard),
            transcriptTailLabel.trailingAnchor.constraint(equalTo: transcriptContainer.trailingAnchor, constant: -KrabEarTheme.Metrics.standard),
        ])

        statusContainer.orientation = .vertical
        statusContainer.alignment = .centerX
        statusContainer.spacing = KrabEarTheme.Metrics.standard
        statusContainer.wantsLayer = true
        statusContainer.layer?.backgroundColor = KrabEarTheme.Colors.cardBackground.cgColor
        statusContainer.layer?.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        statusContainer.edgeInsets = NSEdgeInsets(top: 24, left: 32, bottom: 24, right: 32)
        
        statusSpinner.style = .spinning
        statusSpinner.controlSize = .small
        statusSpinner.isDisplayedWhenStopped = false
        
        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        statusIcon.contentTintColor = KrabEarTheme.Colors.textSecondary
        
        statusLabel.font = KrabEarTheme.Typography.body
        statusLabel.textColor = KrabEarTheme.Colors.textSecondary
        statusLabel.isBordered = false
        statusLabel.drawsBackground = false
        
        statusContainer.addArrangedSubview(statusIcon)
        statusContainer.addArrangedSubview(statusSpinner)
        statusContainer.addArrangedSubview(statusLabel)

        stopButton.target = self
        stopButton.action = #selector(onStopTapped)

        let contentStack = NSStackView(views: [
            headerRow, speakersRow, itemsScroll, transcriptContainer, stopButton,
        ])
        contentStack.orientation = .vertical
        contentStack.spacing = KrabEarTheme.Metrics.comfortable
        contentStack.alignment = .leading
        contentStack.edgeInsets = NSEdgeInsets(
            top: KrabEarTheme.Metrics.spacious,
            left: KrabEarTheme.Metrics.spacious,
            bottom: KrabEarTheme.Metrics.spacious,
            right: KrabEarTheme.Metrics.spacious
        )
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true

        backdrop.addSubview(contentStack)
        backdrop.addSubview(statusContainer)
        
        statusContainer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: backdrop.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            contentStack.bottomAnchor.constraint(lessThanOrEqualTo: backdrop.bottomAnchor),
            itemsScroll.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -(KrabEarTheme.Metrics.spacious * 2)),
            itemsStack.widthAnchor.constraint(equalTo: itemsScroll.widthAnchor),
            transcriptContainer.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -(KrabEarTheme.Metrics.spacious * 2)),
            statusContainer.centerXAnchor.constraint(equalTo: backdrop.centerXAnchor),
            statusContainer.centerYAnchor.constraint(equalTo: backdrop.centerYAnchor)
        ])

        backdrop.frame = panel.contentView!.bounds
        backdrop.autoresizingMask = [.width, .height]
        panel.contentView = backdrop

        let drag = NSPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        backdrop.addGestureRecognizer(drag)
    }

    @objc private func onStopTapped() {
        requestStop()
    }

    // MARK: - Position persistence (паттерн ConversationStatusOverlay/LiveSubtitlesOverlay)

    private func placeTopRight() {
        guard let screen = OverlayScreen.current() else { return }
        let vf = screen.visibleFrame
        let size = panel.frame.size
        let x = vf.maxX - size.width - 24
        let y = vf.maxY - size.height - 24
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    /// Валидна ли candidate-позиция — хотя бы 80% площади пересекается с visibleFrame
    /// какого-нибудь ТЕКУЩЕГО экрана. Портировано из ConversationStatusOverlay
    /// (изначально — RealtimeOverlayController.restoreSavedPosition(), M2): без этой
    /// проверки отключение второго монитора навсегда прячет панель за экраном.
    private func isOnScreen(_ candidate: NSRect) -> Bool {
        let totalArea = candidate.width * candidate.height
        guard totalArea > 0 else { return false }
        return NSScreen.screens.contains { screen in
            let intersection = candidate.intersection(screen.visibleFrame)
            let coveredArea = intersection.width * intersection.height
            return coveredArea / totalArea >= 0.80
        }
    }

    private func restorePosition() {
        if let saved = UserDefaults.standard.string(forKey: positionKey),
           let data = saved.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: CGFloat],
           let x = dict["x"], let y = dict["y"] {
            let size = panel.frame.size
            let candidate = NSRect(x: x, y: y, width: size.width, height: size.height)
            if isOnScreen(candidate) {
                panel.setFrame(candidate, display: false)
                return
            }
        }
        // Нет сохранённой позиции ИЛИ она вне видимых экранов (guard выше) — дефолт.
        placeTopRight()
    }

    private func savePosition() {
        let origin = panel.frame.origin
        let dict: [String: CGFloat] = ["x": origin.x, "y": origin.y]
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let str = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(str, forKey: positionKey)
        }
    }

    @objc private func handleDrag(_ gr: NSPanGestureRecognizer) {
        if gr.state == .ended || gr.state == .changed {
            savePosition()
        }
    }
}

class SpeakerChipView: NSView {
    let testTitle: String
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView()
    
    init(testTitle: String, labelStr: String, talkStr: String, staleStr: String, isActive: Bool, colorIndex: Int) {
        self.testTitle = testTitle
        super.init(frame: .zero)
        
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1.0
        
        let colors = [
            NSColor.systemBlue, NSColor.systemPurple, NSColor.systemTeal, NSColor.systemOrange, NSColor.systemPink, NSColor.systemGreen
        ]
        let tint = colors[colorIndex % colors.count]
        
        layer?.backgroundColor = KrabEarTheme.Colors.cardBackground.cgColor
        layer?.borderColor = KrabEarTheme.Colors.border.cgColor
        
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = isActive ? tint.cgColor : NSColor.clear.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        
        let attrStr = NSMutableAttributedString()
        attrStr.append(NSAttributedString(string: labelStr, attributes: [
            .font: KrabEarTheme.Typography.captionMedium,
            .foregroundColor: KrabEarTheme.Colors.textPrimary
        ]))
        attrStr.append(NSAttributedString(string: " · \(talkStr)", attributes: [
            .font: KrabEarTheme.Typography.caption,
            .foregroundColor: KrabEarTheme.Colors.textPrimary
        ]))
        attrStr.append(NSAttributedString(string: " · \(staleStr)", attributes: [
            .font: KrabEarTheme.Typography.caption,
            .foregroundColor: KrabEarTheme.Colors.textSecondary
        ]))
        
        label.attributedStringValue = attrStr
        label.isBordered = false
        label.drawsBackground = false
        label.translatesAutoresizingMaskIntoConstraints = false
        
        let stack = NSStackView(views: [dot, label])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        
        addSubview(stack)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

class RecordingIndicator: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = KrabEarTheme.Colors.error.cgColor
        layer?.cornerRadius = 4
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 8),
            heightAnchor.constraint(equalToConstant: 8)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    
    func startPulsing() {
        layer?.removeAllAnimations()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.2
        anim.duration = KrabEarTheme.Motion.Duration.long
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = KrabEarTheme.Motion.Easing.easeInOut
        layer?.add(anim, forKey: "pulse")
    }
    func stopPulsing() {
        layer?.removeAllAnimations()
        layer?.opacity = 1.0
    }
}
