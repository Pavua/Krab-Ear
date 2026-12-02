/*
 HistoryPanelController+History.swift
 Расширение: обработчики действий истории, пагинация, экспорт/импорт,
 фильтрация, вспомогательные методы отображения.
*/

import AppKit
import Foundation
import UniformTypeIdentifiers

/// K3/EAR-01: исход загрузки страницы истории. `stale` — выборка сменилась (loadInitial),
/// ответ отброшен и состояние панели не менялось; `failed` — IPC-сбой или битый ответ.
enum HistoryPageOutcome: Equatable, Sendable {
    case loaded
    case failed
    case stale
}

/// K3/EAR-06: итог удаления записей. `failedIDs` — подтверждённый отказ: backend ответил
/// `deleted: false` / `ok: false`, либо запрос не был доставлен; `incompleteIDs` — запись
/// удалена, но каскад (семантический индекс и т.п.) очищен не полностью; `unknownIDs` —
/// запрос мог дойти, но подтверждения нет (таймаут, обрыв чтения, ответ без `deleted`):
/// это ни успех, ни отказ, и мутацию автоматически не повторяем.
struct HistoryDeleteOutcome: Equatable, Sendable {
    var failedIDs: [String] = []
    var incompleteIDs: [String] = []
    var unknownIDs: [String] = []
}

extension HistoryPanelController {

    // MARK: - Pagination

    /// Кнопки пагинации доступны, только если есть куда листать и ничего не грузится.
    func refreshHistoryPagingButtons() {
        let enabled = nextCursor != nil && !historyPageInFlight && !historyLoadAllActive
        loadMoreButton.isEnabled = enabled
        loadAllButton.isEnabled = enabled
    }

    @objc func onLoadMore() {
        guard let cursor = nextCursor else {
            updateHistoryStatusLabel()
            return
        }
        // K3/EAR-03: второй запрос с тем же курсором дал бы дубли строк и откат курсора.
        guard !historyPageInFlight, !historyLoadAllActive else { return }
        let pageSize = settingsProvider().historyPageSize
        if currentQuery.isEmpty {
            appendPageAsync(
                method: "get_history_page",
                params: buildHistoryQueryParams(cursor: cursor, limit: pageSize),
                generation: historyLoadGeneration,
                completion: nil
            )
        } else {
            var params = buildHistoryQueryParams(cursor: cursor, limit: pageSize)
            params["query"] = currentQuery
            appendPageAsync(method: "search_history", params: params, generation: historyLoadGeneration, completion: nil)
        }
    }

    /// Загружает все доступные страницы по chain. Раньше блокировал main thread
    /// в while-loop с sync IPC (до 120 sync calls × до 5 сек каждый = AppHang).
    /// Теперь — recursive async chain: каждая следующая страница load'ится после
    /// completion предыдущей. UI остаётся responsive; user видит progressive
    /// заполнение таблицы.
    @objc func onLoadAll() {
        // K3/EAR-01/03: одна цепочка и один запрос за раз.
        guard nextCursor != nil, !historyLoadAllActive, !historyPageInFlight else { return }
        historyLoadAllActive = true
        refreshHistoryPagingButtons()
        loadAllPagesRecursive(remaining: 120, generation: historyLoadGeneration)
    }

    /// Завершает цепочку «Загрузить всё», если она ещё принадлежит текущей выборке.
    /// После loadInitial флаги уже сброшены, а новая цепочка могла начаться — не трогаем.
    private func finishLoadAll(generation: Int) {
        guard historyLoadGeneration == generation else { return }
        historyLoadAllActive = false
        refreshHistoryPagingButtons()
    }

    /// Поколение фиксируется один раз в `onLoadAll`: смена фильтра/поиска обрывает цепочку, и она
    /// не дозагружает чужую выборку. Ошибка страницы обрывает цепочку: курсор при сбое не меняется,
    /// повтор запросил бы ту же страницу до лимита (раньше — 120 раз и ложный алерт про лимит).
    private func loadAllPagesRecursive(remaining: Int, generation: Int) {
        guard historyLoadGeneration == generation else { return }
        guard let cursor = nextCursor else {
            finishLoadAll(generation: generation)
            return
        }
        guard remaining > 0 else {
            finishLoadAll(generation: generation)
            showInfoAlert(
                title: "История",
                body: "Загружен лимит страниц за один проход. Сузьте фильтр или повторите действие."
            )
            return
        }
        let pageSize = settingsProvider().historyPageSize
        let method: String
        let params: [String: Any]
        if currentQuery.isEmpty {
            method = "get_history_page"
            params = buildHistoryQueryParams(cursor: cursor, limit: pageSize)
        } else {
            var p = buildHistoryQueryParams(cursor: cursor, limit: pageSize)
            p["query"] = currentQuery
            method = "search_history"
            params = p
        }
        appendPageAsync(method: method, params: params, generation: generation) { [weak self] outcome in
            guard let self = self else { return }
            switch outcome {
            case .loaded:
                self.loadAllPagesRecursive(remaining: remaining - 1, generation: generation)
            case .failed:
                // Статус «Не удалось загрузить…» уже выставил appendPageAsync.
                self.finishLoadAll(generation: generation)
            case .stale:
                break
            }
        }
    }

    @objc func onJumpToLatest() {
        guard !items.isEmpty else { return }
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.scrollRowToVisible(0)
    }

    // MARK: - Copy / Paste actions

