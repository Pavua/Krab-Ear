import AppKit
import XCTest
@testable import KrabEarAgent

/// PR 6g «Автозвонки», второй проход: статус провайдера и статусы истории не только цветом,
/// содержимое прижато к верху высокого окна, раскладка 640 / 860 / 1280 в двух темах.
/// Без окон на экране: невидимое окно контроллера (как SettingsGroupLayoutTests), IPC — мёртвый сокет.
/// Имя класса содержит SourceContract — PR-CI гоняет такие классы.
@MainActor
final class CallAutomationLayoutSourceContractTests: XCTestCase {

    private var quiet: QuietAlertSheetPresenter!

    override func setUp() {
        super.setUp()
        quiet = QuietTestUI.install(in: self)
    }

    private func makeController() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func visibleTexts(in view: NSView) -> [String] {
        descendants(of: view).compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.stringValue }
    }

    private func layout(_ controller: HistoryPanelController, width: CGFloat, height: CGFloat = 760,
                        dark: Bool = false) throws -> CallAutomationController {
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        controller.selectPanelTab(.callAutomation)
        let vc = try XCTUnwrap(controller.callAutomationVC)
        window.setContentSize(NSSize(width: width, height: height))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        return vc
    }

    private func outerScroll(of vc: CallAutomationController) throws -> NSScrollView {
        try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSScrollView }
            .first { $0.documentView is NSStackView }, "нет внешнего скролла раздела")
    }

    // MARK: - Статус провайдера

    private func settings(url: String, key: String) -> [String: Any] {
        ["result": ["voice_gateway_url": url, "voice_gateway_api_key": key]]
    }

    func test_providerStatus_isSaidInWords_notOnlyByColor() throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)

        vc.applyProviderStatus(settings(url: "http://127.0.0.1:8090", key: "k"), provider: "gateway")
        XCTAssertTrue(visibleTexts(in: vc.view).contains("Настроен"),
                      "зелёная точка без слова — статус только цветом")

        vc.applyProviderStatus(settings(url: "", key: ""), provider: "gateway")
        let texts = visibleTexts(in: vc.view)
        XCTAssertTrue(texts.contains("Не настроен"))
        XCTAssertFalse(texts.contains("Настроен"))

        vc.applyProviderStatus(nil, provider: "gateway")
        XCTAssertTrue(visibleTexts(in: vc.view).contains("Не удалось проверить"),
                      "без ответа нельзя оставлять прежний статус или вечное «Проверяю…»")

        // Точка декоративна: смысл несёт слово, VoiceOver не читает «статус провайдера» без значения.
        let dot = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSImageView }
            .first { $0.image?.name() == nil && $0.toolTip?.contains("Voice Gateway") == true })
        // Проверка по дереву доступности строки: у NSImageView элемент — ячейка,
        // isAccessibilityElement() самого view всегда false и ничего не доказывает.
        let row = try XCTUnwrap(dot.superview)
        let exposed = NSAccessibility.unignoredChildren(from: row.accessibilityChildren() ?? [])
        XCTAssertFalse(exposed.contains { $0 is NSImageCell }, "точка дублирует слово — скрыта от VoiceOver")
        XCTAssertTrue(exposed.contains { ($0 as? NSTextFieldCell)?.stringValue == "Не удалось проверить" }, "слово доступно VoiceOver")
    }

    // MARK: - История

    private func history(_ statuses: [String]) -> [String: Any] {
        ["result": ["sessions": statuses.enumerated().map { index, status in
            ["id": "s\(index)", "phone_number": "+34600000000", "goal_text": "цель", "status": status,
             "duration_sec": 12.0, "cost_usd": 0.0, "started_at": "2026-11-29T10:00:00"] as [String: Any]
        }]]
    }

    func test_historyStatusCell_namesTheStatus() throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        vc.applyHistoryResponse(history(["ended", "error", "ending", "weird"]))
        let table = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTableView }
            .first { $0.tableColumns.contains { $0.identifier.rawValue == "status" } })
        let column = try XCTUnwrap(table.tableColumns.firstIndex { $0.identifier.rawValue == "status" })
        let expected = ["Завершён", "Ошибка", "Завершение...", "Неизвестно"]
        for (row, word) in expected.enumerated() {
            let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true))
            let label = try XCTUnwrap(descendants(of: cell).compactMap { $0 as? NSTextField }.first)
            XCTAssertEqual(label.accessibilityLabel(), word, "строка \(row): значок без слова на слух")
            XCTAssertEqual(label.toolTip, word, "строка \(row): значок без слова для зрячего")
        }
        XCTAssertEqual(table.tableColumns[column].headerToolTip, "Статус", "«Ст.» — сокращение без расшифровки")
    }

    // MARK: - Раскладка

    /// Высокое окно: первая строка (провайдер) у верхнего края, а не прижата книзу
    /// (документ скролла был не flipped — короткое содержимое уезжало вниз).
    func test_content_isPinnedToTop_inTallWindow() throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860, height: 1600)
        let scroll = try outerScroll(of: vc)
        let stack = try XCTUnwrap(scroll.documentView as? NSStackView)
        let first = try XCTUnwrap(stack.arrangedSubviews.first { !$0.isHidden })
        let firstInScroll = first.convert(first.bounds, to: scroll)
        let scrollTopGap = scroll.isFlipped ? firstInScroll.minY : scroll.bounds.maxY - firstInScroll.maxY
        XCTAssertLessThanOrEqual(stack.fittingSize.height, scroll.bounds.height, "содержимое должно быть ниже окна")
        XCTAssertEqual(scrollTopGap, stack.edgeInsets.top, accuracy: 2,
                       "первая строка должна стоять у верха, зазор \(scrollTopGap)")
    }

    func test_layout_blocksSpanContentWidth_640_860_1280_lightAndDark() throws {
        for width: CGFloat in [640, 860, 1280] {
            for dark in [false, true] {
                let name = "autocalls_\(Int(width))_\(dark ? "dark" : "light")"
                let controller = makeController()
                let vc = try layout(controller, width: width, dark: dark)
                let stack = try XCTUnwrap(try outerScroll(of: vc).documentView as? NSStackView)
                let content = stack.frame.width - stack.edgeInsets.left - stack.edgeInsets.right
                XCTAssertEqual(controller.window?.contentView?.frame.width ?? 0, width, accuracy: 1, "\(name): окно распёрло")
                XCTAssertGreaterThan(content, 300, "\(name): контент схлопнулся")
                for child in stack.arrangedSubviews where !child.isHidden {
                    let rect = child.alignmentRect(forFrame: child.frame)
                    XCTAssertEqual(rect.width, content, accuracy: 1, "\(name): \(type(of: child)) не на ширину контента")
                    XCTAssertGreaterThanOrEqual(rect.minX, stack.edgeInsets.left - 1, "\(name): \(type(of: child)) за левым полем")
                }
            }
        }
    }

    // MARK: - «Вмешаться»: исход без sheet (K12-C)

    private func liveSession(_ status: CallSession.Status, id: String = "s-k12c") -> CallSession {
        CallSession(sessionID: id, status: status, phone: "+34900000000", goal: "",
                    startedAt: Date(), endedAt: nil, transcript: "", costUSD: 0)
    }

    private func press(_ button: NSButton) throws {
        let target = try XCTUnwrap(button.target as? NSObject)
        _ = target.perform(try XCTUnwrap(button.action), with: button)
    }

    private func noticeLabel(in vc: CallAutomationController) throws -> NSTextField {
        try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "callInterveneNotice" }, "нет строки уведомления")
    }

    private func waitShown(_ label: NSTextField) async throws {
        for _ in 0..<200 where label.isHidden {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func button(in view: NSView, titleContains part: String) throws -> NSButton {
        try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSButton }.first { $0.title.contains(part) },
                      "нет кнопки «\(part)»")
    }

    /// Исход «Вмешаться» (здесь — «Нет подтверждения» от мёртвого сокета) приходит строкой в карточке.
    /// Раньше это был window-modal sheet: до нажатия OK он перекрывал «ЭКСТРЕННО ПРЕРВАТЬ», а для линии
    /// шлюза отказ приходит на каждое нажатие и сам советует завершить звонок.
    func test_interveneOutcome_isInlineNotice_emergencyStopStaysReachable() async throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        let window = try XCTUnwrap(controller.window)
        vc.displaySession(liveSession(.talking))

        let intervene = try button(in: vc.view, titleContains: "Вмешаться")
        XCTAssertTrue(intervene.isEnabled)
        let target = try XCTUnwrap(intervene.target as? NSObject)
        _ = target.perform(try XCTUnwrap(intervene.action), with: intervene)

        let notice = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "callInterveneNotice" }, "нет строки уведомления")
        for _ in 0..<200 where notice.isHidden {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(notice.isHidden, "исход «Вмешаться» не показан")
        XCTAssertTrue(notice.stringValue.contains("Нет подтверждения"), notice.stringValue)
        XCTAssertFalse(quiet.alertTitles.contains("Нет подтверждения"), "исход снова показан sheet'ом")
        XCTAssertNil(window.attachedSheet)

        let emergency = try button(in: vc.view, titleContains: "ЭКСТРЕННО")
        XCTAssertFalse(emergency.isHidden)
        XCTAssertTrue(emergency.isEnabled)
        XCTAssertTrue(intervene.isEnabled, "после ответа кнопка «Вмешаться» снова доступна")

        vc.displaySession(liveSession(.ended))
        XCTAssertTrue(notice.isHidden, "уведомление прошлого звонка не должно висеть")
    }

    /// Сбой «Положить трубку» во время звонка: ошибка строкой, sheet не перекрывает экстренную остановку.
    func test_failedHangup_duringLiveCall_isInline_emergencyStopStaysReachable() async throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        let window = try XCTUnwrap(controller.window)
        vc.displaySession(liveSession(.talking))

        try press(try button(in: vc.view, titleContains: "Положить трубку"))
        let notice = try noticeLabel(in: vc)
        try await waitShown(notice)

        XCTAssertFalse(notice.isHidden, "ошибка завершения звонка не показана")
        XCTAssertTrue(notice.stringValue.contains("Не удалось завершить звонок"), notice.stringValue)
        XCTAssertFalse(quiet.alertTitles.contains("Ошибка автозвонка"), "ошибка снова показана sheet'ом")
        XCTAssertNil(window.attachedSheet)
        let emergency = try button(in: vc.view, titleContains: "ЭКСТРЕННО")
        XCTAssertFalse(emergency.isHidden)
        XCTAssertTrue(emergency.isEnabled)
    }

    /// Сбой экстренной остановки: звонок мог остаться живым — повтор той же кнопкой не перекрыт sheet'ом.
    func test_failedEmergencyStop_isInline_retryStaysReachable() async throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        let window = try XCTUnwrap(controller.window)
        vc.displaySession(liveSession(.talking))

        let emergency = try button(in: vc.view, titleContains: "ЭКСТРЕННО")
        try press(emergency)
        let notice = try noticeLabel(in: vc)
        try await waitShown(notice)

        XCTAssertFalse(notice.isHidden, "ошибка экстренной остановки не показана")
        XCTAssertTrue(notice.stringValue.contains("Не удалось остановить звонок"), notice.stringValue)
        XCTAssertFalse(quiet.alertTitles.contains("Ошибка автозвонка"), "ошибка снова показана sheet'ом")
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(emergency.isHidden)
        XCTAssertTrue(emergency.isEnabled, "повтор экстренной остановки должен быть доступен")
        XCTAssertTrue(vc.hasSessionTimers, "звонок мог остаться живым: опрос должен быть восстановлен")
        vc.stopSessionPollingForTesting()  // таймеры не должны пережить тест
        XCTAssertFalse(vc.hasSessionTimers)
        vc.displaySession(liveSession(.ended))
    }

    /// Ошибка завершения звонка не затирается исходом «Вмешаться» той же сессии: ни нажатием
    /// (раньше строка пряталась сразу), ни поздним ответом (info/warn заменял error).
    func test_hangupError_isNotReplacedByInterveneOutcome() async throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        vc.displaySession(liveSession(.talking))

        try press(try button(in: vc.view, titleContains: "Положить трубку"))
        let notice = try noticeLabel(in: vc)
        try await waitShown(notice)
        XCTAssertTrue(notice.stringValue.contains("Не удалось завершить звонок"), notice.stringValue)

        let intervene = try button(in: vc.view, titleContains: "Вмешаться")
        try press(intervene)
        XCTAssertFalse(notice.isHidden, "нажатие «Вмешаться» спрятало ошибку завершения")
        XCTAssertFalse(intervene.isEnabled, "запрос «Вмешаться» в полёте")
        for _ in 0..<200 where !intervene.isEnabled {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(intervene.isEnabled, "ответ «Вмешаться» не пришёл")
        XCTAssertFalse(notice.isHidden)
        XCTAssertTrue(notice.stringValue.contains("Не удалось завершить звонок"),
                      "исход «Вмешаться» затёр ошибку: \(notice.stringValue)")

        // Без ошибки на экране исход «Вмешаться» показывается как раньше.
        vc.displaySession(liveSession(.talking, id: "s-other"))
        vc.showInterveneNotice(CallInterveneNotice(outcome: .unconfirmed, takeover: true), outcome: .unconfirmed)
        XCTAssertTrue(notice.stringValue.contains("Нет подтверждения"), notice.stringValue)
        vc.displaySession(liveSession(.ended, id: "s-other"))
    }

    /// Таймаут/обрыв call_session_end — «результат неизвестен», а не «не удалось»; звонок остаётся живым.
    func test_unknownEndOutcome_saysResultUnknown_andKeepsCallLive() throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        let notice = try noticeLabel(in: vc)

        vc.displaySession(liveSession(.talking))
        vc.applyHangupOutcome(.unknown, sessionID: "s-k12c")
        XCTAssertFalse(notice.isHidden)
        XCTAssertTrue(notice.stringValue.contains("результат неизвестен"), notice.stringValue)
        XCTAssertFalse(notice.stringValue.contains("Не удалось"), notice.stringValue)
        XCTAssertFalse(try button(in: vc.view, titleContains: "Положить трубку").isHidden, "звонок помечен завершённым")

        vc.applyEmergencyStopOutcome(.unknown, sessionID: "s-k12c", statusBeforeStop: .talking)
        XCTAssertTrue(notice.stringValue.contains("результат неизвестен"), notice.stringValue)
        XCTAssertFalse(notice.stringValue.contains("Не удалось"), notice.stringValue)
        XCTAssertTrue(try button(in: vc.view, titleContains: "ЭКСТРЕННО").isEnabled)
        vc.stopSessionPollingForTesting()
        vc.displaySession(liveSession(.ended))
    }

    /// Поздний ответ «Положить трубку»/экстренной остановки по сессии A не трогает сессию B.
    func test_endOutcomeForPreviousSession_doesNotTouchCurrentSession() throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        let notice = try noticeLabel(in: vc)
        vc.displaySession(liveSession(.talking, id: "s-b"))

        vc.applyHangupOutcome(.ended, sessionID: "s-a")
        XCTAssertFalse(try button(in: vc.view, titleContains: "Положить трубку").isHidden,
                       "успех по сессии A завершил сессию B")
        vc.applyHangupOutcome(.failed("x"), sessionID: "s-a")
        XCTAssertTrue(notice.isHidden, "ошибка сессии A показана в карточке сессии B")

        let emergency = try button(in: vc.view, titleContains: "ЭКСТРЕННО")
        emergency.isEnabled = false
        vc.applyEmergencyStopOutcome(.failed("x"), sessionID: "s-a", statusBeforeStop: .talking)
        XCTAssertTrue(notice.isHidden, "ошибка остановки сессии A показана в карточке сессии B")
        XCTAssertFalse(vc.hasSessionTimers, "опрос сессии A запущен поверх сессии B")
        XCTAssertTrue(emergency.isEnabled, "экстренная остановка сессии B осталась выключенной")
        vc.applyEmergencyStopOutcome(.ended, sessionID: "s-a", statusBeforeStop: .talking)
        XCTAssertFalse(emergency.isHidden, "успех остановки сессии A завершил сессию B")
        vc.displaySession(liveSession(.ended, id: "s-b"))
    }

    /// Прямой переход с сессии A на сессию B: уведомление A не выдаётся за исход B.
    func test_callNotice_isClearedOnDirectSessionSwitch() throws {
        let controller = makeController()
        let vc = try layout(controller, width: 860)
        vc.displaySession(liveSession(.talking, id: "s-a"))
        vc.showInterveneNotice(CallInterveneNotice(outcome: .unconfirmed, takeover: true), outcome: .unconfirmed)
        let notice = try noticeLabel(in: vc)
        XCTAssertFalse(notice.isHidden)

        vc.displaySession(liveSession(.talking, id: "s-a"))
        XCTAssertFalse(notice.isHidden, "та же сессия не гасит уведомление")
        vc.displaySession(liveSession(.talking, id: "s-b"))
        XCTAssertTrue(notice.isHidden, "уведомление сессии A осталось при переходе на B")
    }
}
