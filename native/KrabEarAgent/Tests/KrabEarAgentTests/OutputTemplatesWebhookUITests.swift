/*
 OutputTemplatesWebhookUITests — регресс волны K5c по находкам ChatGPT WT-01…WT-07
 (Swift UI «Шаблоны вывода» и «Webhooks»).

 Три части:
 1) поведенческие тесты чистого разбора ответов;
 2) тесты реального контроллера без окна и без живого IPC: IPC, тосты и запись в буфер
    подменяются швами `OutputTemplatesIOState` / `WebhookIOState` ДО построения секций;
    ожидания идут по условию (опрос), а не по таймеру;
 3) source-контракты на проводку (UI не поднимаем, проверяем РЕАЛЬНЫЙ source).
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Помощники тестов

private final class WTLockedBox<Value>: @unchecked Sendable {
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

private final class WTCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    /// Увеличивает счётчик и возвращает новое значение.
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        current += 1
        return current
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

/// Транспорт нужен только для инициализации контроллера: реальные вызовы карточек
/// подменяются через `callOverride`.
private struct WTIdleProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(request: Array(payload), into: #"{"ok":true,"result":{}}"#)
        return Data((response + "\n").utf8)
    }
}

private func wtTemplatesResponse(_ names: [String]) -> [String: Any] {
    let list: [[String: Any]] = names.map { name in ["name": name, "text": "text of \(name)"] }
    return ["ok": true, "result": ["templates": list]]
}

private func wtWebhooksResponse(_ urls: [String]) -> [String: Any] {
    let list: [[String: Any]] = urls.enumerated().map { index, url in
        [
            "webhook_id": "id\(index)", "url": url, "events": [String](),
            "has_secret": false, "deliveries": 0, "failures": 0,
        ]
    }
    return ["ok": true, "result": ["webhooks": list]]
}

/// Разбор настоящего JSON: булевы значения становятся настоящими JSON-boolean (как с backend).
private func wtJSON(_ text: String) -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
        preconditionFailure("тестовый JSON не разобран: \(text)")
    }
    return object
}

// MARK: - 1. Чистый разбор

final class OutputTemplatesParsingTests: XCTestCase {
    // WT-04: «не удалось прочитать» ≠ «пусто»

    func test_templates_unusableResponseIsNilNotEmpty() {
        XCTAssertNil(OutputTemplatesParsing.templates(from: [:]))
        XCTAssertNil(OutputTemplatesParsing.templates(from: ["ok": true]))
        XCTAssertNil(OutputTemplatesParsing.templates(from: ["result": [:] as [String: Any]]))
        XCTAssertNil(OutputTemplatesParsing.templates(from: ["result": ["templates": "oops"]]))
    }

    func test_templates_emptyArrayIsLoadedEmptyList() throws {
        let parsed = try XCTUnwrap(OutputTemplatesParsing.templates(from: ["result": ["templates": [] as [[String: Any]]]]))
        XCTAssertTrue(parsed.isEmpty)
    }

    func test_templates_validListIsReturned() throws {
        let parsed = try XCTUnwrap(OutputTemplatesParsing.templates(from: wtTemplatesResponse(["a", "b"])))
        XCTAssertEqual(parsed.compactMap { $0["name"] as? String }, ["a", "b"])
    }

    // WT-07: строгий разбор removed

    func test_removed_isStrictBoolean() {
        XCTAssertEqual(OutputTemplatesParsing.removed(from: wtJSON(#"{"ok":true,"result":{"removed":true}}"#)), true)
        XCTAssertEqual(OutputTemplatesParsing.removed(from: wtJSON(#"{"ok":true,"result":{"removed":false}}"#)), false)
        XCTAssertNil(OutputTemplatesParsing.removed(from: wtJSON(#"{"ok":true,"result":{"removed":1}}"#)))
        XCTAssertNil(OutputTemplatesParsing.removed(from: wtJSON(#"{"ok":true,"result":{}}"#)))
        XCTAssertNil(OutputTemplatesParsing.removed(from: wtJSON(#"{"ok":true}"#)))
    }
}

// MARK: - 2. Реальный контроллер без окна и без живого IPC

@MainActor
final class OutputTemplatesWebhookControllerTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
        }
    }

    /// Собирает контроллер БЕЗ настоящего IPC и без экранных эффектов.
    /// Инициализатор панели сам строит секции и ставит начальные загрузки на настоящем
    /// `IPCClient("/unused")`. Сразу, в том же обороте main (до любого await), ставим тихие швы и
    /// перебиваем эти загрузки новыми запросами: результат прежних устарел по токену поколения
    /// и на UI не применяется. Тест после этого ставит свои швы до построения своих секций.
    private func makeController() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/unused", socketProvider: WTIdleProvider())
        let controller = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        controller.outputTemplatesIO.callOverride = { method, _ in
            guard method == "get_templates" else { throw IPCError.invalidResponse }
            return wtTemplatesResponse([])
        }
        controller.outputTemplatesIO.toastOverride = { _, _ in }
        controller.outputTemplatesIO.clipboardOverride = { _ in true }
        controller.webhookIO.callOverride = { method, _ in
            guard method == "list_webhooks" else { throw IPCError.invalidResponse }
            return wtWebhooksResponse([])
        }
        controller.webhookIO.toastOverride = { _, _ in }
        for claudeDesign in [false, true] {
            controller.fetchAndRebuildOutputTemplatesCard(isClaudeDesign: claudeDesign)
        }
        controller.fetchAndRebuildWebhookCard()
        return controller
    }

    /// Один проход через очередь main: всё, что уже поставлено на main, выполнено.
    private func mainBarrier() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func labels(in root: NSView) -> [String] {
        descendants(of: root).compactMap { ($0 as? NSTextField)?.stringValue }
    }

    private func findField(in root: NSView, placeholderPrefix: String) -> NSTextField? {
        descendants(of: root)
            .compactMap { $0 as? NSTextField }
            .first { ($0.placeholderString ?? "").hasPrefix(placeholderPrefix) }
    }

    private func button(in root: NSView, titled title: String) -> NSButton? {
        descendants(of: root)
            .compactMap { $0 as? NSButton }
            .first { $0.title == title }
    }

    private func namedButton(_ name: String) -> NSButton {
        let button = NSButton()
        button.identifier = NSUserInterfaceItemIdentifier(name)
        return button
    }

    /// Сливает фоновые очереди карточек и их переходы на main (применение результата может
    /// ставить в очередь следующий запрос, поэтому несколько кругов).
    private func settle(_ controller: HistoryPanelController) async {
        for _ in 0..<3 {
            controller.outputTemplatesIO.queue.sync {}
            controller.outputTemplatesIO.applyQueue.sync {}
            controller.webhookIO.queue.sync {}
            await mainBarrier()
        }
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: WT-01: ошибка add_template не молчит, поля не теряются

    func test_add_failureShowsToastWithReason_andKeepsFields() async throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            let toasts = WTLockedBox<[String]>([])
            controller.outputTemplatesIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
            controller.outputTemplatesIO.callOverride = { method, _ in
                switch method {
                case "get_templates": return wtTemplatesResponse([])
                case "add_template": throw IPCError.backendError("Шаблон с таким именем уже существует")
                default: throw IPCError.invalidResponse
                }
            }

            let section = claudeDesign
                ? controller.cdBuildOutputTemplatesSection()
                : controller.buildOutputTemplatesSection()
            let nameField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Название"))
            let textField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Текст шаблона"))
            nameField.stringValue = "greet"
            textField.stringValue = "Привет, {name}"
            if claudeDesign {
                controller.onAddOutputTemplateCD(namedButton("add"))
            } else {
                controller.onAddOutputTemplate(namedButton("add"))
            }

            let shown = await waitUntil { !toasts.get().isEmpty }
            XCTAssertTrue(shown, "WT-01: ошибка добавления должна быть показана (claudeDesign=\(claudeDesign))")
            let message = toasts.get().first ?? ""
            XCTAssertTrue(message.contains("Не удалось добавить шаблон"), message)
            XCTAssertTrue(message.contains("уже существует"), "причина отказа backend должна дойти до пользователя: \(message)")
            await settle(controller)
            XCTAssertEqual(nameField.stringValue, "greet", "поля при ошибке не очищаются")
            XCTAssertEqual(textField.stringValue, "Привет, {name}")
        }
    }

    // MARK: WT-02: очистка полей после успеха — только неизменённых

    func test_add_successClearsOnlyFieldsTheUserDidNotEditMeanwhile() async throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            let release = DispatchSemaphore(value: 0)
            let started = WTCounter()
            let finished = WTCounter()
            controller.outputTemplatesIO.callOverride = { method, _ in
                switch method {
                case "get_templates": return wtTemplatesResponse([])
                case "add_template":
                    _ = started.next()
                    _ = release.wait(timeout: .now() + 10)
                    _ = finished.next()
                    return ["ok": true, "result": ["template": ["name": "greet"]]]
                default: throw IPCError.invalidResponse
                }
            }

            let section = claudeDesign
                ? controller.cdBuildOutputTemplatesSection()
                : controller.buildOutputTemplatesSection()
            let nameField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Название"))
            let textField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Текст шаблона"))
            nameField.stringValue = "greet"
            textField.stringValue = "Привет"
            if claudeDesign {
                controller.onAddOutputTemplateCD(namedButton("add"))
            } else {
                controller.onAddOutputTemplate(namedButton("add"))
            }

            let began = await waitUntil { started.value == 1 }
            XCTAssertTrue(began)
            textField.stringValue = "Новый черновик"   // пользователь печатает, пока идёт IPC
            release.signal()
            let done = await waitUntil { finished.value == 1 }
            XCTAssertTrue(done)
            await settle(controller)

            XCTAssertEqual(nameField.stringValue, "", "неизменённое поле очищается (claudeDesign=\(claudeDesign))")
            XCTAssertEqual(textField.stringValue, "Новый черновик", "WT-02: свежий черновик не затирается")
        }
    }

    func test_webhookRegister_successClearsOnlyFieldsTheUserDidNotEditMeanwhile() async throws {
        let controller = makeController()
        let toasts = WTLockedBox<[String]>([])
        controller.webhookIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
        let release = DispatchSemaphore(value: 0)
        let started = WTCounter()
        let finished = WTCounter()
        controller.webhookIO.callOverride = { method, _ in
            switch method {
            case "list_webhooks": return wtWebhooksResponse([])
            case "register_webhook":
                _ = started.next()
                _ = release.wait(timeout: .now() + 10)
                _ = finished.next()
                return ["ok": true, "result": ["webhook_id": "abc"]]
            default: throw IPCError.invalidResponse
            }
        }

        let section = controller.buildWebhookManagerSection()
        let urlField = try XCTUnwrap(findField(in: section, placeholderPrefix: "https://"))
        let eventsField = try XCTUnwrap(findField(in: section, placeholderPrefix: "События"))
        let secretField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Секрет"))
        urlField.stringValue = "https://a.example/hook"
        eventsField.stringValue = "recording.stopped"
        secretField.stringValue = "first-secret-value-1234"
        controller.onRegisterWebhook(namedButton("register"))

        let began = await waitUntil { started.value == 1 }
        XCTAssertTrue(began)
        secretField.stringValue = "typed-after-click"   // секрет нового черновика
        release.signal()
        let done = await waitUntil { finished.value == 1 }
        XCTAssertTrue(done)
        await settle(controller)

        XCTAssertEqual(urlField.stringValue, "")
        XCTAssertEqual(eventsField.stringValue, "")
        XCTAssertEqual(secretField.stringValue, "typed-after-click", "WT-02: новый секрет не затирается")
        XCTAssertEqual(toasts.get(), ["Webhook зарегистрирован"])
    }

    func test_webhookRegister_failureKeepsFields() async throws {
        let controller = makeController()
        let toasts = WTLockedBox<[String]>([])
        controller.webhookIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
        controller.webhookIO.callOverride = { method, _ in
            switch method {
            case "list_webhooks": return wtWebhooksResponse([])
            case "register_webhook": return ["ok": true, "result": ["ok": false, "reason": "webhook_limit_reached"]]
            default: throw IPCError.invalidResponse
            }
        }

        let section = controller.buildWebhookManagerSection()
        let urlField = try XCTUnwrap(findField(in: section, placeholderPrefix: "https://"))
        let secretField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Секрет"))
        urlField.stringValue = "https://a.example/hook"
        secretField.stringValue = "first-secret-value-1234"
        controller.onRegisterWebhook(namedButton("register"))

        let shown = await waitUntil { !toasts.get().isEmpty }
        XCTAssertTrue(shown)
        await settle(controller)
        XCTAssertEqual(toasts.get(), ["Достигнут лимит webhook-ов"])
        XCTAssertEqual(urlField.stringValue, "https://a.example/hook", "при отказе поля не очищаются")
        XCTAssertEqual(secretField.stringValue, "first-secret-value-1234")
    }

    // MARK: WT-03: устаревший ответ списка не применяется
    //
    // Очередь последовательная, поэтому «ответ 2 раньше ответа 1» без правки прод-кода не воспроизвести.
    // Наличие проверки поколения различает другое наблюдение: пока второй запрос завис в IPC
    // (ворота-семафор), ответ ПЕРВОГО уже дошёл до main. Без `gate.isCurrent(token)` он был бы
    // применён (промежуточный список виден), с проверкой — нет.

    func test_templates_supersededListResponseIsNeverApplied() async throws {
        let controller = makeController()
        let release = DispatchSemaphore(value: 0)
        let listCalls = WTCounter()
        let secondStarted = WTCounter()
        let finishedCalls = WTCounter()
        controller.outputTemplatesIO.callOverride = { method, _ in
            guard method == "get_templates" else { throw IPCError.invalidResponse }
            if listCalls.next() == 1 {
                _ = finishedCalls.next()
                return wtTemplatesResponse(["TplOld"])
            }
            _ = secondStarted.next()
            _ = release.wait(timeout: .now() + 10)
            _ = finishedCalls.next()
            return wtTemplatesResponse(["TplNew"])
        }

        let section = controller.buildOutputTemplatesSection()   // запрос 1: ответ приходит сразу
        controller.fetchAndRebuildOutputTemplatesCard(isClaudeDesign: false)   // запрос 2: завис до release

        let started = await waitUntil { secondStarted.value == 1 }
        XCTAssertTrue(started)
        await mainBarrier()
        XCTAssertFalse(labels(in: section).contains("TplOld"), "WT-03: ответ устаревшего запроса не должен попадать на экран")

        release.signal()
        let done = await waitUntil { finishedCalls.value == 2 }
        XCTAssertTrue(done)
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("TplNew"), "актуальный список должен быть показан")
    }

    func test_templates_supersededErrorDoesNotReplaceCard() async throws {
        let controller = makeController()
        let release = DispatchSemaphore(value: 0)
        let listCalls = WTCounter()
        let secondStarted = WTCounter()
        let finishedCalls = WTCounter()
        controller.outputTemplatesIO.callOverride = { method, _ in
            guard method == "get_templates" else { throw IPCError.invalidResponse }
            if listCalls.next() == 1 {
                _ = finishedCalls.next()
                throw IPCError.timeout
            }
            _ = secondStarted.next()
            _ = release.wait(timeout: .now() + 10)
            _ = finishedCalls.next()
            return wtTemplatesResponse(["TplNew"])
        }

        let section = controller.buildOutputTemplatesSection()
        controller.fetchAndRebuildOutputTemplatesCard(isClaudeDesign: false)

        let started = await waitUntil { secondStarted.value == 1 }
        XCTAssertTrue(started)
        await mainBarrier()
        XCTAssertFalse(labels(in: section).contains("Список шаблонов недоступен"),
                       "WT-03: запоздалая ошибка не должна менять карточку")

        release.signal()
        let done = await waitUntil { finishedCalls.value == 2 }
        XCTAssertTrue(done)
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("TplNew"))
    }

    func test_webhooks_supersededListResponseIsNeverApplied() async throws {
        let controller = makeController()
        let release = DispatchSemaphore(value: 0)
        let listCalls = WTCounter()
        let secondStarted = WTCounter()
        let finishedCalls = WTCounter()
        controller.webhookIO.callOverride = { method, _ in
            guard method == "list_webhooks" else { throw IPCError.invalidResponse }
            if listCalls.next() == 1 {
                _ = finishedCalls.next()
                return wtWebhooksResponse(["https://old.example/hook"])
            }
            _ = secondStarted.next()
            _ = release.wait(timeout: .now() + 10)
            _ = finishedCalls.next()
            return wtWebhooksResponse(["https://new.example/hook"])
        }

        let section = controller.buildWebhookManagerSection()   // запрос 1: ответ приходит сразу
        controller.fetchAndRebuildWebhookCard()   // запрос 2: завис до release

        let started = await waitUntil { secondStarted.value == 1 }
        XCTAssertTrue(started)
        await mainBarrier()
        XCTAssertFalse(labels(in: section).contains("https://old.example/hook"),
                       "WT-03: ответ устаревшего запроса не должен попадать на экран")

        release.signal()
        let done = await waitUntil { finishedCalls.value == 2 }
        XCTAssertTrue(done)
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("https://new.example/hook"))
    }

    func test_webhooks_supersededErrorDoesNotShowUnavailable() async throws {
        let controller = makeController()
        let release = DispatchSemaphore(value: 0)
        let listCalls = WTCounter()
        let secondStarted = WTCounter()
        let finishedCalls = WTCounter()
        controller.webhookIO.callOverride = { method, _ in
            guard method == "list_webhooks" else { throw IPCError.invalidResponse }
            if listCalls.next() == 1 {
                _ = finishedCalls.next()
                throw IPCError.timeout
            }
            _ = secondStarted.next()
            _ = release.wait(timeout: .now() + 10)
            _ = finishedCalls.next()
            return wtWebhooksResponse(["https://new.example/hook"])
        }

        let section = controller.buildWebhookManagerSection()
        controller.fetchAndRebuildWebhookCard()

        let started = await waitUntil { secondStarted.value == 1 }
        XCTAssertTrue(started)
        await mainBarrier()
        XCTAssertFalse(labels(in: section).contains("Список вебхуков недоступен"),
                       "WT-03: запоздалая ошибка не должна менять карточку")

        release.signal()
        let done = await waitUntil { finishedCalls.value == 2 }
        XCTAssertTrue(done)
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("https://new.example/hook"))
    }

    // MARK: WT-04: ошибка чтения ≠ «Шаблонов нет»

    func test_templates_readFailureShowsUnavailableNotEmpty() async throws {
        for claudeDesign in [false, true] {
            for throwing in [true, false] {
                let controller = makeController()
                controller.outputTemplatesIO.callOverride = { method, _ in
                    guard method == "get_templates" else { throw IPCError.invalidResponse }
                    if throwing { throw IPCError.timeout }
                    return ["ok": true, "result": [:] as [String: Any]]   // нет поля templates
                }
                let section = claudeDesign
                    ? controller.cdBuildOutputTemplatesSection()
                    : controller.buildOutputTemplatesSection()
                await settle(controller)

                let texts = labels(in: section)
                let context = "claudeDesign=\(claudeDesign) throwing=\(throwing)"
                XCTAssertFalse(texts.contains("Шаблонов нет"), "WT-04: сбой не должен выглядеть как пустой список (\(context))")
                XCTAssertTrue(texts.contains("Список шаблонов недоступен"), context)
                XCTAssertNotNil(button(in: section, titled: "Повторить"), "должна быть кнопка повтора (\(context))")
            }
        }
    }

    func test_templates_honestEmptyListStillShowsEmptyState() async throws {
        let controller = makeController()
        controller.outputTemplatesIO.callOverride = { method, _ in
            guard method == "get_templates" else { throw IPCError.invalidResponse }
            return wtTemplatesResponse([])
        }
        let section = controller.buildOutputTemplatesSection()
        await settle(controller)
        let texts = labels(in: section)
        XCTAssertTrue(texts.contains("Шаблонов нет"))
        XCTAssertFalse(texts.contains("Список шаблонов недоступен"))
    }

    func test_templates_retryReloadsListAfterFailure() async throws {
        let controller = makeController()
        let healthy = WTLockedBox(false)
        controller.outputTemplatesIO.callOverride = { method, _ in
            guard method == "get_templates" else { throw IPCError.invalidResponse }
            if healthy.get() { return wtTemplatesResponse(["TplBack"]) }
            throw IPCError.timeout
        }
        let section = controller.buildOutputTemplatesSection()
        await settle(controller)
        let retry = try XCTUnwrap(button(in: section, titled: "Повторить"))

        healthy.mutate { $0 = true }
        controller.onRetryOutputTemplates(retry)
        await settle(controller)

        let texts = labels(in: section)
        XCTAssertTrue(texts.contains("TplBack"))
        XCTAssertFalse(texts.contains("Список шаблонов недоступен"))
    }

    func test_templates_failureAfterLoadedListKeepsListAndShowsToast() async throws {
        let controller = makeController()
        let toasts = WTLockedBox<[String]>([])
        controller.outputTemplatesIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
        let healthy = WTLockedBox(true)
        controller.outputTemplatesIO.callOverride = { method, _ in
            guard method == "get_templates" else { throw IPCError.invalidResponse }
            if healthy.get() { return wtTemplatesResponse(["TplKeep"]) }
            throw IPCError.timeout
        }
        let section = controller.buildOutputTemplatesSection()
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("TplKeep"))

        healthy.mutate { $0 = false }
        controller.fetchAndRebuildOutputTemplatesCard(isClaudeDesign: false)
        await settle(controller)

        let texts = labels(in: section)
        XCTAssertTrue(texts.contains("TplKeep"), "готовый список не затирается сбоем обновления")
        XCTAssertFalse(texts.contains("Список шаблонов недоступен"))
        XCTAssertEqual(toasts.get(), ["Не удалось обновить список шаблонов"])
    }

    // MARK: WT-05: запоздалый ответ прежнего «Применить» ничего не делает

    func test_apply_staleResponseDoesNotTouchClipboardOrToast() async throws {
        for staleFails in [false, true] {
            let controller = makeController()
            let toasts = WTLockedBox<[String]>([])
            let writes = WTLockedBox<[String]>([])
            controller.outputTemplatesIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
            controller.outputTemplatesIO.clipboardOverride = { text in
                writes.mutate { $0.append(text) }
                return true
            }
            let release = DispatchSemaphore(value: 0)
            let firstStarted = WTCounter()
            controller.outputTemplatesIO.callOverride = { method, params in
                guard method == "apply_template" else { throw IPCError.invalidResponse }
                let name = params["name"] as? String ?? ""
                if name == "A" {
                    _ = firstStarted.next()
                    _ = release.wait(timeout: .now() + 10)
                    if staleFails { throw IPCError.timeout }
                    return ["ok": true, "result": ["name": "A", "text": "text-A"]]
                }
                return ["ok": true, "result": ["name": "B", "text": "text-B"]]
            }

            controller.onApplyOutputTemplate(namedButton("A"))
            let began = await waitUntil { firstStarted.value == 1 }
            XCTAssertTrue(began)
            controller.onApplyOutputTemplate(namedButton("B"))   // более новый клик
            release.signal()

            let applied = await waitUntil { !writes.get().isEmpty }
            XCTAssertTrue(applied, "актуальное применение должно записать буфер")
            await settle(controller)

            XCTAssertEqual(writes.get(), ["text-B"], "WT-05: устаревший ответ не пишет в буфер (staleFails=\(staleFails))")
            XCTAssertEqual(toasts.get(), ["Скопировано"], "WT-05: устаревший ответ не показывает тост (staleFails=\(staleFails))")
        }
    }

    // MARK: WT-06: «Скопировано» только при успешной записи

    func test_apply_clipboardRefusalShowsErrorNotCopied() async throws {
        for accepted in [true, false] {
            let controller = makeController()
            let toasts = WTLockedBox<[String]>([])
            controller.outputTemplatesIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
            controller.outputTemplatesIO.clipboardOverride = { _ in accepted }
            controller.outputTemplatesIO.callOverride = { method, _ in
                guard method == "apply_template" else { throw IPCError.invalidResponse }
                return ["ok": true, "result": ["name": "A", "text": "text-A"]]
            }

            controller.onApplyOutputTemplate(namedButton("A"))
            let shown = await waitUntil { !toasts.get().isEmpty }
            XCTAssertTrue(shown)
            await settle(controller)

            if accepted {
                XCTAssertEqual(toasts.get(), ["Скопировано"])
            } else {
                XCTAssertEqual(toasts.get(), ["Не удалось записать в буфер обмена"],
                               "WT-06: при отказе записи нельзя говорить «Скопировано»")
            }
        }
    }

    // MARK: WT-07: remove_template не молчит

    func test_remove_reconcilesBothCardsWithoutRetryingTheMutation() async {
        let unknown = "Не удалось подтвердить удаление шаблона «ghost»"
        // nil в списке моделирует отдельно упавшую сверку после ответа на удаление.
        let scenarios: [(label: String, replyJSON: String?, names: [String]?, toast: String?)] = [
            ("removed:false", #"{"ok":true,"result":{"removed":false}}"#,
             [], "Шаблон «ghost» не найден"),
            ("removed:true", #"{"ok":true,"result":{"removed":true}}"#, [], nil),
            ("тайм-аут после записи", nil, [], unknown),
            ("тайм-аут до записи", nil, ["ghost"], unknown),
            ("тайм-аут чтения после тайм-аута удаления", nil, nil, unknown),
            ("некорректный removed", #"{"ok":true,"result":{"removed":1}}"#, [], unknown),
        ]
        for scenario in scenarios {
            let controller = makeController()
            let toasts = WTLockedBox<[String]>([])
            controller.outputTemplatesIO.toastOverride = { message, _ in toasts.mutate { $0.append(message) } }
            let listCalls = WTCounter()
            let removeCalls = WTCounter()
            let replyJSON = scenario.replyJSON
            let names = scenario.names
            controller.outputTemplatesIO.callOverride = { method, _ in
                switch method {
                case "get_templates":
                    if listCalls.next() <= 2 { return wtTemplatesResponse(["ghost"]) }
                    guard let names else { throw IPCError.timeout }
                    return wtTemplatesResponse(names)
                case "remove_template":
                    _ = removeCalls.next()
                    guard let replyJSON else { throw IPCError.timeout }
                    return wtJSON(replyJSON)
                default: throw IPCError.invalidResponse
                }
            }

            let gemini = controller.buildOutputTemplatesSection()
            let claude = controller.cdBuildOutputTemplatesSection()
            await settle(controller)
            XCTAssertEqual(listCalls.value, 2, scenario.label)
            for section in [gemini as NSView, claude as NSView] {
                XCTAssertTrue(descendants(of: section).contains { $0.identifier?.rawValue == "ghost" })
            }

            if scenario.label == "тайм-аут до записи" {
                controller.onRemoveOutputTemplateCD(namedButton("ghost"))
            } else {
                controller.onRemoveOutputTemplate(namedButton("ghost"))
            }
            await settle(controller)

            XCTAssertEqual(removeCalls.value, 1, scenario.label)
            XCTAssertEqual(listCalls.value, 4, scenario.label)
            XCTAssertEqual(toasts.get(), scenario.toast.map { [$0] } ?? [], scenario.label)
            for section in [gemini as NSView, claude as NSView] {
                XCTAssertEqual(
                    descendants(of: section).contains { $0.identifier?.rawValue == "ghost" },
                    names?.contains("ghost") ?? true,
                    scenario.label
                )
            }
        }
    }
}

// MARK: - 3. Source-контракты

final class OutputTemplatesWebhookSourceContractTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/KrabEarAgentTests/
            .deletingLastPathComponent()   // Tests/
            .deletingLastPathComponent()   // корень пакета
            .appendingPathComponent("Sources/KrabEarAgent/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Тело функции от `marker` до следующего `\n    @objc`/`\n    private func`/`\n    func`/`\n    // MARK:`.
    private func body(of marker: String, in src: String) throws -> String {
        let start = try XCTUnwrap(src.range(of: marker), "нет \(marker)")
        let rest = src[start.lowerBound...]
        let stops = ["\n    @objc ", "\n    private func ", "\n    func ", "\n    // MARK:"]
        var end = rest.endIndex
        for stop in stops {
            if let range = rest.range(of: stop, range: rest.index(after: rest.startIndex)..<rest.endIndex),
               range.lowerBound < end { end = range.lowerBound }
        }
        return String(rest[..<end])
    }

    private func assertOrdered(_ text: String, _ first: String, before second: String,
                               _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let a = text.range(of: first), let b = text.range(of: second) else {
            XCTFail("нет \(first) или \(second)", file: file, line: line)
            return
        }
        XCTAssertLessThan(a.lowerBound, b.lowerBound, message, file: file, line: line)
    }

    private let templatesFile = "HistoryPanelController+OutputTemplates.swift"
    private let webhooksFile = "HistoryPanelController+WebhookManager.swift"

    func test_templates_ipcRunsOnSerialQueues_notGlobalConcurrent() throws {
        let src = try source(templatesFile)
        for marker in ["func fetchAndRebuildOutputTemplatesCard", "private func addTemplateFromFields",
                       "private func removeTemplate"] {
            let fn = try body(of: marker, in: src)
            XCTAssertTrue(fn.contains("io.queue.async"), "\(marker) обязан идти через последовательную очередь")
            XCTAssertFalse(fn.contains("DispatchQueue.global"), "\(marker) не должен уходить на конкурентную очередь")
            XCTAssertFalse(fn.contains("ipc.call("), "\(marker): IPC идёт через подменяемый шов ipcCall")
        }
        let apply = try body(of: "private func applyTemplateToPasteboard", in: src)
        XCTAssertTrue(apply.contains("io.applyQueue.async"))
        XCTAssertFalse(apply.contains("DispatchQueue.global"))
        XCTAssertFalse(apply.contains("ipc.call("))
    }

    func test_templatesList_appliesOnlyLatestGeneration_andErrorIsNotEmptyList() throws {
        let src = try source(templatesFile)
        let fn = try body(of: "func fetchAndRebuildOutputTemplatesCard", in: src)
        XCTAssertTrue(fn.contains("let token = gate.begin()"))
        XCTAssertTrue(fn.contains("guard gate.isCurrent(token) else { return }"))
        assertOrdered(fn, "gate.isCurrent(token)", before: "applyLoadedOutputTemplates",
                      "WT-03: запоздалый ответ не применяется")
        XCTAssertFalse(fn.contains("templates = []"), "WT-04: ошибка чтения не должна превращаться в пустой список")
        XCTAssertFalse(fn.contains("?? []"), "WT-04: отсутствие поля templates не должно превращаться в пустой список")
        XCTAssertTrue(fn.contains("templates = nil"))
    }

    func test_templateAdd_reportsErrors_andClearsFieldsOnlyIfUnchanged() throws {
        let src = try source(templatesFile)
        let fn = try body(of: "private func addTemplateFromFields", in: src)
        XCTAssertFalse(fn.contains("catch {\n                return"), "WT-01: ошибка не должна молча завершать функцию")
        assertOrdered(fn, "Не удалось добавить шаблон", before: "self.clearTemplateFields(",
                      "WT-01: на ошибке поля не очищаются")
        let clear = try body(of: "private func clearTemplateFields", in: src)
        XCTAssertEqual(clear.components(separatedBy: "DraftFieldClearing.shouldClear").count - 1, 4,
                       "WT-02: все четыре поля (2 варианта × 2) очищаются только через shouldClear")
    }

    func test_templateRemove_readsRemovedFlag_andReportsErrors() throws {
        let src = try source(templatesFile)
        let fn = try body(of: "private func removeTemplate", in: src)
        XCTAssertTrue(fn.contains("OutputTemplatesParsing.removed(from: resp)"), "WT-07: ответ remove_template читается")
        XCTAssertTrue(fn.contains("Не удалось подтвердить удаление шаблона"))
        XCTAssertTrue(fn.contains("не найден"))
        XCTAssertFalse(fn.contains("_ = try"), "WT-07: ответ не отбрасывается")
    }

    func test_templateApply_isGuardedByGeneration_andChecksPasteboardResult() throws {
        let src = try source(templatesFile)
        let fn = try body(of: "private func applyTemplateToPasteboard", in: src)
        XCTAssertTrue(fn.contains("let token = io.applyGate.begin()"))
        assertOrdered(fn, "io.applyGate.isCurrent(token)", before: "io.showToast",
                      "WT-05: запоздалый ответ не показывает тост")
        assertOrdered(fn, "io.applyGate.isCurrent(token)", before: "io.writeClipboard(",
                      "WT-05: запоздалый ответ не пишет в буфер")
        XCTAssertTrue(fn.contains("if io.writeClipboard(finalRendered)"), "WT-06: результат записи проверяется")
        XCTAssertFalse(fn.contains("pb.setString"), "запись в NSPasteboard — только через writeClipboard")
    }

    func test_clipboardWriter_returnsPasteboardResult() throws {
        let src = try source(templatesFile)
        let start = try XCTUnwrap(src.range(of: "func writeClipboard"))
        let tail = String(src[start.lowerBound...].prefix(600))
        XCTAssertTrue(tail.contains("return pb.setString(text, forType: .string)"), "WT-06: Bool записи возвращается наружу")
    }

    func test_webhooks_ipcRunsOnSerialQueue_andListAppliesOnlyLatestGeneration() throws {
        let src = try source(webhooksFile)
        for marker in ["func fetchAndRebuildWebhookCard", "@objc func onRegisterWebhook", "@objc func onUnregisterWebhook"] {
            let fn = try body(of: marker, in: src)
            XCTAssertTrue(fn.contains("io.queue.async"), "\(marker) обязан идти через последовательную очередь")
            XCTAssertFalse(fn.contains("DispatchQueue.global"), "\(marker) не должен уходить на конкурентную очередь")
            XCTAssertFalse(fn.contains("ipc.call("), "\(marker): IPC идёт через подменяемый шов ipcCall")
        }
        let fetch = try body(of: "func fetchAndRebuildWebhookCard", in: src)
        XCTAssertTrue(fetch.contains("let token = io.listGate.begin()"))
        assertOrdered(fetch, "io.listGate.isCurrent(token)", before: "rebuildWebhookCard",
                      "WT-03: запоздалый ответ не перестраивает карточку")
    }

    func test_webhookRegister_clearsFieldsOnlyIfUnchanged_andOnlyOnSuccess() throws {
        let src = try source(webhooksFile)
        let fn = try body(of: "@objc func onRegisterWebhook", in: src)
        assertOrdered(fn, "io.showToast(outcome.text", before: "self.clearWebhookFields(",
                      "на ошибке поля не очищаются")
        XCTAssertFalse(fn.contains("urlField.stringValue = \"\""), "WT-02: очистка полей только через clearWebhookFields")
        let clear = try body(of: "private func clearWebhookFields", in: src)
        XCTAssertEqual(clear.components(separatedBy: "DraftFieldClearing.shouldClear").count - 1, 3,
                       "WT-02: url, события и секрет очищаются только через shouldClear")
    }
}