    @objc func onCopy() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }
        let text = items[selected].text
        panelClipboard.copy(text)
    }

    @objc func onPasteSelected() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }
        onPasteHistoryItem(items[selected])
    }

    @objc func onCopyOriginal() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }
        let item = items[selected]
        let text = item.sourceText.isEmpty ? item.text : item.sourceText
        panelClipboard.copy(text)
    }

    @objc func onCopyTranslation() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }
        let item = items[selected]
        let text = item.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            showInfoAlert(title: "Копирование перевода", body: "Для этой записи перевод отсутствует.")
            return
        }
        panelClipboard.copy(text)
    }

    // MARK: - Export / Import

    /// Контекст фиксируется до рендера/SavePanel, а запись проверяется после callback.
    func preparePlaintextExport(
        sink: PlaintextExportSink,
        then: @escaping (PlaintextExportCoordinator.Ticket) -> Void
    ) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = try await self.plaintextExportCoordinator.prepare(sink: sink) { [weak self] in
                    guard let self else { return false }
                    return await presentPlaintextExportConsent(for: self.window)
                }
                then(ticket)
            } catch PlaintextExportCoordinator.Failure.cancelled {
                return
            } catch {
                self.showInfoAlert(title: "Экспорт", body: PlaintextExportCoordinator.errorMessage(error))
            }
        }
    }

    /// Одна неизменяемая строка и один путь на одноразовый ticket; внутри writer нет await.
    func writePlaintextExport(
        ticket: PlaintextExportCoordinator.Ticket,
        content: String,
        to url: URL,
        didSave: @escaping () -> Void
    ) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.plaintextExportCoordinator.perform(ticket) {
                    try PrivateFileWriter.write(content, to: url)
                }
                didSave()
            } catch {
                self.showInfoAlert(title: "Экспорт", body: PlaintextExportCoordinator.errorMessage(error))
            }
        }
    }

    @objc func onExportHistory() {
        guard !items.isEmpty else {
            showInfoAlert(title: "Экспорт истории", body: "История пуста, экспортировать нечего.")
            return
        }
        preparePlaintextExport(sink: .historyMarkdown) { [weak self] ticket in
            guard let self else { return }
            let content = self.buildHistoryMarkdownExport()
            let count = self.items.count
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = "krab_ear_history_\(formatter.string(from: Date())).md"
            panel.allowedContentTypes = [.plainText]
            panel.title = "Сохранить экспорт истории"
            panel.prompt = "Сохранить"

            // Вторая операция удерживает тот же контекст, но требует своей проверки.
            let backendTicket: PlaintextExportCoordinator.BackendTicket
            do {
                backendTicket = try self.plaintextExportCoordinator.deriveBackendTicket(
                    from: ticket, method: .exportHistoryMarkdown
                )
            } catch {
                self.showInfoAlert(title: "Экспорт истории", body: PlaintextExportCoordinator.errorMessage(error))
                return
            }
            presentPanelSheet(panel, for: self.window) { [weak self] response in
                guard let self, response == .OK, let outputURL = panel.url else { return }
                self.writePlaintextExport(ticket: ticket, content: content, to: outputURL) { [weak self] in
                    guard let self else { return }
                    self.showInfoAlert(
                        title: "Экспорт истории",
                        body: "Сохранено записей: \(count)\n\(outputURL.path)"
                    )
                    Task { [weak self] in
                        guard let self else { return }
                        do {
                            let result = try await self.plaintextExportCoordinator.performBackend(
                                backendTicket, params: ["format": "md", "save_to_file": true]
                            )
                            guard let serverPath = result["path"] as? String else {
                                self.showInfoAlert(title: "Экспорт истории", body: "Локальный файл сохранён. Серверная копия не подтверждена.")
                                return
                            }
                            self.notificationService.notify(title: "Krab Ear", body: "Серверная копия: \(serverPath)")
                        } catch {
                            self.showInfoAlert(
                                title: "Экспорт истории",
                                body: "Локальный файл сохранён. Серверная копия не подтверждена. " + PlaintextExportCoordinator.errorMessage(error)
                            )
                        }
                    }
                }
            }
        }
    }

    @objc func onExportHistoryNdjson() {
        guard !items.isEmpty else {
            showInfoAlert(title: "Экспорт NDJSON", body: "История пуста, экспортировать нечего.")
            return
        }
        preparePlaintextExport(sink: .historyNDJSON) { [weak self] ticket in
            guard let self else { return }
            let content = self.buildHistoryNdjsonExport()
            let count = self.items.count
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = "krab_ear_history_\(formatter.string(from: Date())).ndjson"
            panel.allowedContentTypes = [.json]
            panel.title = "Сохранить экспорт NDJSON"
            panel.prompt = "Сохранить"
            presentPanelSheet(panel, for: self.window) { [weak self] response in
                guard let self, response == .OK, let outputURL = panel.url else { return }
                self.writePlaintextExport(ticket: ticket, content: content, to: outputURL) { [weak self] in
                    self?.showInfoAlert(title: "Экспорт NDJSON", body: "Сохранено записей: \(count)\n\(outputURL.path)")
                }
            }
        }
    }

    @objc func onImportHistoryNdjson() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Выберите NDJSON-файл истории"
        panel.prompt = "Импортировать"

        presentPanelSheet(panel, for: self.window) { [weak self] resp in
            guard let self, resp == .OK, let inputURL = panel.url else { return }
            let inputPath = inputURL.path

            let ipcClient = self.ipcClient
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard
                    let response = try? ipcClient.call(
                        method: "import_history_ndjson",
                        params: ["path": inputPath]
                    ),
                    let result = response["result"] as? [String: Any]
                else {
                    DispatchQueue.main.async {
                        self?.showInfoAlert(title: "Импорт NDJSON", body: "Ошибка при импорте файла.")
                    }
                    return
                }

                let imported = (result["imported"] as? Int) ?? 0
                let skipped = (result["skipped"] as? Int) ?? 0
                let errors = (result["errors"] as? Int) ?? 0
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.loadInitial()
                    self.showInfoAlert(
                        title: "Импорт NDJSON",
                        body: "Импортировано: \(imported)\nПропущено дублей: \(skipped)\nОшибок: \(errors)"
                    )
                }
            }
        }
    }

    // MARK: - Retranslate / Summarize

    @objc func onRetranslateSelected() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }

        let item = items[selected]
        let sourceText = item.sourceText.isEmpty ? item.text : item.sourceText
        let cleanSource = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSource.isEmpty else {
            showInfoAlert(title: "Повторить перевод", body: "У выбранной записи нет исходного текста.")
            return
        }

        let targetMode: String
        switch translationSelector.indexOfSelectedItem {
        case 1:
            targetMode = "ru_to_es"
        case 2:
            targetMode = "es_to_ru"
        case 3:
            targetMode = "en_to_ru"
        case 4:
            targetMode = "auto"
        case 5:
            targetMode = "bilingual_ru_es"
        case 6:
            targetMode = "auto_to_ru"
        default:
            targetMode = "off"
        }

        guard targetMode != "off" else {
            showInfoAlert(title: "Повторить перевод", body: "Выберите режим перевода отличный от Off.")
            return
        }

        let providerSettings = settingsProvider()
        let translationStyle = providerSettings.translationStyle
        let networkMode = providerSettings.networkMode
        let shouldPasteTranslated = translateAndPasteButton.state == .on

        let ipcClient = self.ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard
                let translateResponse = try? ipcClient.call(
                    method: "translate_text",
                    params: [
                        "text": cleanSource,
                        "translation_mode": targetMode,
                        "translation_style": translationStyle,
                        "network_mode": networkMode,
                    ]
                ),
                let translateResult = translateResponse["result"] as? [String: Any]
            else {
                DispatchQueue.main.async {
                    self?.showInfoAlert(title: "Повторить перевод", body: "Не удалось выполнить перевод.")
                }
                return
            }

            let status = (translateResult["status"] as? String) ?? "unknown"
            let translatedText = ((translateResult["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if status != "ok" || translatedText.isEmpty {
                DispatchQueue.main.async {
                    self?.showInfoAlert(title: "Повторить перевод", body: "Перевод недоступен: \(status).")
                }
                return
            }

            let newText = shouldPasteTranslated ? translatedText : cleanSource
            let engine = (translateResult["engine"] as? String) ?? ""
            let sourceLang = (translateResult["source_lang"] as? String) ?? ""
            let targetLang = (translateResult["target_lang"] as? String) ?? ""

            // M06-08: статус записи проверяем — ошибка сохранения не должна выглядеть как успех.
            let addResult: [String: Any]? = try? ipcClient.call(
                method: "add_history_item",
                params: [
                    "text": newText,
                    "paste_status": "failed",
                    "source_text": cleanSource,
                    "translated_text": translatedText,
                    "translation_mode": targetMode,
                    "translation_status": status,
                    "translation_engine": engine,
                    "source_lang": sourceLang,
                    "target_lang": targetLang,
                ]
            )
            let resultDict = addResult?["result"] as? [String: Any]
            // Контракт бэкенда: handle_add_history_item возвращает item.to_dict() —
            // подтверждение сохранения = непустой id записи; явный ok==false — отказ.
            let addedID = resultDict?["id"] as? String
            let addedOk = resultDict?["ok"] as? Bool != false && addedID?.isEmpty == false

            DispatchQueue.main.async {
                guard let self = self else { return }
                if addedOk {
                    self.loadInitial()
                    self.showInfoAlert(
                        title: "Повторить перевод",
                        body: "Готово. Создана новая запись истории с обновлённым переводом."
                    )
                } else {
                    self.showInfoAlert(
                        title: "Повторить перевод",
                        body: "Не удалось сохранить новую запись истории (ошибка сохранения). Попробуйте повторить."
                    )
                }
            }
        }
    }

    @objc func onSummarizeSelected() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }
        let item = items[selected]
        let source = item.sourceText.isEmpty ? item.text : item.sourceText
        let cleanSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSource.isEmpty else {
            showInfoAlert(title: "Summary", body: "У выбранной записи пустой текст.")
            return
        }

        let ipcClient = self.ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard
                let response = try? ipcClient.call(
                    method: "summarize_text",
                    params: [
                        "text": cleanSource,
                        "mode": "summary_short",
                        "max_points": 4,
                    ]
                ),
                let result = response["result"] as? [String: Any]
            else {
                DispatchQueue.main.async {
                    self?.showInfoAlert(title: "Summary", body: "Не удалось построить summary.")
                }
                return
            }
            let summary = (result["summary"] as? String) ?? ""
            let bullets = (result["bullets"] as? [String]) ?? []
            let bulletText = bullets.isEmpty ? "- (нет пунктов)" : bullets.prefix(6).map { "- \($0)" }.joined(separator: "\n")
            let text = """
            \(summary.isEmpty ? "—" : summary)

            Пункты:
            \(bulletText)
            """
            DispatchQueue.main.async {
                guard let self else { return }
                // Итог записи показывается в самом окне summary — отдельный тост не нужен.
                let copied = self.panelClipboard.write(text)
                self.showInfoAlert(title: "Summary", body: PanelClipboard.summaryAlertBody(text: text, copied: copied))
            }
        }
    }

    // MARK: - Delete / Compact / Transcripts

    @objc func onDelete() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else { return }
        let item = items[selected]
        let itemID = item.id

        // UI update sync — пользователь видит мгновенный эффект.
        items.remove(at: selected)
        tableView.reloadData()

        // IPC удаление — на background, не блокирует UI. K3/EAR-06: отказ не глотаем —
        // список перечитывается (запись вернётся) и пользователь видит причину.
        deleteHistoryItemsAsync(ids: [itemID]) { [weak self] outcome in
            self?.reportHistoryDeleteOutcome(outcome, requested: 1)
        }
    }

    /// K3/EAR-06: удаляет записи по одной на background, каждую ровно один раз. Успех — только
    /// `deleted: true` (`complete: false` — в `incompleteIDs`); отказ — `deleted: false`,
    /// `ok: false` или недоставленный запрос; неподтверждённый исход — в `unknownIDs`.
    func deleteHistoryItemsAsync(ids: [String], completion: @escaping @MainActor @Sendable (HistoryDeleteOutcome) -> Void) {
        let ipcClient = self.ipcClient
        let ipcOverride = self.historyIPCCall
        DispatchQueue.global(qos: .userInitiated).async {
            var outcome = HistoryDeleteOutcome()
            for id in ids {
                let params: [String: Any] = ["id": id]
                do {
                    let response: [String: Any]
                    if let ipcOverride {
                        response = try ipcOverride("delete_history_item", params)
                    } else {
                        response = try ipcClient.call(method: "delete_history_item", params: params)
                    }
                    let result = response["result"] as? [String: Any]
                    if (response["ok"] as? Bool) == false {
                        outcome.failedIDs.append(id)
                    } else {
                        switch result?["deleted"] as? Bool {
                        case true?:
                            if (result?["complete"] as? Bool) == false { outcome.incompleteIDs.append(id) }
                        case false?:
                            outcome.failedIDs.append(id)
                        case nil:
                            outcome.unknownIDs.append(id)
                        }
                    }
                } catch {
                    if HistoryPanelController.historyDeleteErrorIsUnknown(error) {
                        outcome.unknownIDs.append(id)
                    } else {
                        outcome.failedIDs.append(id)
                    }
                }
            }
            let summary = outcome
            DispatchQueue.main.async { completion(summary) }
        }
    }

    /// Ошибка после отправки запроса (запись/чтение/таймаут/битый ответ) — исход неизвестен:
    /// backend мог удалить запись. Ошибка до доставки и явный отказ backend — отказ.
    nonisolated static func historyDeleteErrorIsUnknown(_ error: Error) -> Bool {
        guard let ipcError = error as? IPCError else { return false }
        switch ipcError {
        case .writeFailed, .readFailed, .timeout, .invalidResponse:
            return true
        case .socketCreateFailed, .socketConnectFailed, .backendError:
            return false
        }
    }

    /// Текст итога удаления; nil — все записи удалены полностью, алерт не нужен.
    /// Отказ, частичный каскад и неизвестный исход перечисляются раздельно, даже в одном
    /// пакете. Про перечитывание говорим «перечитывается»: к моменту алерта оно не завершено.
    nonisolated static func historyDeleteOutcomeMessage(_ outcome: HistoryDeleteOutcome, requested: Int) -> String? {
        let failed = outcome.failedIDs.count
        let incomplete = outcome.incompleteIDs.count
        let unknown = outcome.unknownIDs.count
        guard failed + incomplete + unknown > 0 else { return nil }

        var lines: [String] = []
        let confirmed = max(0, requested - failed - unknown)
        if failed + unknown > 0 {
            lines.append("Подтверждено удаление: \(confirmed) из \(requested).")
        }
        if failed > 0 {
            lines.append("Backend не удалил: \(failed) (отказ или запись не найдена).")
        }
        if incomplete > 0 {
            lines.append("Удалены, но связанные данные (например семантический индекс) очищены не полностью: \(incomplete).")
        }
        if unknown > 0 {
            lines.append("Нет подтверждения от backend: \(unknown) — результат неизвестен, повтор не выполнялся.")
        }
        if failed + unknown > 0 {
            lines.append("Список перечитывается — проверьте записи в обновлённой истории.")
        }
        return lines.joined(separator: "\n")
    }

    /// Показывает итог удаления. Отказ или неизвестный исход — перечитываем выборку: строка,
    /// которую UI уже убрал, а backend оставил, вернётся на место. Мутацию не повторяем.
    func reportHistoryDeleteOutcome(_ outcome: HistoryDeleteOutcome, requested: Int) {
        guard let body = Self.historyDeleteOutcomeMessage(outcome, requested: requested) else { return }
        if !outcome.failedIDs.isEmpty || !outcome.unknownIDs.isEmpty {
            loadInitial()
        }
        showInfoAlert(title: "Удаление записей", body: body)
    }

    @objc func onCompact() {
        let ipcClient = self.ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? ipcClient.call(method: "compact_history", params: [:])
            if let result = response?["result"] as? [String: Any] {
                let reclaimed = (result["reclaimed_bytes"] as? Int) ?? 0
                let beforeBytes = (result["before_total_bytes"] as? Int) ?? 0
                let afterBytes = (result["after_total_bytes"] as? Int) ?? 0
                let beforeActive = (result["before_active_count"] as? Int) ?? 0
                let afterActive = (result["after_active_count"] as? Int) ?? 0
                let body = """
                Активных записей: \(beforeActive) -> \(afterActive)
                Размер: \(HistoryPanelController.formatBytes(beforeBytes)) -> \(HistoryPanelController.formatBytes(afterBytes))
                Освобождено: \(HistoryPanelController.formatBytes(max(0, reclaimed)))
                """
                DispatchQueue.main.async {
                    self?.showInfoAlert(title: "Оптимизация истории", body: body)
                }
            }
            DispatchQueue.main.async {
                self?.loadInitial()
            }
        }
    }

    @objc func onOpenTranscripts() {
        let transcriptsPath = NSString(string: "~/Library/Application Support/KrabEar/transcripts").expandingTildeInPath
        let url = URL(fileURLWithPath: transcriptsPath, isDirectory: true)
        // Create directory if needed
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    // MARK: - Apple Notes (Phase D.4)

    /// Отправляет выбранную запись истории в Apple Notes через IPC create_apple_note.
    @objc func onSendToAppleNotes() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else {
            showInfoAlert(title: "Apple Notes", body: "Выберите запись для отправки.")
            return
        }
        sendHistoryItemToAppleNotes(items[selected])
    }

    func sendHistoryItemToAppleNotes(_ item: HistoryItem) {
        let title = String(item.text.prefix(50))
        let body = item.text
        let ipcClient = self.ipcClient

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? ipcClient.call(
                method: "create_apple_note",
                params: ["title": title, "body": body, "folder": "Krab Ear"]
            )
            let result = response?["result"] as? [String: Any]

            DispatchQueue.main.async {
                guard let self else { return }
                let alert = NSAlert()
                if let ok = result?["ok"] as? Bool, ok {
                    alert.messageText = "Заметка создана"
                    alert.informativeText = "Открыть Apple Notes для просмотра."
                } else {
                    alert.messageText = "Ошибка отправки"
                    alert.informativeText = result?["error"] as? String ?? "unknown"
                }
                presentAlertSheet(alert, for: self.window) { _ in }
            }
        }
    }

    // MARK: - Apple Reminders (Phase D.4)

    /// Отправляет выбранную запись истории в Apple Reminders через IPC create_apple_reminder.
    @objc func onSendToReminders() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else {
            showInfoAlert(title: "Reminders", body: "Выберите запись для отправки.")
            return
        }
        sendHistoryItemToReminders(items[selected])
    }

    func sendHistoryItemToReminders(_ item: HistoryItem) {
        let title = String(item.text.prefix(60))
        let body = item.text
        let ipcClient = self.ipcClient

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? ipcClient.call(
                method: "create_apple_reminder",
                params: ["title": title, "body": body]
            )
            let result = response?["result"] as? [String: Any]

            DispatchQueue.main.async {
                guard let self else { return }
                let alert = NSAlert()
                if let ok = result?["ok"] as? Bool, ok {
                    alert.messageText = "Напоминание создано"
                    alert.informativeText = "Открыть Reminders для просмотра."
                } else {
                    alert.messageText = "Ошибка отправки"
                    alert.informativeText = result?["error"] as? String ?? "unknown"
                }
                presentAlertSheet(alert, for: self.window) { _ in }
            }
        }
    }

    // MARK: - Apple Calendar (Phase D.4)

    /// Создаёт событие в Apple Calendar из выбранной записи истории через IPC create_calendar_event.
    @objc func onCreateCalendarEvent() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else {
            showInfoAlert(title: "Календарь", body: "Выберите запись для создания события.")
            return
        }
        createCalendarEventFromHistoryItem(items[selected])
    }

    func createCalendarEventFromHistoryItem(_ item: HistoryItem) {
        let title = String(item.text.prefix(60))
        let notes = item.text

        // start_date = now + 1 hour.
        // Fix 1: use ISO-8601 with POSIX locale so the Python backend can parse it
        // locale-agnostically via datetime.strptime.  The old "MM/dd/yyyy HH:mm:ss"
        // format was injected verbatim into AppleScript `date "..."` which is
        // LOCALE-DEPENDENT and fails on ru_RU macOS (the primary target locale).
        let startDate = Date().addingTimeInterval(3600)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let startDateStr = formatter.string(from: startDate)

        let ipcClient = self.ipcClient

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let params: [String: Any] = [
                "title": title,
                "notes": notes,
                "start_date": startDateStr,
                "duration_minutes": 30
            ]
            let response = try? ipcClient.call(method: "create_calendar_event", params: params)
            let result = response?["result"] as? [String: Any]

            DispatchQueue.main.async {
                guard let self else { return }
                let alert = NSAlert()
                if let ok = result?["ok"] as? Bool, ok {
                    alert.messageText = "Событие создано"
                    alert.informativeText = "Событие добавлено в Календарь."
                } else {
                    alert.messageText = "Ошибка создания события"
                    alert.informativeText = result?["error"] as? String ?? "unknown"
                }
                presentAlertSheet(alert, for: self.window) { _ in }
            }
        }
    }

    // MARK: - iMessage (Phase D.4)

    /// Отправляет выбранную запись истории через iMessage.
    /// Показывает NSAlert с полем для ввода получателя, затем вызывает send_imessage IPC.
    @objc func onSendToImessage() {
        let selected = tableView.selectedRow
        guard selected >= 0, selected < items.count else {
            showInfoAlert(title: "iMessage", body: "Выберите запись для отправки.")
            return
        }
        sendHistoryItemToImessage(items[selected])
    }

    func sendHistoryItemToImessage(_ item: HistoryItem) {
        // Используем async Task чтобы не блокировать main thread через runModal()
        // (AppHang risk — KRAB-EAR-AGENT-E). showInputSheet возвращает nil при
        // отсутствии окна, вместо вызова blocking runModal без window.
        let capturedItem = item
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let recipient = await showInputSheet(
                window: self.window,
                title: "Отправить через iMessage",
                message: "Введите номер телефона, email или имя контакта:",
                placeholder: "+7 999 123-45-67 или email",
                confirmTitle: "Отправить"
            ) else { return }

            let trimmed = recipient.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                showInfoSheet(window: self.window, title: "iMessage", body: "Получатель не указан.")
                return
            }

            let body = capturedItem.text
            let ipcClient = self.ipcClient

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let params: [String: Any] = [
                    "recipient": trimmed,
                    "body": body,
                    "service": "iMessage"
                ]
                let ipcResponse = try? ipcClient.call(method: "send_imessage", params: params)
                let result = ipcResponse?["result"] as? [String: Any]

                DispatchQueue.main.async {
                    guard let self else { return }
                    if let ok = result?["ok"] as? Bool, ok {
                        showInfoSheet(
                            window: self.window,
                            title: "Сообщение отправлено",
                            body: "iMessage отправлен получателю \(trimmed)."
                        )
                    } else {
                        showInfoSheet(
                            window: self.window,
                            title: "Ошибка отправки",
                            body: result?["error"] as? String ?? "unknown"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Load / Append

    func loadInitial() {
        items = []
        nextCursor = nil
        // M06-03: инвалидируем предыдущие ответы — они не должны мешать новой выборке.
        historyLoadGeneration += 1
        let generation = historyLoadGeneration
        // K3: флаги прежней выборки (запрос в полёте, цепочка «Загрузить всё», ошибка,
        // восстановление) к новой не относятся; ответы старого поколения их уже не трогают.
        historyPageInFlight = false
        historyLoadAllActive = false
        historyLoadFailed = false
        isRecoveringHistoryFromFilters = false
        refreshHistoryPagingButtons()
        tableView.reloadData()
        jumpToLatestButton.isEnabled = false
        updateHistoryStatusLabel()
        // Последние результаты «Диктовки» не трогаем до ответа: иначе при каждом
        // обновлении истории мелькало бы пустое состояние. Обновит appendPageAsync.
        updateHistoryFiltersBadge()
        updateHistoryPreviewCard()

        let pageSize = settingsProvider().historyPageSize
        let hadActiveFilters = hasActiveHistoryFiltersOrQuery()
        let method: String
        let params: [String: Any]
        if currentQuery.isEmpty {
            method = "get_history_page"
            params = buildHistoryQueryParams(cursor: NSNull(), limit: pageSize)
        } else {
            var p = buildHistoryQueryParams(cursor: NSNull(), limit: pageSize)
            p["query"] = currentQuery
            method = "search_history"
            params = p
        }

        // recoverHistoryIfFiltersHideAllRows должен сработать ПОСЛЕ загрузки
        // первой страницы (раньше работал sync — race condition был скрыт).
        // Теперь зовём из completion callback после async appendPage.
        appendPageAsync(method: method, params: params, generation: generation) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .stale:
                // Новая выборка уже грузится сама — старый ответ ничего не меняет.
                return
            case .failed:
                // Первая загрузка не удалась — показываем ошибку с «Повторить» (статус истории
                // уже говорит об ошибке); уже показанные записи при сбое обновления не стираем.
                // Сбой не «пустой результат»: подсказку про фильтры (restore) не запускаем.
                if self.recentDictations.state == .loading {
                    self.recentDictations.apply(.error(message: "Не удалось загрузить последние записи"))
                }
            case .loaded:
                self.recoverHistoryIfFiltersHideAllRows(hadActiveFilters: hadActiveFilters, generation: generation)
            }
        }
    }

    /// Async-wrap для get_history_page / search_history IPC. Блокирующий sync IPC
    /// был последним unmitigated AppHang trigger в hot path (loadInitial, onLoadMore,
    /// onLoadAll вызывают его при каждой filter change / pagination). После этого
    /// PR — все основные UI flow non-blocking.
    ///
    /// `completion` вызывается на main thread с исходом (`loaded` / `failed` / `stale`).
    /// Nil completion = no-op. Устаревший ответ (`stale`) состояние панели не меняет; сбой
    /// (`failed`) курсор не трогает, но помечает выборку ошибкой — статус не выдаёт её за пустую.
    func appendPageAsync(
        method: String, params: [String: Any], generation: Int,
        completion: (@MainActor @Sendable (HistoryPageOutcome) -> Void)?
    ) {
        let ipcClient = self.ipcClient
        let ipcOverride = self.historyIPCCall
        let methodCopy = method
        nonisolated(unsafe) let paramsCopy = params

        if generation == historyLoadGeneration {
            historyPageInFlight = true
            refreshHistoryPagingButtons()
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response: [String: Any]?
            if let ipcOverride {
                response = try? ipcOverride(methodCopy, paramsCopy)
            } else {
                response = try? ipcClient.call(method: methodCopy, params: paramsCopy)
            }
            let result = response?["result"] as? [String: Any]
            let rawItems = result?["items"] as? [[String: Any]]
            // nil — ошибка IPC или ответ без result/items.
            let mapped = rawItems?.compactMap(HistoryItem.init(payload:))
            let newCursor = result?["next_cursor"] as? String
            // A5.2b2: при незавершённом restore журналы могут быть смесью
            // состояний до/после снимка. Данные НЕ скрываем (это ломает
            // просмотр истории посреди работы), но помечаем строкой статуса —
            // иначе «пропавшие» записи выглядят как потерянные.
            let restorePending = (result?["restore_pending"] as? Bool) == true

            DispatchQueue.main.async {
                guard let self = self else {
                    completion?(.failed)
                    return
                }
                guard self.historyLoadGeneration == generation else {
                    // Новый loadInitial уже загружает свою выборку — устаревший
                    // ответ игнорируем, не мешаем ей смешать строки. Флаги прежнего
                    // поколения loadInitial уже сбросил.
                    completion?(.stale)
                    return
                }
                self.historyPageInFlight = false
                guard let mapped else {
                    self.historyLoadFailed = true
                    self.refreshHistoryPagingButtons()
                    self.updateHistoryStatusLabel()
                    self.updateHistoryPreviewCard()
                    completion?(.failed)
                    return
                }
                // Страховка от дублей: запись с уже показанным id повторно не добавляем.
                let known = Set(self.items.map { $0.id })
                self.items.append(contentsOf: mapped.filter { !known.contains($0.id) })
                self.nextCursor = newCursor
                self.historyLoadFailed = false
                self.restorePendingInHistory = restorePending
                self.refreshHistoryPagingButtons()
                self.updateLoadMoreButtonCaption()
                self.updateHistoryStatusLabel()
                self.updateDictationHistoryPreview()
                self.tableView.reloadData()
                self.updateHistoryPreviewCard()
                self.jumpToLatestButton.isEnabled = !self.items.isEmpty
                completion?(.loaded)
            }
        }
    }


    // MARK: - Filter helpers

    func hasActiveHistoryFiltersOrQuery() -> Bool {
        if !currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if historyPasteStatusFilter.indexOfSelectedItem > 0 {
            return true
        }
        if historyTranslationModeFilter.indexOfSelectedItem > 0 {
            return true
        }
        if historyTranslationStatusFilter.indexOfSelectedItem > 0 {
            return true
        }
        if !historyFromDateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if !historyToDateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    /// Пустая выборка при активных фильтрах/поиске: уточняем статистикой, есть ли записи вообще, и
    /// подсказываем, что их скрыли фильтры. Выборку НЕ меняем и фильтры НЕ сбрасываем (G3-MEM-06 / M06-04):
    /// раньше здесь шёл фоновый get_history_page без `query` и показывал посторонние записи как результат поиска.
    ///
    /// K3/EAR-04: поколение выборки снято при старте и перепроверяется в ответе статистики — запоздавший
    /// ответ не пишет подсказку поверх уже загруженной новой выборки.
    func recoverHistoryIfFiltersHideAllRows(hadActiveFilters: Bool, generation: Int) {
        guard hadActiveFilters else { return }
        guard items.isEmpty, historyLoadGeneration == generation else { return }
        guard !isRecoveringHistoryFromFilters else { return }
        isRecoveringHistoryFromFilters = true

        fetchHistoryStatsAsync { [weak self] stats in
            guard let self = self else { return }
            // Поколение сменилось: loadInitial уже сбросил флаг, подсказка относилась бы к чужой выборке.
            guard self.historyLoadGeneration == generation else { return }
            self.isRecoveringHistoryFromFilters = false
            guard self.items.isEmpty, let stats = stats, stats.activeCount > 0 else { return }

            let hasQuery = !self.currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hint = hasQuery
                ? "Ничего не найдено по запросу (записей в истории: \(stats.activeCount))."
                : "Фильтры ничего не нашли (записей: \(stats.activeCount)). Сбросьте фильтры вручную."
            // Токен статуса: запоздалый ответ прежнего updateHistoryStatusLabel не затрёт подсказку.
            self.historyStatusGeneration += 1
            self.historyStatusLabel.stringValue = hint
        }
    }

    // MARK: - Focus mode / Text density

    func applyHistoryFocusMode(_ enabled: Bool) {
        // Collapse or expand all history collapsible sections
        historyFiltersSection?.setExpanded(!enabled, animated: true)
        historyAdvancedSection?.setExpanded(!enabled, animated: true)
        historyImportSection?.setExpanded(!enabled, animated: true)

        // Disable disclosure buttons in focus mode so user can't expand them
        historyFiltersSection?.disclosureButton.isEnabled = !enabled
        historyAdvancedSection?.disclosureButton.isEnabled = !enabled
        historyImportSection?.disclosureButton.isEnabled = !enabled

        historyScrollMinHeightConstraint?.constant = enabled ? 240 : 180
        historyFocusModeButton.title = enabled ? "Фокус истории: вкл" : "Фокус истории: выкл"
    }

    func applyHistoryTextDensity(_ density: String) {
        let compact = (density == "compact")
        tableView.rowHeight = compact ? 24 : 28
        historyDensitySelector.selectItem(at: compact ? 1 : 0)
    }

    /// Текст записи: обычная плотность — крупный (15 pt, редизайн «Истории»), компактная — 13 pt.
    /// Тот же шрифт ставит ячейка и считает heightOfRow — иначе строка не совпадает с текстом.
    func historyBodyFont() -> NSFont {
        return settingsProvider().historyTextDensity == "compact"
            ? KrabEarTheme.Typography.body
            : KrabEarTheme.Typography.bodyLarge
    }

    /// Сколько строк текста записи видно в строке таблицы: обычная — 2, компактная — 1.
    func historyVisibleLines() -> Int {
        settingsProvider().historyTextDensity == "compact" ? 1 : 2
    }

    /// Высота строки таблицы по тому, что реально видно в HistoryItemCellView: отступы 4+4,
    /// текст (не больше `maxLines` строк — ячейка обрезает многоточием), промежуток 2,
    /// ряд меток, и перевод, если показан. Раньше считался полный текст без предела строк
    /// и без ряда меток: у длинной записи внизу оставалась пустая полоса, а у короткой
    /// текст сжимался до нуля (офлайн-рендер PR 4b).
    nonisolated static func historyRowHeight(
        textHeight: CGFloat, lineHeight: CGFloat, maxLines: Int,
        metaHeight: CGFloat, translationHeight: CGFloat?
    ) -> CGFloat {
        let shown = maxLines > 0 ? min(textHeight, lineHeight * CGFloat(maxLines)) : textHeight
        var height = 4 + ceil(max(shown, lineHeight)) + 2 + metaHeight + 4
        if let translationHeight { height += 2 + ceil(translationHeight) }
        return ceil(height)
    }

    /// Высота ряда меток: капсула-метка или кнопка перевода — что выше.
    static var historyMetaRowHeight: CGFloat { max(HistoryBadgeView.height, 20) }

    /// Статус вставки — словом по-русски (метка рядом со значком и цветом).
    nonisolated static func pasteStatusTitle(_ status: String) -> String {
        switch status {
        case "ok": return "Вставлено"
        case "failed": return "Не вставлено"
        case "pending": return "Вставляется"
        case "skipped": return "Заметка"
        default: return status
        }
    }

    func historyMinRowHeight() -> CGFloat {
        return settingsProvider().historyTextDensity == "compact" ? 24 : 28
    }

    func updateLoadMoreButtonCaption() {
        let pageSize = settingsProvider().historyPageSize
        loadMoreButton.title = "Показать ещё (\(pageSize))"
        loadAllButton.title = "Загрузить всё"
    }

    func normalizePageSize(_ value: Int) -> Int {
        if value <= 25 { return 25 }
        if value <= 50 { return 50 }
        if value <= 100 { return 100 }
        return 200
    }

    // MARK: - Status labels

    /// Обновляет status + overview labels. IPC-запросы (`get_history_stats`,
    /// `get_history_overview`) делаются на background, UI update — на main.
    /// Без async wrap эта функция блокировала main thread на каждом
    /// `loadInitial`/`appendPage`/filter change → AppHang ≥2000ms (KRAB-EAR-AGENT-3).
    func updateHistoryStatusLabel() {
        // K3/EAR-08: каждый вызов — новое поколение статуса; ответ статистики более раннего
        // вызова (в т.ч. при раннем return ниже) уже не применяется.
        historyStatusGeneration += 1
        let statusGeneration = historyStatusGeneration
        let text = Self.historyStatusText(
            itemCount: items.count,
            hasMore: nextCursor != nil,
            restorePending: restorePendingInHistory,
            loadFailed: historyLoadFailed
        )
        historyStatusLabel.stringValue = text
        if restorePendingInHistory { return }

        // Background: получить stats + overview, потом update labels на main.
        let ipcClient = self.ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Inline fetch stats (re-implemented because fetchHistoryStats() — instance method).
            var statsSuffix = ""
            if let response = try? ipcClient.call(method: "get_history_stats", params: [:]),
               let result = response["result"] as? [String: Any] {
                let activeCount = (result["active_count"] as? Int) ?? 0
                let totalBytes = (result["total_bytes"] as? Int) ?? 0
                statsSuffix = " • Активных: \(activeCount), \(HistoryPanelController.formatBytesIfStatic(totalBytes))"
            }
            // Inline fetch overview.
            var overview = "Обзор: недоступен"
            if let response = try? ipcClient.call(method: "get_history_overview", params: [:]),
               let result = response["result"] as? [String: Any] {
                overview = HistoryPanelController.formatHistoryOverview(result: result)
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard HistoryPanelController.shouldApplyStatusResponse(
                    responseGeneration: statusGeneration,
                    currentGeneration: self.historyStatusGeneration,
                    restorePending: self.restorePendingInHistory
                ) else { return }
                // Текст пересобираем по ТЕКУЩЕМУ состоянию: захваченный `text` мог устареть, пока шёл IPC.
                let fresh = HistoryPanelController.historyStatusText(
                    itemCount: self.items.count,
                    hasMore: self.nextCursor != nil,
                    restorePending: false,
                    loadFailed: self.historyLoadFailed
                )
                self.historyStatusLabel.stringValue = fresh + statsSuffix
                self.historyOverviewLabel.stringValue = overview
            }
        }
    }

    /// A5.2b2: чистый хелпер текста строки статуса истории.
    ///
    /// При незавершённом restore журналы могут быть смесью состояний до/после
    /// снимка. Данные НЕ прячем — просмотр истории посреди работы важнее
    /// предупреждения о возможной неполноте, — но и молчать нельзя: без
    /// явной строки «пропавшие» записи выглядят как потерянные.
    /// `nonisolated static`, потому что панель не инстанцируется в headless-
    /// тестах (см. шапку HistoryPanelAnalyticsTests) — единственный способ
    /// закрыть эту логику тестом.
    nonisolated static func historyStatusText(
        itemCount: Int,
        hasMore: Bool,
        restorePending: Bool,
        loadFailed: Bool = false
    ) -> String {
        // K3/EAR-07: сбой загрузки — не «История пуста» и не «Показаны все».
        if loadFailed {
            return itemCount == 0
                ? "Не удалось загрузить историю — повторите"
                : "Показано: \(itemCount). Не удалось загрузить следующую страницу"
        }
        if restorePending {
            return "Восстановление не завершено — записи могут показываться не все"
        }
        if itemCount == 0 { return "История пуста" }
        if hasMore { return "Показано: \(itemCount) (есть ещё)" }
        return "Показаны все: \(itemCount)"
    }

    /// K3/EAR-08: применять ли ответ статистики к строке статуса. Устаревший (поколение
    /// статуса сменилось) или пришедший после появления предупреждения о restore — нет.
    nonisolated static func shouldApplyStatusResponse(
        responseGeneration: Int,
        currentGeneration: Int,
        restorePending: Bool
    ) -> Bool {
        responseGeneration == currentGeneration && !restorePending
    }

    /// Pure helper — `formatBytes` не доступна на main (instance method).
    /// Делает то же самое для использования в background closures.
    /// Если `formatBytes` будет refactor'ена в `nonisolated static` — этот helper
    /// можно удалить и звать `HistoryPanelController.formatBytes(_:)`.
    nonisolated static func formatBytesIfStatic(_ value: Int) -> String {
        let safe = max(0, value)
        if safe < 1024 { return "\(safe) B" }
        let kb = Double(safe) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        let gb = mb / 1024.0
        return String(format: "%.2f GB", gb)
    }

    /// Pure helper — форматирует ответ `get_history_overview` в overview label.
    /// Включает все поля: today/24h counts + paste ok/err + translation ok/err.
    /// `nonisolated static` — тестируется без instance.
    nonisolated static func formatHistoryOverview(result: [String: Any]) -> String {
        let todayCount = (result["today_count"] as? Int) ?? 0
        let last24hCount = (result["last_24h_count"] as? Int) ?? 0
        let pasteOk = (result["paste_ok"] as? Int) ?? 0
        let pasteFailed = (result["paste_failed"] as? Int) ?? 0
        let translatedOk = (result["translated_ok"] as? Int) ?? 0
        let translatedError = (result["translated_error"] as? Int) ?? 0
        return "Обзор: сегодня \(todayCount), 24ч \(last24hCount), вставка ok/err \(pasteOk)/\(pasteFailed), перевод ok/err \(translatedOk)/\(translatedError)"
    }

    /// Последние результаты на экране «Диктовка». Источник — текущая выборка `items`.
    /// Пустое состояние уточняем статистикой: «нет записей» и «скрыто фильтрами» — разные советы.
    func updateDictationHistoryPreview() {
        let currentItems = items
        if !currentItems.isEmpty {
            recentDictations.apply(.items(currentItems.prefix(RecentDictationsView.maxRows).map {
                RecentDictationsView.Item(
                    id: $0.id,
                    time: RecentDictationsView.shortTime(from: $0.ts),
                    text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }))
            return
        }
        let hasFilters = hasActiveHistoryFiltersOrQuery()
        let generation = historyLoadGeneration
        fetchHistoryStatsAsync { [weak self] stats in
            guard let self else { return }
            // Пока шёл запрос статистики, могли прийти записи или смениться выборка (K3/EAR-09) —
            // не затираем состояние новой загрузки старым пустым.
            guard self.historyLoadGeneration == generation, self.items.isEmpty else { return }
            // nil — статистика недоступна (сбой IPC, лимит запросов): число записей НЕИЗВЕСТНО,
            // «Пока нет диктовок» здесь было бы ложью.
            guard let stats else {
                self.recentDictations.apply(.empty(
                    title: "Не удалось определить число записей",
                    hint: "Нажмите «Вся история», чтобы проверить."
                ))
                return
            }
            let activeCount = stats.activeCount
            if activeCount > 0 {
                self.recentDictations.apply(.empty(
                    title: hasFilters ? "Записи скрыты фильтрами истории" : "Записи есть, но выборка пуста",
                    hint: "Нажмите «Вся история», чтобы увидеть все записи (\(activeCount))."
                ))
            } else {
                self.recentDictations.apply(.empty(
                    title: "Пока нет диктовок",
                    hint: "Нажмите «Начать диктовку» или \(self.currentHotkeyLabel())."
                ))
            }
        }
    }

    func updateHistoryPreviewCard() {
        if items.isEmpty {
            let message = historyLoadFailed
                ? "Не удалось загрузить историю. Повторите позже или обновите список."
                : hasActiveHistoryFiltersOrQuery()
                ? "Фильтры/поиск скрывают записи. Снимите фильтры или обновите поиск."
                : "История пуста. Запишите что-нибудь — запись появится здесь."
            historyPreviewTextView.string = message
            return
        }

        let previewLines = items.prefix(3).enumerated().map { index, item -> String in
            let snippet = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let truncated = snippet.count > 150 ? String(snippet.prefix(150)) + "…" : snippet
            return "\(index + 1). [\(item.ts)] \(truncated)"
        }
        historyPreviewTextView.string = previewLines.joined(separator: "\n\n")
    }

    // MARK: - Stats / Overview

    /// Async variant — dispatches IPC on background, calls completion on main.
    /// Replaces the old sync `fetchHistoryStats()` which blocked the main thread.
    func fetchHistoryStatsAsync(completion: @escaping ((activeCount: Int, totalBytes: Int)?) -> Void) {
        let ipcClient = self.ipcClient
        let ipcOverride = self.historyIPCCall
        DispatchQueue.global(qos: .userInitiated).async {
            let response: [String: Any]?
            if let ipcOverride {
                response = try? ipcOverride("get_history_stats", [:])
            } else {
                response = try? ipcClient.call(method: "get_history_stats", params: [:])
            }
            guard let result = response?["result"] as? [String: Any] else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let stats = (
                activeCount: (result["active_count"] as? Int) ?? 0,
                totalBytes: (result["total_bytes"] as? Int) ?? 0
            )
            DispatchQueue.main.async { completion(stats) }
        }
    }

    // buildHistoryOverviewLabel() удалена в этом PR — заменена inline IPC fetch +
    // pure helper `formatHistoryOverview(result:)` в updateHistoryStatusLabel
    // (см. PR #315). Все поля сохранены (в т.ч. translated_ok/error добавлены
    // в formatHistoryOverview этим PR).

    /// Pure helper — может вызываться из любого thread (nonisolated).
    /// Используется в onCompact() из background closure для форматирования
    /// строки до перехода на main thread (избегаем race на @MainActor).
    nonisolated static func formatBytes(_ value: Int) -> String {
        let safe = max(0, value)
        if safe < 1024 {
            return "\(safe) B"
        }
        let kb = Double(safe) / 1024.0
        if kb < 1024 {
            return String(format: "%.1f KB", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024 {
            return String(format: "%.1f MB", mb)
        }
        let gb = mb / 1024.0
        return String(format: "%.2f GB", gb)
    }

    // MARK: - Query params

    func buildHistoryQueryParams(cursor: Any, limit: Int) -> [String: Any] {
        var params: [String: Any] = [
            "cursor": cursor,
            "limit": limit,
        ]

        let pasteStatus = selectedHistoryPasteStatusFilter()
        if let pasteStatus {
            params["paste_status"] = pasteStatus
        }
        let translationMode = selectedHistoryTranslationModeFilter()
        if let translationMode {
            params["translation_mode"] = translationMode
        }
        let translationStatus = selectedHistoryTranslationStatusFilter()
        if let translationStatus {
            params["translation_status"] = translationStatus
        }
        let fromTs = historyFromDateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromTs.isEmpty {
            params["from_ts"] = fromTs
        }
        let toTs = historyToDateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !toTs.isEmpty {
            params["to_ts"] = toTs
        }
        return params
    }

    func selectedHistoryPasteStatusFilter() -> String? {
        let idx = historyPasteStatusFilter.indexOfSelectedItem
        switch idx {
        case 1:
            return "ok"
        case 2:
            return "failed"
        default:
            return nil
        }
    }

    func selectedHistoryTranslationModeFilter() -> String? {
        let idx = historyTranslationModeFilter.indexOfSelectedItem
        switch idx {
        case 1:
            return "off"
        case 2:
            return "ru_to_es"
        case 3:
            return "es_to_ru"
        case 4:
            return "en_to_ru"
        case 5:
            return "auto"
        case 6:
            return "auto_to_ru"
        case 7:
            return "bilingual_ru_es"
        default:
            return nil
        }
    }

    func selectedHistoryTranslationStatusFilter() -> String? {
        let idx = historyTranslationStatusFilter.indexOfSelectedItem
        switch idx {
        case 1:
            return "ok"
        case 2:
            return "not_requested"
        case 3:
            return "model_unavailable_offline"
        case 4:
            return "model_unavailable_online"
        case 5:
            return "model_unavailable_cached"
        case 6:
            return "cannot_detect_language"
        case 7:
            return "already_target_language"
        case 8:
            return "translate_error"
        default:
            return nil
        }
    }

    // MARK: - Export builders

    func buildHistoryNdjsonExport() -> String {
        var lines: [String] = []
        for item in items {
            let payload: [String: Any] = [
                "id": item.id,
                "ts": item.ts,
                "text": item.text,
                "paste_status": item.pasteStatus,
                "source_text": item.sourceText,
                "translated_text": item.translatedText,
                "translation_mode": item.translationMode,
                "translation_status": item.translationStatus,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
               let raw = String(data: data, encoding: .utf8) {
                lines.append(raw)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        historyEmptyStateContainer.isHidden = !items.isEmpty
        return items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count else { return nil }
        let item = items[row]

        let identifier = tableColumn?.identifier.rawValue ?? "unknown"
        if identifier == "ts" || identifier == "status" {
            return NSView()
        }

        let cellIdentifier = NSUserInterfaceItemIdentifier("HistoryCustomCell")
        let cell = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as? HistoryItemCellView ?? HistoryItemCellView(frame: .zero)
        cell.identifier = cellIdentifier

        cell.transcriptLabel.stringValue = item.text
        let bodyFont = historyBodyFont()
        cell.transcriptLabel.font = bodyFont
        cell.transcriptLabel.maximumNumberOfLines = historyVisibleLines()
        cell.translationLabel.font = NSFont(
            descriptor: bodyFont.fontDescriptor.withSymbolicTraits(.italic), size: bodyFont.pointSize - 1)
        
        let isLoading = inlineTranslationLoading.contains(item.id)
        let isVisible = inlineTranslationVisible.contains(item.id)
        
        if isVisible {
            cell.translationLabel.isHidden = false
            if let cached = inlineTranslationCache.object(forKey: item.id as NSString) {
                cell.translationLabel.stringValue = cached as String
            } else if isLoading {
                cell.translationLabel.stringValue = "…"
            } else {
                cell.translationLabel.stringValue = ""
            }
        } else {
            cell.translationLabel.isHidden = true
            cell.translationLabel.stringValue = ""
        }

        cell.metaStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let dateBadge = HistoryBadgeView(text: item.ts, symbol: "clock", color: KrabEarTheme.Colors.textSecondary)
        cell.metaStack.addArrangedSubview(dateBadge)

        let statusColor: NSColor
        let statusSymbol: String
        switch item.pasteStatus {
        case "ok":
            statusColor = KrabEarTheme.Colors.success
            statusSymbol = "checkmark.circle.fill"
        case "failed":
            statusColor = KrabEarTheme.Colors.error
            statusSymbol = "exclamationmark.circle.fill"
        case "pending":
            statusColor = KrabEarTheme.Colors.warning
            statusSymbol = "arrow.triangle.2.circlepath"
        case "skipped":
            // C3a: быстрая заметка — вставка намеренно не выполнялась, это не
            // сбой (спека 2026-07-16-c3-quick-capture-design.md §2a).
            statusColor = KrabEarTheme.Colors.textSecondary
            statusSymbol = "note.text"
        default:
            statusColor = KrabEarTheme.Colors.textSecondary
            statusSymbol = "questionmark.circle"
        }
        let statusBadge = HistoryBadgeView(
            text: Self.pasteStatusTitle(item.pasteStatus), symbol: statusSymbol, color: statusColor)
        cell.metaStack.addArrangedSubview(statusBadge)

        if let conf = item.confidence {
            let pct = Int(conf * 100)
            let color = conf > 0.8 ? KrabEarTheme.Colors.success : (conf > 0.5 ? KrabEarTheme.Colors.warning : KrabEarTheme.Colors.error)
            let confBadge = HistoryBadgeView(text: "\(pct)%", symbol: "waveform", color: color)
            cell.metaStack.addArrangedSubview(confBadge)
        }

        if item.translationMode != "off" {
            let btnTitle = isLoading ? "⏳" : (isVisible ? "🔤" : "🌐")
            let translateBtn = NSButton(title: btnTitle, target: self, action: #selector(onInlineTranslateToggle(_:)))
            translateBtn.isBordered = false
            translateBtn.bezelStyle = .inline
            translateBtn.tag = row
            translateBtn.toolTip = isVisible ? "Скрыть перевод" : "Показать перевод"
            translateBtn.setAccessibilityLabel(translateBtn.toolTip)
            cell.metaStack.addArrangedSubview(translateBtn)
        }
        // Распорка забирает свободную ширину: метки и кнопка остаются по своему размеру.
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setAccessibilityElement(false)
        cell.metaStack.addArrangedSubview(spacer)

        return cell
    }

    // MARK: - Inline translation toggle handler

    @objc func onInlineTranslateToggle(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < items.count else { return }
        let item = items[row]

        if !HistoryPanelController.inlineTranslationNextVisible(
            currentlyVisible: inlineTranslationVisible,
            itemID: item.id
        ) {
            // Toggle OFF — скрыть перевод.
            inlineTranslationVisible.remove(item.id)
            tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: textColumnIndex()))
            return
        }

        // Toggle ON — проверяем кэш.
        if HistoryPanelController.inlineTranslationCacheHit(
            cache: inlineTranslationCache,
            itemID: item.id
        ), let cached = inlineTranslationCache.object(forKey: item.id as NSString) as String?,
           !cached.isEmpty {
            inlineTranslationVisible.insert(item.id)
            tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: textColumnIndex()))
            return
        }

        // Ничего в кэше — делаем IPC-запрос.
        guard !inlineTranslationLoading.contains(item.id) else { return }
        inlineTranslationLoading.insert(item.id)
        inlineTranslationVisible.insert(item.id)
        tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: textColumnIndex()))

        let textToTranslate = item.text
        let itemID = item.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let response = try? self.ipcClient.call(
                method: "translate_text",
                params: [
                    "text": textToTranslate,
                    "translation_mode": "auto",
                ]
            )
            let result = response?["result"] as? [String: Any]
            let translated = ((result?["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            DispatchQueue.main.async {
                self.inlineTranslationLoading.remove(itemID)
                if !translated.isEmpty {
                    self.inlineTranslationCache.setObject(translated as NSString, forKey: itemID as NSString)
                } else {
                    // Ошибка перевода — скрыть строку.
                    self.inlineTranslationVisible.remove(itemID)
                }
                // K3/EAR-10: пока шёл IPC, строки могли сдвинуться (удаление, новая выборка, фильтр) —
                // индекс ищем по id заново; нет в выборке — перерисовывать нечего.
                if let currentRow = HistoryPanelController.rowIndex(
                    forItemID: itemID, inItemIDs: self.items.map { $0.id }
                ) {
                    self.tableView.reloadData(
                        forRowIndexes: IndexSet(integer: currentRow),
                        columnIndexes: IndexSet(integer: self.textColumnIndex())
                    )
                }
            }
        }
    }

    /// K3/EAR-10: актуальный индекс строки записи по id (nil — записи нет в текущей выборке).
    nonisolated static func rowIndex(forItemID id: String, inItemIDs ids: [String]) -> Int? {
        ids.firstIndex(of: id)
    }

    /// Возвращает индекс колонки "text" в tableView.
    func textColumnIndex() -> Int {
        tableView.tableColumns.firstIndex { $0.identifier.rawValue == "text" } ?? 0
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < items.count else { return historyMinRowHeight() }
        let item = items[row]

        let textColumn = tableView.tableColumns.first { $0.identifier.rawValue == "text" }
        // Ширина текста подписи = ширина ячейки − 2×Metrics.standard (отступы contentStack
        // в HistoryItemCellView); кнопка перевода живёт в ряду меток, не справа от текста.
        // Мерить уже реальной — значит переоценить число строк и оставить пустой хвост.
        let columnWidth = max(180, (textColumn?.width ?? 700) - 2 * KrabEarTheme.Metrics.standard)
        // Cache key учитывает item.id, columnWidth и состояние inline translation —
        // при изменении любого пересчитываем (KRAB-EAR-AGENT-5 fix).
        let translationVisible = inlineTranslationVisible.contains(item.id)
        // Плотность меняет шрифт и число строк — тоже часть ключа.
        let cacheKey = "\(item.id):\(Int(columnWidth)):\(translationVisible ? 1 : 0):\(historyVisibleLines())"
        if let cached = rowHeightCache[cacheKey] { return cached }

        let sampleText = item.text as NSString
        let bodyFont = historyBodyFont()
        let textHeight = sampleText.boundingRect(
            with: NSSize(width: columnWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: bodyFont],
            context: nil
        ).height

        // Если перевод виден — добавляем высоту второй строки.
        var translationHeight: CGFloat?
        if translationVisible {
            let translationText: String
            if let cached = inlineTranslationCache.object(forKey: item.id as NSString) {
                translationText = cached as String
            } else {
                translationText = "…"
            }
            let italicDescriptor = bodyFont.fontDescriptor.withSymbolicTraits(.italic)
            let italicFont = NSFont(descriptor: italicDescriptor, size: bodyFont.pointSize - 1) ?? bodyFont
            translationHeight = (translationText as NSString).boundingRect(
                with: NSSize(width: columnWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: italicFont],
                context: nil
            ).height
        }

        let height = Self.historyRowHeight(
            textHeight: textHeight,
            lineHeight: NSLayoutManager().defaultLineHeight(for: bodyFont),
            maxLines: historyVisibleLines(),
            metaHeight: Self.historyMetaRowHeight,
            translationHeight: translationHeight)
        rowHeightCache[cacheKey] = height
        return height
    }

    nonisolated static func buildTranslationBadge(_ item: HistoryItem) -> String {
        guard item.translationMode != "off" else { return "" }
        let statusMark: String
        switch item.translationStatus {
        case "ok":
            statusMark = "ok"
        case "not_requested":
            statusMark = "skip"
        case "model_unavailable_offline":
            statusMark = "offline"
        case "model_unavailable_online":
            statusMark = "online?"
        case "model_unavailable_cached":
            statusMark = "cached"
        case "cannot_detect_language":
            statusMark = "lang?"
        case "already_target_language":
            statusMark = "ru=ok"
        case "translate_error":
            statusMark = "error"
        default:
            statusMark = "warn"
        }
        return "[\(item.translationMode):\(statusMark)] "
    }

    func buildHistoryMarkdownExport() -> String {
        var lines: [String] = []
        lines.append("# Krab Ear History Export")
        lines.append("")
        lines.append("- exported_at: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("- items: \(items.count)")
        lines.append("- search_query: \(currentQuery.isEmpty ? "(none)" : currentQuery)")
        lines.append("")

        for (index, item) in items.enumerated() {
            lines.append("## \(index + 1). \(item.ts)")
            lines.append("")
            lines.append("- id: \(item.id)")
            lines.append("- paste_status: \(item.pasteStatus)")
            lines.append("- translation_mode: \(item.translationMode)")
            lines.append("- translation_status: \(item.translationStatus)")
            lines.append("")
            lines.append("### text")
            lines.append("")
            lines.append(item.text)
            lines.append("")
            if !item.sourceText.isEmpty {
                lines.append("### source_text")
                lines.append("")
                lines.append(item.sourceText)
                lines.append("")
            }
            if !item.translatedText.isEmpty {
                lines.append("### translated_text")
                lines.append("")
                lines.append(item.translatedText)
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Testable helpers (inline translation cache logic)

    /// Возвращает true если кэш уже содержит перевод для данного itemID.
    static func inlineTranslationCacheHit(
        cache: NSCache<NSString, NSString>,
        itemID: String
    ) -> Bool {
        cache.object(forKey: itemID as NSString) != nil
    }

    /// Вычисляет новое состояние видимости перевода при toggle:
    /// - если уже visible → returns false (скрыть)
    /// - если not visible → returns true (показать)
    static func inlineTranslationNextVisible(
        currentlyVisible: Set<String>,
        itemID: String
    ) -> Bool {
        !currentlyVisible.contains(itemID)
    }
}
