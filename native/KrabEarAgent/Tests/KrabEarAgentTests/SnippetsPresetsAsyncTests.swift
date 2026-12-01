/*
 SnippetsPresetsAsyncTests — регресс волны K5a по находкам ChatGPT SN-03, SN-04, SN-08,
 CP-03, CP-04 (Swift UI текстовых сниппетов и пресетов конфигурации).

 Три части:
 1) поведенческие тесты чистых типов (поколения запросов, нормализация ввода, разбор списка);
 2) тесты реального контроллера без окна и без живого IPC: IPC подменяется швом
    `SettingsListIOState.callOverride`, ожидания идут по условию (опрос), а не по таймеру;
 3) source-контракты на проводку (UI не поднимаем, проверяем РЕАЛЬНЫЙ source).
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Помощники тестов

private final class SnippetsPresetsLockedBox<Value>: @unchecked Sendable {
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

private final class SnippetsPresetsCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var maximum = 0

    /// Увеличивает счётчик и возвращает новое значение.
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        current += 1
        maximum = max(maximum, current)
        return current
    }

    func leave() {
        lock.lock()
        defer { lock.unlock() }
        current -= 1
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return maximum
    }
}

/// Транспорт нужен только для инициализации контроллера: синхронный `IPCClient.call` провайдер
/// не использует, а реальные вызовы карточек подменяются через `callOverride`.
private struct SnippetsPresetsIdleProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(request: Array(payload), into: #"{"ok":true,"result":{}}"#)
        return Data((response + "\n").utf8)
    }
}

private func snippetsListResponse(_ triggers: [String]) -> [String: Any] {
    let list: [[String: Any]] = triggers.map { trigger in ["trigger": trigger, "expansion": "text"] }
    return ["ok": true, "result": ["ok": true, "snippets": list]]
}

private func presetsListResponse(_ names: [String]) -> [String: Any] {
    let presets: [[String: Any]] = names.map { name in
        ["name": name, "description": "", "builtin": false, "settings_patch": ["quality_profile": "fast"]]
    }
    return ["ok": true, "result": ["presets": presets]]
}

// MARK: - 1. Чистые типы

/// Без @MainActor: тесты поколений и очередей гоняют код из нескольких потоков.
final class SnippetsPresetsPureTests: XCTestCase {
    // SN-04 / CP-03: поколения запросов

    func test_gate_onlyLatestTokenIsCurrent() {
        let gate = RequestGenerationGate()
        let first = gate.begin()
        XCTAssertTrue(gate.isCurrent(first))
        let second = gate.begin()
        XCTAssertFalse(gate.isCurrent(first), "после нового запроса прежний токен устарел")
        XCTAssertTrue(gate.isCurrent(second))
    }

    func test_gate_tokensAreUniqueUnderConcurrentBegin() {
        let gate = RequestGenerationGate()
        let tokens = SnippetsPresetsLockedBox<[Int]>([])
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            let token = gate.begin()
            tokens.mutate { $0.append(token) }
        }
        let all = tokens.get()
        XCTAssertEqual(Set(all).count, 200)
        XCTAssertEqual(all.filter { gate.isCurrent($0) }.count, 1, "актуален ровно один — последний выданный")
    }

    func test_ioState_gatesOfVariantsAreIndependent() {
        let io = SettingsListIOState()
        let geminiToken = io.snippetsGate(isClaudeDesign: false).begin()
        _ = io.snippetsGate(isClaudeDesign: true).begin()
        XCTAssertTrue(io.snippetsGate(isClaudeDesign: false).isCurrent(geminiToken),
                      "запрос другого варианта карточки не должен обесценивать этот")
        let presetToken = io.presetsGate(isClaudeDesign: false).begin()
        _ = io.snippetsGate(isClaudeDesign: false).begin()
        XCTAssertTrue(io.presetsGate(isClaudeDesign: false).isCurrent(presetToken),
                      "поколения сниппетов и пресетов не связаны")
    }

    // SN-03 / CP-03: очереди последовательные и сохраняют порядок

    func test_ioQueues_areSerialAndKeepSubmissionOrder() {
        let io = SettingsListIOState()
        for queue in [io.snippetsQueue, io.presetsQueue] {
            let order = SnippetsPresetsLockedBox<[Int]>([])
            let running = SnippetsPresetsCounter()
            for index in 0..<20 {
                queue.async {
                    _ = running.next()
                    Thread.sleep(forTimeInterval: 0.002)
                    order.mutate { $0.append(index) }
                    running.leave()
                }
            }
            queue.sync {}
            XCTAssertEqual(order.get(), Array(0..<20), "операции обязаны выполняться в порядке постановки")
            XCTAssertEqual(running.peak, 1, "две операции карточки не должны идти одновременно")
        }
    }

    // SN-08: текст подстановки как введён

    func test_normalize_trimsTriggerButKeepsExpansionVerbatim() {
        let result = TextSnippetInput.normalize(trigger: "  sig  ", text: "  --\n  Pablo  ")
        XCTAssertEqual(result, TextSnippetInput.Normalized(trigger: "sig", expansion: "  --\n  Pablo  "))
    }

    func test_normalize_keepsTrailingSpaceOfExpansion() {
        let result = TextSnippetInput.normalize(trigger: "bye", text: "С уважением, ")
        XCTAssertEqual(result?.expansion, "С уважением, ")
    }

    func test_normalize_rejectsEmptyTriggerAndBlankText() {
        XCTAssertNil(TextSnippetInput.normalize(trigger: "   ", text: "text"))
        XCTAssertNil(TextSnippetInput.normalize(trigger: "", text: "text"))
        XCTAssertNil(TextSnippetInput.normalize(trigger: "sig", text: ""))
        XCTAssertNil(TextSnippetInput.normalize(trigger: "sig", text: "   \n\t "))
    }

    // CP-03: ошибка чтения ≠ «пресетов нет»

    func test_parseList_validListIsParsed() throws {
        let response = presetsListResponse(["Alpha", "Beta"])
        let parsed = try XCTUnwrap(ConfigPresetData.parseList(response))
        XCTAssertEqual(parsed.map(\.name), ["Alpha", "Beta"])
        XCTAssertFalse(parsed[0].builtin)
        XCTAssertEqual(parsed[0].settingsPatch["quality_profile"] as? String, "fast")
    }

    func test_parseList_unusableResponseIsNilNotEmpty() {
        XCTAssertNil(ConfigPresetData.parseList([:]))
        XCTAssertNil(ConfigPresetData.parseList(["ok": true]))
        XCTAssertNil(ConfigPresetData.parseList(["result": [:] as [String: Any]]))
        XCTAssertNil(ConfigPresetData.parseList(["result": ["presets": "oops"]]))
    }

    func test_parseList_emptyArrayIsLoadedEmptyList() throws {
        let parsed = try XCTUnwrap(ConfigPresetData.parseList(["result": ["presets": [] as [[String: Any]]]]))
        XCTAssertTrue(parsed.isEmpty)
    }

    func test_parseList_dropsEntriesWithoutNameOrPatch() throws {
        let raw: [[String: Any]] = [
            ["name": "Ok", "settings_patch": ["k": 1]],
            ["description": "нет имени", "settings_patch": ["k": 1]],
            ["name": "НетПатча"],
        ]
        let parsed = try XCTUnwrap(ConfigPresetData.parseList(["result": ["presets": raw]]))
        XCTAssertEqual(parsed.map(\.name), ["Ok"])
    }
}

// MARK: - 2. Реальный контроллер без окна и без живого IPC

@MainActor
final class SnippetsPresetsControllerTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
        }
    }

    /// Собирает контроллер БЕЗ настоящего IPC и без экранных эффектов.
    /// Инициализатор панели сам строит секции и ставит начальные загрузки списков; они стартуют
    /// на настоящем `IPCClient("/unused")` и падают, а ошибка загрузки сниппетов показала бы
    /// реальный тост (NSPanel). Поэтому сразу, в том же обороте main (до любого await), ставим
    /// тихий шов и перебиваем эти загрузки новыми запросами: их результат устарел по токену
    /// поколения и на UI не применяется. Тест после этого ставит свой шов до построения секций.
    private func makeController() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/unused", socketProvider: SnippetsPresetsIdleProvider())
        let controller = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        controller.settingsListIO.callOverride = { method, _ in
            switch method {
            case "list_text_snippets": return snippetsListResponse([])
            case "list_config_presets": return presetsListResponse([])
            default: throw IPCError.invalidResponse
            }
        }
        for claudeDesign in [false, true] {
            controller.fetchAndRebuildTextSnippetsList(isClaudeDesign: claudeDesign)
            controller.fetchAndRebuildConfigPresetsCard(isClaudeDesign: claudeDesign)
        }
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

    private func importButton(in root: NSView) -> NSButton? {
        descendants(of: root)
            .compactMap { $0 as? NSButton }
            .first { $0.title.hasPrefix("Импортировать") }
    }

    /// Сливает фоновые очереди карточек и их переходы на main (применение результата может
    /// ставить в очередь следующий запрос, поэтому несколько кругов).
    private func settle(_ controller: HistoryPanelController) async {
        let io = controller.settingsListIO
        for _ in 0..<3 {
            io.snippetsQueue.sync {}
            io.presetsQueue.sync {}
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

    // SN-03 + SN-08: remove, затем add того же триггера доходят до backend в порядке кликов,
    // текст подстановки сохраняется без обрезки.

    func test_snippets_removeThenAddReachBackendInClickOrder_andKeepExactText() async throws {
        let controller = makeController()

        let backend = SnippetsPresetsLockedBox<[String: String]>(["sig": "old"])
        let finishedMutations = SnippetsPresetsCounter()
        controller.settingsListIO.callOverride = { method, params in
            switch method {
            case "remove_text_snippet":
                // Медленное удаление: на конкурентной очереди add обогнал бы его.
                Thread.sleep(forTimeInterval: 0.3)
                let trigger = params["trigger"] as? String ?? ""
                backend.mutate { $0.removeValue(forKey: trigger) }
                _ = finishedMutations.next()
                return ["ok": true, "result": ["ok": true]]
            case "add_text_snippet":
                let trigger = params["trigger"] as? String ?? ""
                let expansion = params["expansion"] as? String ?? ""
                backend.mutate { $0[trigger] = expansion }
                _ = finishedMutations.next()
                return ["ok": true, "result": ["ok": true]]
            case "list_text_snippets":
                let snapshot = backend.get()
                let list: [[String: Any]] = snapshot.keys.sorted().map { key in
                    ["trigger": key, "expansion": snapshot[key] ?? ""]
                }
                return ["ok": true, "result": ["ok": true, "snippets": list]]
            default:
                throw IPCError.invalidResponse
            }
        }

        // Шов уже стоит: начальная загрузка новой секции идёт через него, а не через настоящий IPC.
        let section = controller.buildTextSnippetsSection()
        let triggerField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Триггер"))
        let expansionField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Текст"))
        let removeButton = NSButton()
        removeButton.identifier = NSUserInterfaceItemIdentifier("sig")
        controller.onRemoveTextSnippet(removeButton)
        triggerField.stringValue = "  sig  "
        expansionField.stringValue = "  Pablo\n"
        controller.onAddTextSnippet(NSButton())

        let done = await waitUntil { finishedMutations.value == 2 }
        XCTAssertTrue(done, "обе мутации должны дойти до backend")
        await settle(controller)

        XCTAssertEqual(backend.get()["sig"], "  Pablo\n",
                       "add после remove обязан остаться: порядок кликов = порядок на backend; текст без обрезки")
    }

    // SN-04: устаревший ответ списка не применяется.
    //
    // Последовательная очередь доставляет ответы в порядке запросов, поэтому «ответ 2 раньше ответа 1»
    // без правки прод-кода не воспроизвести. Различает наличие проверки поколения другое наблюдение:
    // пока второй запрос завис в IPC (ворота-семафор), ответ ПЕРВОГО уже дошёл до main. Без
    // `gate.isCurrent(token)` он был бы применён (промежуточный список виден), с проверкой — нет.

    func test_snippets_supersededListResponseIsNeverApplied() async throws {
        let controller = makeController()
        let release = DispatchSemaphore(value: 0)
        let listCalls = SnippetsPresetsCounter()
        let secondStarted = SnippetsPresetsCounter()
        let finishedCalls = SnippetsPresetsCounter()
        controller.settingsListIO.callOverride = { method, _ in
            guard method == "list_text_snippets" else { throw IPCError.invalidResponse }
            let number = listCalls.next()
            if number == 1 {
                _ = finishedCalls.next()
                return snippetsListResponse(["SnippetOld"])
            }
            _ = secondStarted.next()
            _ = release.wait(timeout: .now() + 10)
            _ = finishedCalls.next()
            return snippetsListResponse(["SnippetNew"])
        }

        let section = controller.buildTextSnippetsSection()   // запрос 1: ответ приходит сразу
        controller.fetchAndRebuildTextSnippetsList(isClaudeDesign: false)   // запрос 2: завис до release

        // Запрос 2 стартует на очереди только после того, как блок запроса 1 целиком выполнен
        // (включая постановку его применения на main) — дальше достаточно прохода через main.
        let started = await waitUntil { secondStarted.value == 1 }
        XCTAssertTrue(started)
        await mainBarrier()
        XCTAssertFalse(labels(in: section).contains("[SnippetOld]"),
                       "SN-04: ответ устаревшего запроса не должен попадать на экран")

        release.signal()
        let done = await waitUntil { finishedCalls.value == 2 }
        XCTAssertTrue(done)
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("[SnippetNew]"), "актуальный список должен быть показан")
    }

    // CP-03: то же для пресетов.

    func test_presets_supersededListResponseIsNeverApplied() async throws {
        let controller = makeController()
        let release = DispatchSemaphore(value: 0)
        let listCalls = SnippetsPresetsCounter()
        let secondStarted = SnippetsPresetsCounter()
        let finishedCalls = SnippetsPresetsCounter()
        controller.settingsListIO.callOverride = { method, _ in
            guard method == "list_config_presets" else { throw IPCError.invalidResponse }
            let number = listCalls.next()
            if number == 1 {
                _ = finishedCalls.next()
                return presetsListResponse(["PresetOld"])
            }
            _ = secondStarted.next()
            _ = release.wait(timeout: .now() + 10)
            _ = finishedCalls.next()
            return presetsListResponse(["PresetNew"])
        }

        let section = controller.buildConfigPresetsSection()   // запрос 1: ответ приходит сразу
        controller.fetchAndRebuildConfigPresetsCard(isClaudeDesign: false)   // запрос 2: завис до release

        let started = await waitUntil { secondStarted.value == 1 }
        XCTAssertTrue(started)
        await mainBarrier()
        XCTAssertFalse(labels(in: section).contains("PresetOld"),
                       "CP-03: ответ устаревшего запроса не должен попадать на экран")

        release.signal()
        let done = await waitUntil { finishedCalls.value == 2 }
        XCTAssertTrue(done)
        await settle(controller)
        XCTAssertTrue(labels(in: section).contains("PresetNew"), "актуальный список должен быть показан")
    }

    // CP-04: перестройка карточки не уничтожает черновик формы создания.

    func test_presets_rebuildKeepsCreateFormAndItsDraft() async throws {
        for claudeDesign in [false, true] {
            let controller = makeController()
            controller.settingsListIO.callOverride = { method, _ in
                guard method == "list_config_presets" else { throw IPCError.invalidResponse }
                return presetsListResponse(["PresetKeep"])
            }

            let section = claudeDesign
                ? controller.cdBuildConfigPresetsSection()
                : controller.buildConfigPresetsSection()
            let formAppeared = await waitUntil { findField(in: section, placeholderPrefix: "Имя пресета") != nil }
            XCTAssertTrue(formAppeared, "форма создания появляется после первой загрузки списка")
            let nameField = try XCTUnwrap(findField(in: section, placeholderPrefix: "Имя пресета"))
            nameField.stringValue = "draftB"
            let importBefore = importButton(in: section)
            XCTAssertNotNil(importBefore)

            controller.fetchAndRebuildConfigPresetsCard(isClaudeDesign: claudeDesign)
            let rebuilt = await waitUntil {
                guard let current = importButton(in: section) else { return false }
                return current !== importBefore
            }
            XCTAssertTrue(rebuilt, "список должен быть перестроен (кнопка импорта пересоздана)")
            await settle(controller)

            XCTAssertTrue(findField(in: section, placeholderPrefix: "Имя пресета") === nameField,
                          "поле имени не должно быть пересоздано (claudeDesign=\(claudeDesign))")
            XCTAssertTrue(nameField.isDescendant(of: section))
            XCTAssertEqual(nameField.stringValue, "draftB", "черновик обязан пережить перестройку")
        }
    }
}

// MARK: - 3. Source-контракты

final class SnippetsPresetsSourceContractTests: XCTestCase {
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

    func test_snippets_ipcRunsOnSerialQueue_notGlobalConcurrent() throws {
        let src = try source("HistoryPanelController+TextSnippets.swift")
        for marker in ["private func addSnippetIPC", "private func removeSnippetIPC", "func fetchAndRebuildTextSnippetsList"] {
            let fn = try body(of: marker, in: src)
            XCTAssertTrue(fn.contains("io.snippetsQueue.async"), "SN-03: \(marker) обязан идти через последовательную очередь")
            XCTAssertFalse(fn.contains("DispatchQueue.global"), "SN-03: \(marker) не должен уходить на конкурентную очередь")
            XCTAssertFalse(fn.contains("ipc.call("), "\(marker): IPC идёт через подменяемый шов ipcCall")
        }
    }

    func test_snippetList_appliesOnlyLatestGeneration() throws {
        let src = try source("HistoryPanelController+TextSnippets.swift")
        let fn = try body(of: "func fetchAndRebuildTextSnippetsList", in: src)
        XCTAssertTrue(fn.contains("let token = gate.begin()"))
        XCTAssertTrue(fn.contains("guard gate.isCurrent(token) else { return }"))
        assertOrdered(fn, "gate.isCurrent(token)", before: "BackendToast.shared.show",
                      "SN-04: запоздалая ошибка не должна показывать тост")
        assertOrdered(fn, "gate.isCurrent(token)", before: "rebuildCDTextSnippetsList",
                      "SN-04: запоздалый список не должен перестраивать карточку")
        assertOrdered(fn, "gate.isCurrent(token)", before: "markSnippetsListUnavailableIfStillLoading",
                      "SN-04: запоздалая ошибка не должна менять надпись карточки")
    }

    func test_snippetAdd_sendsExpansionVerbatim() throws {
        let src = try source("HistoryPanelController+TextSnippets.swift")
        let fn = try body(of: "private func addSnippetIPC", in: src)
        XCTAssertTrue(fn.contains("TextSnippetInput.normalize(trigger: trigger, text: text)"))
        XCTAssertTrue(fn.contains("\"expansion\": input.expansion"))
        XCTAssertFalse(fn.contains("trimmingCharacters"), "SN-08: текст подстановки не обрезается")
    }

    func test_presets_ipcRunsOnSerialQueue_notGlobalConcurrent() throws {
        let src = try source("HistoryPanelController+ConfigPresets.swift")
        for marker in ["func fetchAndRebuildConfigPresetsCard", "private func deleteConfigPreset",
                       "private func createConfigPresetFromCurrent", "private func presentImportOpenPanel"] {
            let fn = try body(of: marker, in: src)
            XCTAssertTrue(fn.contains("io.presetsQueue.async"), "CP-03: \(marker) обязан идти через последовательную очередь")
            XCTAssertFalse(fn.contains("DispatchQueue.global"), "CP-03: \(marker) не должен уходить на конкурентную очередь")
            XCTAssertFalse(fn.contains("ipc.call("), "\(marker): IPC идёт через подменяемый шов ipcCall")
        }
    }

    func test_presetList_appliesOnlyLatestGeneration_andErrorDoesNotBecomeEmptyList() throws {
        let src = try source("HistoryPanelController+ConfigPresets.swift")
        let fn = try body(of: "func fetchAndRebuildConfigPresetsCard", in: src)
        XCTAssertTrue(fn.contains("let token = gate.begin()"))
        XCTAssertTrue(fn.contains("guard gate.isCurrent(token) else { return }"))
        assertOrdered(fn, "gate.isCurrent(token)", before: "applyLoadedConfigPresets",
                      "CP-03: запоздалый ответ не применяется")
        XCTAssertFalse(fn.contains("presets = []"), "ошибка чтения не должна превращаться в пустой список")
        XCTAssertTrue(fn.contains("presets = nil"))

        let apply = try body(of: "private func applyLoadedConfigPresets", in: src)
        // при уже показанном списке ошибка оставляет его: тост и return раньше, чем rebuild(presets: [])
        assertOrdered(apply, "Не удалось обновить список пресетов", before: "rebuildGeminiConfigPresetsCard(presets: [])",
                      "ошибка при показанном списке не должна затирать его заглушкой")
        assertOrdered(apply, "Не удалось обновить список пресетов", before: "rebuildCDConfigPresetsCard(presets: [])",
                      "ошибка при показанном списке не должна затирать его заглушкой")
    }

    func test_presetRebuild_reusesCreateForm() throws {
        let src = try source("HistoryPanelController+ConfigPresets.swift")
        XCTAssertTrue(src.contains("existingForm ?? makeGeminiCreateForm()"), "CP-04 (Gemini)")
        XCTAssertTrue(src.contains("existingForm ?? makeCDCreateForm()"), "CP-04 (CD)")
        XCTAssertFalse(src.contains("addArrangedSubview(makeGeminiCreateForm())"))
        XCTAssertFalse(src.contains("addArrangedSubview(makeCDCreateForm())"))
    }

    func test_presetCreate_clearsFieldsOnlyIfUnchanged_andOnlyOnSuccess() throws {
        let src = try source("HistoryPanelController+ConfigPresets.swift")
        let fn = try body(of: "private func createConfigPresetFromCurrent", in: src)
        XCTAssertTrue(fn.contains("submitted: submittedName"))
        XCTAssertTrue(fn.contains("submitted: submittedDescription"))
        XCTAssertFalse(fn.contains("descField?.stringValue = \"\""), "CP-04: очистка поля описания только через shouldClear")
        // очистка — внутри ветки success, до ветки ошибки
        assertOrdered(fn, "DraftFieldClearing.shouldClear", before: "Не удалось создать пресет",
                      "CP-04: на ошибке поля не очищаются")
    }
}
