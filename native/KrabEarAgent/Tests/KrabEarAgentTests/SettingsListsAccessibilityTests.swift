/*
 SettingsListsAccessibilityTests — карточка A3: доступность списков и форм настроек
 (текстовые сниппеты, Webhooks, запланированные записи, словарь STT, семантический поиск).

 Три части:
 1) чистые тексты меток VoiceOver (без AppKit-состояния);
 2) РЕАЛЬНЫЙ контроллер без показа окна и без живого IPC: IPC и тосты подменяются швами
    `SettingsListIOState` / `WebhookIOState` / `PanelRequestState`, проверяются
    `accessibilityLabel` ключевых контролов, подключение Return и отсутствие секретов в метках;
 3) возврат фокуса после перестройки списка — на окне, которое не выводится на экран.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Помощники тестов

private final class A11yLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    @discardableResult
    func mutate<Output>(_ body: (inout Value) -> Output) -> Output {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// Транспорт нужен только для инициализации контроллера: реальные вызовы карточек подменяются швами.
private struct A11yIdleProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(request: Array(payload), into: #"{"ok":true,"result":{}}"#)
        return Data((response + "\n").utf8)
    }
}

private func a11ySnippetsResponse(_ triggers: [String]) -> [String: Any] {
    let list: [[String: Any]] = triggers.map { ["trigger": $0, "expansion": "private text of \($0)"] }
    return ["ok": true, "result": ["ok": true, "snippets": list]]
}

private func a11yWebhooksResponse() -> [String: Any] {
    let list: [[String: Any]] = [
        [
            "webhook_id": "w1", "url": "https://hooks.example.com/services/SECRETPATH?token=abc123",
            "events": [String](), "has_secret": true, "deliveries": 3, "failures": 1, "last_status": 200,
        ],
        [
            "webhook_id": "w2", "url": "https://b.example.org/x",
            "events": ["recording.stopped"], "has_secret": false, "deliveries": 0, "failures": 2, "last_status": 500,
        ],
        [
            "webhook_id": "w3", "url": "https://c.example.org/x",
            "events": [String](), "has_secret": false, "deliveries": 0, "failures": 0,
        ],
    ]
    return ["ok": true, "result": ["webhooks": list]]
}

private func a11ySchedulesResponse() -> [String: Any] {
    let list: [[String: Any]] = [
        ["id": "s1", "start_time": "2030-01-01T10:00:00Z", "duration_sec": 1800, "label": "Созвон с командой", "status": "pending"],
        ["id": "s2", "start_time": "2030-01-02T10:00:00Z", "duration_sec": 600, "label": "", "status": "pending"],
    ]
    return ["ok": true, "result": ["schedules": list, "count": list.count]]
}

// MARK: - 1. Чистые тексты меток

final class SettingsListsA11yPureTests: XCTestCase {
    func test_snippetLabels_nameTheTriggerOnly() {
        XCTAssertEqual(TextSnippetA11y.deleteLabel(trigger: "моя почта"), "Удалить сниппет «моя почта»")
        XCTAssertEqual(TextSnippetA11y.triggerLabel(trigger: "моя почта"), "Триггер: моя почта")
        XCTAssertEqual(TextSnippetA11y.deleteLabel(trigger: "  "), "Удалить сниппет", "пустой триггер — без пустых кавычек")
        XCTAssertEqual(TextSnippetA11y.triggerLabel(trigger: ""), "Триггер сниппета")
    }

    func test_snippetLabel_longTriggerIsShortened() {
        let long = String(repeating: "я", count: 200)
        let label = TextSnippetA11y.deleteLabel(trigger: long)
        XCTAssertLessThan(label.count, 80, "длинный триггер не растягивает фразу VoiceOver")
        XCTAssertTrue(label.contains("…"))
    }

    func test_webhookHost_dropsPathQueryAndCredentials() {
        XCTAssertEqual(WebhookA11y.host(of: "https://hooks.example.com/services/T0/B0/SECRETPATH?token=abc"), "hooks.example.com")
        XCTAssertEqual(WebhookA11y.host(of: "https://user:pass@host.example/x"), "host.example")
        XCTAssertNil(WebhookA11y.host(of: "not a url"))
        XCTAssertNil(WebhookA11y.host(of: ""))
    }

    func test_webhookDeleteLabel_hasHostButNoSecretParts() {
        let label = WebhookA11y.deleteLabel(url: "https://hooks.example.com/services/SECRETPATH?token=abc123")
        XCTAssertEqual(label, "Удалить webhook hooks.example.com")
        XCTAssertFalse(label.contains("SECRETPATH"))
        XCTAssertFalse(label.contains("abc123"))
        XCTAssertEqual(WebhookA11y.deleteLabel(url: "not a url"), "Удалить webhook")
    }

    func test_webhookStatusLabel_saysOutcomeInWords() {
        XCTAssertEqual(WebhookA11y.statusLabel(lastStatus: 200), "Статус последней доставки: 200, успешно")
        XCTAssertEqual(WebhookA11y.statusLabel(lastStatus: 299), "Статус последней доставки: 299, успешно")
        XCTAssertEqual(WebhookA11y.statusLabel(lastStatus: 500), "Статус последней доставки: 500, ошибка")
        XCTAssertEqual(WebhookA11y.statusLabel(lastStatus: 302), "Статус последней доставки: 302, ошибка")
        XCTAssertEqual(WebhookA11y.statusLabel(lastStatus: nil), "Последняя доставка: ещё не было")
    }

    func test_schedulerCancelLabel_distinguishesRows() {
        XCTAssertEqual(
            SchedulerA11y.cancelLabel(displayTime: "1 янв. 2030 г., 10:00", label: "Созвон"),
            "Отменить запись «Созвон» на 1 янв. 2030 г., 10:00"
        )
        XCTAssertEqual(
            SchedulerA11y.cancelLabel(displayTime: "1 янв. 2030 г., 10:00", label: "  "),
            "Отменить запись на 1 янв. 2030 г., 10:00"
        )
    }

    func test_sttVocabCountLabel_isAPhraseNotMultiplicationSign() {
        let label = STTVocabA11y.countLabel(count: 3)
        XCTAssertEqual(label, "Встречается в истории: 3")
        XCTAssertFalse(label.contains("\u{00D7}"))
    }

    func test_semanticStatusSummary_usesWordsNotCheckGlyphs() {
        let ok = HistoryPanelController.semanticStatusSummary(
            enabled: true, modelLoaded: true, modelName: "bge-m3", indexed: 42, modelError: nil
        )
        XCTAssertEqual(ok, "включён: да · модель: загружена (bge-m3) · проиндексировано: 42")
        let bad = HistoryPanelController.semanticStatusSummary(
            enabled: false, modelLoaded: false, modelName: "—", indexed: 0, modelError: "нет файла"
        )
        XCTAssertTrue(bad.contains("включён: нет"))
        XCTAssertTrue(bad.contains("модель: не загружена"))
        XCTAssertTrue(bad.contains("ошибка модели: нет файла"))
        for glyph in ["\u{2713}", "\u{2717}"] {
            XCTAssertFalse(ok.contains(glyph) || bad.contains(glyph), "состояния только словами")
        }
    }
}

// MARK: - 2. Реальный контроллер без окна и без живого IPC

@MainActor
final class SettingsListsA11yControllerTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
        }
    }

    /// Контроллер без настоящего IPC и экранных эффектов (по образцу K5a/K5c): тихие швы ставятся
    /// сразу, а начальные загрузки перебиваются новыми запросами — их результат устарел по токену.
    private func makeController() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/unused", socketProvider: A11yIdleProvider())
        let controller = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        controller.settingsListIO.callOverride = { method, _ in
            guard method == "list_text_snippets" else { throw IPCError.invalidResponse }
            return a11ySnippetsResponse([])
        }
        controller.webhookIO.callOverride = { method, _ in
            guard method == "list_webhooks" else { throw IPCError.invalidResponse }
            return ["ok": true, "result": ["webhooks": [[String: Any]]()]]
        }
        controller.webhookIO.toastOverride = { _, _ in }
        controller.panelRequestState.callOverride = { method, _ in
            guard method == "list_scheduled_recordings" else { throw IPCError.invalidResponse }
            return ["ok": true, "result": ["schedules": [[String: Any]](), "count": 0]]
        }
        controller.panelRequestState.toast = { _, _ in }
        for claudeDesign in [false, true] {
            controller.fetchAndRebuildTextSnippetsList(isClaudeDesign: claudeDesign)
        }
        controller.fetchAndRebuildWebhookCard()
        controller.fetchAndRebuildSchedulerCard()
        return controller
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    /// Первый контрол с явной меткой VoiceOver.
    private func labelled(_ label: String, in root: NSView) -> NSView? {
        descendants(of: root).first { $0.accessibilityLabel() == label }
    }

    private func allLabels(in root: NSView) -> [String] {
        descendants(of: root).compactMap { $0.accessibilityLabel() }
    }

    private func buttons(in root: NSView, identifiers: [String]) -> [NSButton] {
        descendants(of: root)
            .compactMap { $0 as? NSButton }
            .filter { identifiers.contains($0.identifier?.rawValue ?? "") }
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func drain(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: Текстовые сниппеты

    func test_snippets_controlsAndRowsHaveLabels_bothVariants() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            controller.settingsListIO.callOverride = { method, _ in
                guard method == "list_text_snippets" else { throw IPCError.invalidResponse }
                return a11ySnippetsResponse(["почта", "адрес"])
            }
            let section = claudeDesign ? controller.cdBuildTextSnippetsSection() : controller.buildTextSnippetsSection()

            XCTAssertTrue(waitUntil { self.buttons(in: section, identifiers: ["почта", "адрес"]).count == 2 },
                          "список сниппетов должен построиться (claudeDesign=\(claudeDesign))")
            let labels = allLabels(in: section)
            XCTAssertTrue(labels.contains("Удалить сниппет «почта»"), "\(labels)")
            XCTAssertTrue(labels.contains("Удалить сниппет «адрес»"))
            XCTAssertTrue(labels.contains("Триггер: почта"))
            XCTAssertFalse(labels.contains { $0.contains("private text") }, "текст подстановки в метки не попадает")

            // Контролы формы: пустой заголовок чекбокса и placeholder-only поля раньше были безымянными.
            XCTAssertNotNil(labelled("Включить текстовые сниппеты", in: section) as? NSButton)
            XCTAssertNotNil(labelled("Триггер нового сниппета", in: section) as? NSTextField)
            XCTAssertNotNil(labelled("Текст нового сниппета", in: section) as? NSTextField)
            XCTAssertNotNil(labelled("Добавить сниппет", in: section) as? NSButton)
        }
    }

    func test_snippets_returnInTriggerFocusesText_returnInTextAdds() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            let calls = A11yLockedBox<[String]>([])
            controller.settingsListIO.callOverride = { method, _ in
                calls.mutate { $0.append(method) }
                switch method {
                case "list_text_snippets": return a11ySnippetsResponse([])
                case "add_text_snippet": return ["ok": true, "result": ["ok": true]]
                default: throw IPCError.invalidResponse
                }
            }
            let section = claudeDesign ? controller.cdBuildTextSnippetsSection() : controller.buildTextSnippetsSection()
            let triggerField = try XCTUnwrap(labelled("Триггер нового сниппета", in: section) as? NSTextField)
            let textField = try XCTUnwrap(labelled("Текст нового сниппета", in: section) as? NSTextField)
            XCTAssertTrue(triggerField.target === controller)
            XCTAssertTrue(textField.target === controller)
            XCTAssertEqual(triggerField.action, #selector(HistoryPanelController.onTextSnippetFieldReturn(_:)))
            XCTAssertEqual(textField.action, #selector(HistoryPanelController.onTextSnippetFieldReturn(_:)))

            triggerField.stringValue = "почта"
            textField.stringValue = "me@example.com"
            controller.onTextSnippetFieldReturn(triggerField)
            controller.settingsListIO.snippetsQueue.sync {}
            drain()
            XCTAssertFalse(calls.get().contains("add_text_snippet"), "Return в триггере только переводит фокус")

            controller.onTextSnippetFieldReturn(textField)
            XCTAssertTrue(waitUntil { calls.get().contains("add_text_snippet") },
                          "Return в поле текста добавляет сниппет (claudeDesign=\(claudeDesign))")
            XCTAssertTrue(waitUntil { triggerField.stringValue.isEmpty }, "после подтверждённого добавления поля очищены")
        }
    }

    // MARK: Webhooks

    func test_webhooks_labelsCarryContextWithoutSecrets_bothVariants() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            controller.webhookIO.callOverride = { method, _ in
                guard method == "list_webhooks" else { throw IPCError.invalidResponse }
                return a11yWebhooksResponse()
            }
            let section = claudeDesign ? controller.cdBuildWebhookManagerSection() : controller.buildWebhookManagerSection()

            XCTAssertTrue(waitUntil { self.buttons(in: section, identifiers: ["w1", "w2", "w3"]).count == 3 },
                          "список вебхуков должен построиться (claudeDesign=\(claudeDesign))")
            let labels = allLabels(in: section)
            XCTAssertTrue(labels.contains("Удалить webhook hooks.example.com"), "\(labels)")
            XCTAssertTrue(labels.contains("Удалить webhook b.example.org"))
            XCTAssertTrue(labels.contains("Удалить webhook c.example.org"))
            XCTAssertFalse(labels.contains { $0.contains("SECRETPATH") || $0.contains("abc123") },
                           "путь и query адреса вебхука в метках запрещены")

            // Цвет статуса дублируется словами.
            XCTAssertTrue(labels.contains("Статус последней доставки: 200, успешно"))
            XCTAssertTrue(labels.contains("Статус последней доставки: 500, ошибка"))
            XCTAssertTrue(labels.contains("Последняя доставка: ещё не было"))
            XCTAssertTrue(labels.contains(WebhookA11y.secretBadgeLabel))
            let statusBadge = try XCTUnwrap(labelled("Статус последней доставки: 200, успешно", in: section))
            XCTAssertTrue(statusBadge.isAccessibilityElement())

            // Поля формы названы, секрет остаётся только в значении поля.
            XCTAssertNotNil(labelled("URL webhook", in: section) as? NSTextField)
            XCTAssertNotNil(labelled("События webhook", in: section) as? NSTextField)
            let secretField = try XCTUnwrap(labelled("Секрет webhook", in: section) as? NSSecureTextField)
            secretField.stringValue = "super-secret-value-123456"
            let helps = descendants(of: section).compactMap { $0.accessibilityHelp() }
            XCTAssertFalse((allLabels(in: section) + helps).contains { $0.contains("super-secret-value") })
        }
    }

    func test_webhooks_returnWalksFieldsAndSecretFieldRegisters() throws {
        let controller = makeController()
        let calls = A11yLockedBox<[String]>([])
        controller.webhookIO.callOverride = { method, _ in
            calls.mutate { $0.append(method) }
            switch method {
            case "list_webhooks": return ["ok": true, "result": ["webhooks": [[String: Any]]()]]
            case "register_webhook": return ["ok": true, "result": ["webhook_id": "abc"]]
            default: throw IPCError.invalidResponse
            }
        }
        let section = controller.buildWebhookManagerSection()
        let urlField = try XCTUnwrap(labelled("URL webhook", in: section) as? NSTextField)
        let eventsField = try XCTUnwrap(labelled("События webhook", in: section) as? NSTextField)
        let secretField = try XCTUnwrap(labelled("Секрет webhook", in: section) as? NSTextField)
        for f in [urlField, eventsField, secretField] {
            XCTAssertTrue(f.target === controller)
            XCTAssertEqual(f.action, #selector(HistoryPanelController.onWebhookFieldReturn(_:)))
        }
        urlField.stringValue = "https://a.example/hook"

        controller.onWebhookFieldReturn(urlField)
        controller.onWebhookFieldReturn(eventsField)
        controller.webhookIO.queue.sync {}
        drain()
        XCTAssertFalse(calls.get().contains("register_webhook"), "Return в URL/событиях только двигает фокус")

        controller.onWebhookFieldReturn(secretField)
        XCTAssertTrue(waitUntil { calls.get().contains("register_webhook") }, "Return в поле секрета регистрирует вебхук")
    }

    // MARK: Запланированные записи

    func test_scheduler_formAndRowsHaveLabels_bothVariants() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            controller.panelRequestState.callOverride = { method, _ in
                guard method == "list_scheduled_recordings" else { throw IPCError.invalidResponse }
                return a11ySchedulesResponse()
            }
            let section = claudeDesign
                ? controller.cdBuildRecordingSchedulerSection()
                : controller.buildRecordingSchedulerSection()

            XCTAssertTrue(waitUntil { self.buttons(in: section, identifiers: ["s1", "s2"]).count == 2 },
                          "список записей должен построиться (claudeDesign=\(claudeDesign))")
            XCTAssertNotNil(labelled(SchedulerA11y.dateLabel, in: section) as? NSDatePicker)
            XCTAssertNotNil(labelled(SchedulerA11y.durationLabel, in: section) as? NSTextField)
            XCTAssertNotNil(labelled(SchedulerA11y.labelFieldLabel, in: section) as? NSTextField)

            let cancelLabels = buttons(in: section, identifiers: ["s1", "s2"]).compactMap { $0.accessibilityLabel() }
            XCTAssertEqual(cancelLabels.count, 2)
            XCTAssertTrue(cancelLabels.contains { $0.hasPrefix("Отменить запись «Созвон с командой» на ") }, "\(cancelLabels)")
            XCTAssertTrue(cancelLabels.contains { $0.hasPrefix("Отменить запись на ") && !$0.contains("«") })
            XCTAssertEqual(Set(cancelLabels).count, 2, "метки строк различимы")
        }
    }

    func test_scheduler_returnInDurationFocusesLabel_returnInLabelSubmits() throws {
        let controller = makeController()
        let calls = A11yLockedBox<[String]>([])
        controller.panelRequestState.callOverride = { method, _ in
            calls.mutate { $0.append(method) }
            switch method {
            case "list_scheduled_recordings": return ["ok": true, "result": ["schedules": [[String: Any]](), "count": 0]]
            case "schedule_recording": return ["ok": true, "result": ["schedule": ["id": "n1"]]]
            default: throw IPCError.invalidResponse
            }
        }
        let section = controller.buildRecordingSchedulerSection()
        let durationField = try XCTUnwrap(labelled(SchedulerA11y.durationLabel, in: section) as? NSTextField)
        let labelField = try XCTUnwrap(labelled(SchedulerA11y.labelFieldLabel, in: section) as? NSTextField)
        for f in [durationField, labelField] {
            XCTAssertTrue(f.target === controller)
            XCTAssertEqual(f.action, #selector(HistoryPanelController.onSchedulerFieldReturn(_:)))
        }
        durationField.stringValue = "30"
        labelField.stringValue = "Созвон"

        controller.onSchedulerFieldReturn(durationField)
        drain()
        XCTAssertFalse(calls.get().contains("schedule_recording"), "Return в длительности только двигает фокус")

        controller.onSchedulerFieldReturn(labelField)
        XCTAssertTrue(waitUntil { calls.get().contains("schedule_recording") }, "Return в метке планирует запись")
    }

    // MARK: Словарь STT

    func test_sttVocabulary_fieldAndTogglesHaveLabels_bothVariants() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            let section = claudeDesign ? controller.cdBuildSTTVocabularySection() : controller.buildSTTVocabularySection()
            drain()
            XCTAssertNotNil(labelled("Новый термин словаря STT", in: section) as? NSTextField)
            XCTAssertNotNil(labelled("Добавить термин в словарь STT", in: section) as? NSButton)
            XCTAssertNotNil(labelled("Авто-словарь из правок", in: section) as? NSButton,
                            "чекбокс авто-словаря должен быть назван (claudeDesign=\(claudeDesign))")
        }
    }

    // MARK: Семантический поиск

    func test_semanticSearch_controlsHaveLabelsAndResultsHaveHelp() throws {
        let controller = makeController()
        let section = controller.setupSemanticSearchSection()

        XCTAssertNotNil(labelled("Запрос семантического поиска", in: section) as? NSSearchField)
        XCTAssertNotNil(labelled("Режим семантического поиска", in: section) as? NSPopUpButton)
        let results = try XCTUnwrap(labelled("Результаты семантического поиска", in: section) as? NSTextView)
        XCTAssertTrue((results.accessibilityHelp() ?? "").contains("Двойной клик"),
                      "жест двойного клика объяснён в подсказке")
    }

    // MARK: - 3. Возврат фокуса (окно не выводится на экран)

    private var retainedWindows: [NSWindow] = []

    /// Редактируемое поле: только такое берёт клавиатурный фокус.
    private func makeEditableField(_ text: String) -> NSTextField {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        field.stringValue = text
        field.isEditable = true
        field.isSelectable = true
        return field
    }

    private func makeOffscreenWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    func test_focusRestore_returnsFocusToInputWhenListRowWithFocusIsRemoved() throws {
        let window = makeOffscreenWindow()
        let listField = makeEditableField("row")
        let listBox = NSStackView(views: [listField])
        let inputField = makeEditableField("")
        let root = NSStackView(views: [inputField, listBox])
        root.orientation = .vertical
        window.contentView = root

        XCTAssertTrue(window.makeFirstResponder(listField), "поле строки списка берёт фокус")
        let lost = SettingsA11y.focusIsInside([listBox])
        XCTAssertTrue(lost, "фокус внутри строки списка (в том числе в редакторе поля) распознан")

        listField.removeFromSuperview()   // перестройка списка убрала строку с фокусом
        XCTAssertFalse(SettingsA11y.focusIsInside([inputField]))

        XCTAssertTrue(SettingsA11y.restoreFocus(lost, to: inputField))
        XCTAssertTrue(SettingsA11y.focusIsInside([inputField]), "фокус вернулся на поле ввода")
    }

    func test_focusRestore_doesNotStealFocusWhenItWasElsewhere() throws {
        let window = makeOffscreenWindow()
        let listField = makeEditableField("row")
        let listBox = NSStackView(views: [listField])
        let inputField = makeEditableField("")
        let otherField = makeEditableField("other")
        let root = NSStackView(views: [inputField, otherField, listBox])
        root.orientation = .vertical
        window.contentView = root

        XCTAssertTrue(window.makeFirstResponder(otherField))
        let lost = SettingsA11y.focusIsInside([listBox])
        XCTAssertFalse(lost)
        XCTAssertFalse(SettingsA11y.restoreFocus(lost, to: inputField))
        XCTAssertTrue(SettingsA11y.focusIsInside([otherField]), "фокус пользователя не тронут")
    }

    func test_restoreFocus_putsCaretAtEndWithoutSelection() throws {
        let window = makeOffscreenWindow()
        let listField = makeEditableField("row")
        let listBox = NSStackView(views: [listField])
        let inputField = makeEditableField("черновик")
        let root = NSStackView(views: [inputField, listBox])
        root.orientation = .vertical
        window.contentView = root

        XCTAssertTrue(window.makeFirstResponder(listField))
        let lost = SettingsA11y.focusIsInside([listBox])
        listField.removeFromSuperview()
        XCTAssertTrue(SettingsA11y.restoreFocus(lost, to: inputField))
        let editor = try XCTUnwrap(inputField.currentEditor())
        XCTAssertEqual(editor.selectedRange.length, 0, "возврат фокуса не выделяет весь текст поля")
        XCTAssertEqual(editor.selectedRange.location, "черновик".utf16.count, "каретка в конце")
    }

    /// Окно со строкой добавления сниппета: настоящие поля контроллера плюс редактируемое поле,
    /// заменяющее кнопку «Добавить» (кнопка без Full Keyboard Access фокус не берёт).
    private func makeSnippetAddRow(
        controller: HistoryPanelController,
        claudeDesign: Bool = false
    ) throws -> (trigger: NSTextField, text: NSTextField, stand: NSTextField) {
        let section = claudeDesign ? controller.cdBuildTextSnippetsSection() : controller.buildTextSnippetsSection()
        let trigger = try XCTUnwrap(labelled("Триггер нового сниппета", in: section) as? NSTextField)
        let text = try XCTUnwrap(labelled("Текст нового сниппета", in: section) as? NSTextField)
        let stand = makeEditableField("")
        let row = NSStackView(views: [trigger, text, stand])
        let window = makeOffscreenWindow()
        window.contentView = row
        retainedWindows.append(window)   // view.window слабая: без владельца окно исчезло бы
        return (trigger, text, stand)
    }

    func test_snippetAdd_refocusDoesNotHijackFocusOrSelectDraft() throws {
        let controller = makeController()
        let fields = try makeSnippetAddRow(controller: controller)
        let window = try XCTUnwrap(fields.text.window)
        fields.trigger.stringValue = ""
        fields.text.stringValue = "Новый черновик"   // пользователь печатал, пока шёл IPC

        // Поле не очищено (черновик) — фокус остаётся там, где он был, и каретка не выделяется.
        XCTAssertTrue(window.makeFirstResponder(fields.text))
        let editor = try XCTUnwrap(fields.text.currentEditor())
        editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
        controller.refocusSnippetTriggerAfterAdd(isClaudeDesign: false)
        XCTAssertTrue(SettingsA11y.focusIsInside([fields.text]), "фокус не перепрыгнул в триггер")
        XCTAssertFalse(SettingsA11y.focusIsInside([fields.trigger]))
        XCTAssertEqual(fields.text.currentEditor()?.selectedRange.length, 0, "черновик не выделен")
        XCTAssertEqual(fields.text.stringValue, "Новый черновик")

        // Черновик в триггере при пустом тексте — тоже не перехватываем (фокус на «кнопке»).
        fields.text.stringValue = ""
        fields.trigger.stringValue = "новый триггер"
        XCTAssertTrue(window.makeFirstResponder(fields.stand))
        controller.refocusSnippetTriggerAfterAdd(isClaudeDesign: false)
        XCTAssertTrue(SettingsA11y.focusIsInside([fields.stand]), "при черновике в триггере фокус не трогаем")
        XCTAssertEqual(fields.trigger.stringValue, "новый триггер")
    }

    func test_snippetAdd_refocusFromEmptiedTextFieldGoesToTrigger_bothVariants() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            let fields = try makeSnippetAddRow(controller: controller, claudeDesign: claudeDesign)
            let window = try XCTUnwrap(fields.text.window)

            // Путь Return: после успешного добавления оба поля пусты, фокус остался в поле текста.
            fields.trigger.stringValue = ""
            fields.text.stringValue = ""
            XCTAssertTrue(window.makeFirstResponder(fields.text))
            controller.refocusSnippetTriggerAfterAdd(isClaudeDesign: claudeDesign)
            XCTAssertTrue(SettingsA11y.focusIsInside([fields.trigger]),
                          "из пустого поля текста фокус уходит в триггер (claudeDesign=\(claudeDesign))")
            XCTAssertFalse(SettingsA11y.focusIsInside([fields.text]))

            // Фокус уже в пустом триггере — остаётся там.
            controller.refocusSnippetTriggerAfterAdd(isClaudeDesign: claudeDesign)
            XCTAssertTrue(SettingsA11y.focusIsInside([fields.trigger]))
        }
    }

    func test_snippetAdd_refocusFromAddButtonGoesToTriggerOnlyWhenBothFieldsCleared() throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            let fields = try makeSnippetAddRow(controller: controller, claudeDesign: claudeDesign)
            let window = try XCTUnwrap(fields.text.window)

            // Путь мышью: фокус остался на «кнопке», поля очищены — возвращаем на триггер.
            fields.trigger.stringValue = ""
            fields.text.stringValue = ""
            XCTAssertTrue(window.makeFirstResponder(fields.stand))
            controller.refocusSnippetTriggerAfterAdd(isClaudeDesign: claudeDesign)
            XCTAssertTrue(SettingsA11y.focusIsInside([fields.trigger]),
                          "фокус вернулся на поле триггера (claudeDesign=\(claudeDesign))")

            // Поле текста с черновиком: фокус на «кнопке» остаётся на ней.
            fields.text.stringValue = "черновик"
            XCTAssertTrue(window.makeFirstResponder(fields.stand))
            controller.refocusSnippetTriggerAfterAdd(isClaudeDesign: claudeDesign)
            XCTAssertTrue(SettingsA11y.focusIsInside([fields.stand]), "при черновике фокус не перехватывается")
        }
    }

    func test_focusHelpers_areSafeWithoutWindow() {
        let field = makeEditableField("")
        XCTAssertFalse(SettingsA11y.focusIsInside([field]))
        XCTAssertFalse(SettingsA11y.focusIsInside([]))
        XCTAssertFalse(SettingsA11y.restoreFocus(true, to: field), "вьюха вне окна — возвращать фокус некуда")
        XCTAssertFalse(SettingsA11y.restoreFocus(true, to: nil))
    }
}
