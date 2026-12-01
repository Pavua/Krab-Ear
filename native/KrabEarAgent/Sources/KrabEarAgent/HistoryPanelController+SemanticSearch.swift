/*
 Семантический поиск по истории транскрипций (PR #284 — backend готов).

 Backend IPC:
   - semantic_search        → {results: [{id, score}], mode: "semantic"|"keyword"|"disabled"}
   - semantic_search_status → {enabled, model_loaded, model_name, model_error, indexed_count}
   - semantic_search_reindex → {indexed, skipped, errors}

 UI: CollapsibleSection "Семантический поиск" в History tab. Search field + режим
 (Авто/Semantic/Keyword) + кнопки Искать/Переиндексировать. Результаты — текстовый
 список с оценкой релевантности (cosine similarity score 0-1).
*/

import AppKit
import ObjectiveC

private enum SemanticSearchAssoc {
    nonisolated(unsafe) static var searchField: UInt8 = 0
    nonisolated(unsafe) static var modeSelector: UInt8 = 0
    nonisolated(unsafe) static var statusLabel: UInt8 = 0
    nonisolated(unsafe) static var resultsView: UInt8 = 0
}

@MainActor
extension HistoryPanelController {

    // MARK: - Lazy UI elements (associated objects, тот же паттерн что в +Analytics)

    private var semanticSearchField: NSSearchField {
        if let v = objc_getAssociatedObject(self, &SemanticSearchAssoc.searchField) as? NSSearchField {
            return v
        }
        let v = NSSearchField()
        v.placeholderString = "Запрос по смыслу (а не точные слова)"
        v.font = KrabEarTheme.Typography.body
        v.target = self
        v.action = #selector(runSemanticSearchAction)
        SettingsA11y.describe(v, label: "Запрос семантического поиска", help: "Return — искать.")
        objc_setAssociatedObject(self, &SemanticSearchAssoc.searchField, v, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return v
    }

    private var semanticModeSelector: NSPopUpButton {
        if let v = objc_getAssociatedObject(self, &SemanticSearchAssoc.modeSelector) as? NSPopUpButton {
            return v
        }
        let v = NSPopUpButton(frame: .zero, pullsDown: false)
        // G3-MEM-07 (M07-01): клиентский «Только keyword» удалён — обход серверного
        // privacy-gate приводил к утечке в privacy-режиме. Backend сам идёт keyword
        // при недоступности semantic (wave-31 D2).
        v.addItems(withTitles: ["Авто (semantic + fallback)", "Только semantic"])
        SettingsA11y.describe(v, label: "Режим семантического поиска")
        objc_setAssociatedObject(self, &SemanticSearchAssoc.modeSelector, v, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return v
    }

    private var semanticStatusLabel: NSTextField {
        if let v = objc_getAssociatedObject(self, &SemanticSearchAssoc.statusLabel) as? NSTextField {
            return v
        }
        let v = NSTextField(labelWithString: "Статус: —")
        v.font = KrabEarTheme.Typography.caption
        v.textColor = NSColor.secondaryLabelColor
        objc_setAssociatedObject(self, &SemanticSearchAssoc.statusLabel, v, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return v
    }

    private var semanticResultsView: NSTextView {
        if let v = objc_getAssociatedObject(self, &SemanticSearchAssoc.resultsView) as? NSTextView {
            return v
        }
        let v = NSTextView()
        v.isEditable = false
        v.isSelectable = true
        v.font = KrabEarTheme.Typography.body
        v.textContainerInset = NSSize(width: 8, height: 8)
        v.minSize = NSSize(width: 0, height: 120)
        SettingsA11y.describe(
            v,
            label: "Результаты семантического поиска",
            help: "Двойной клик по строке — перейти к записи в истории."
        )
        // Double-click handler: парсит ID из строки результата и прыгает к item
        // в главной таблице истории. См. handleSemanticResultsDoubleClick.
        let dblGesture = NSClickGestureRecognizer(target: self, action: #selector(handleSemanticResultsDoubleClick(_:)))
        dblGesture.numberOfClicksRequired = 2
        v.addGestureRecognizer(dblGesture)
        objc_setAssociatedObject(self, &SemanticSearchAssoc.resultsView, v, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return v
    }

    // MARK: - Section builder (вызывается из applyVisualTheme в HistoryPanelController.swift)

    public func setupSemanticSearchSection() -> CollapsibleSectionView {
        let card = ThemeCardView()

        let searchRow = NSStackView(views: [semanticSearchField, semanticModeSelector])
        searchRow.orientation = .horizontal
        searchRow.spacing = KrabEarTheme.Metrics.standard
        searchRow.distribution = .fill

        let runButton = ThemeSecondaryButton(title: "Искать", target: self, action: #selector(runSemanticSearchAction))
        runButton.applyThemeSecondary()
        let reindexButton = ThemeSecondaryButton(title: "Переиндексировать", target: self, action: #selector(reindexSemanticSearchAction))
        reindexButton.applyThemeSecondary()
        let statusButton = ThemeSecondaryButton(title: "Обновить статус", target: self, action: #selector(refreshSemanticStatusAction))
        statusButton.applyThemeSecondary()
        let actionsRow = NSStackView(views: [runButton, reindexButton, statusButton, NSView()])
        actionsRow.orientation = .horizontal
        actionsRow.spacing = KrabEarTheme.Metrics.standard
        actionsRow.distribution = .fill

        let resultsScroll = NSScrollView()
        resultsScroll.hasVerticalScroller = true
        resultsScroll.borderType = .lineBorder
        resultsScroll.documentView = semanticResultsView
        resultsScroll.translatesAutoresizingMaskIntoConstraints = false
        resultsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        card.contentStackView.addArrangedSubview(searchRow)
        card.contentStackView.addArrangedSubview(actionsRow)
        card.contentStackView.addArrangedSubview(semanticStatusLabel)
        card.contentStackView.addArrangedSubview(resultsScroll)

        let section = CollapsibleSectionView(
            sectionId: "history_semantic_search",
            title: "Семантический поиск",
            isExpanded: false
        )
        section.contentStackView.addArrangedSubview(card)
        return section
    }

    // MARK: - Actions

    @objc func runSemanticSearchAction() {
        let query = semanticSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            semanticResultsView.string = "Введите запрос."
            return
        }
        let modeIdx = semanticModeSelector.indexOfSelectedItem
        let useFallback = modeIdx != 1   // 1 = "Только semantic" → fallback off

        let ipcClient = self.ipcClient
        let queryCopy = query
        let resultsView = self.semanticResultsView
        let items = self.items
        // G3-MEM-07 (M07-11): инвалидируем предыдущие ответы, когда пользователь
        // сделал новый поиск.
        let generation = {
            self.semanticSearchGeneration += 1
            return self.semanticSearchGeneration
        }()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                // M07-01: локальный keyword-путь через self.items МИНУЯ серверный privacy-gate
                // запрещал текст истории в privacy-режиме. Все режимы идут через backend,
                // который сам проверяет privacy (wave-31 D2).
                let r = try ipcClient.call(
                    method: "semantic_search",
                    params: ["query": queryCopy, "top_k": 10, "fallback": useFallback]
                )
                let result = r["result"] as? [String: Any] ?? [:]
                let mode = result["mode"] as? String ?? "?"
                let rawResults = result["results"] as? [[String: Any]] ?? []
                let formatted = HistoryPanelController.formatSearchResults(
                    results: rawResults.map { dict -> (String, Double) in
                        let id = dict["id"] as? String ?? ""
                        let score = (dict["score"] as? Double) ?? 0.0
                        return (id, score)
                    },
                    items: items,
                    mode: mode
                )
                DispatchQueue.main.async {
                    guard self.semanticSearchGeneration == generation else { return }
                    resultsView.string = formatted
                    // Итог поиска озвучиваем: текст результатов VoiceOver сам не зачитывает.
                    SettingsA11y.announce(formatted.split(separator: "\n").first.map(String.init) ?? formatted)
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.semanticSearchGeneration == generation else { return }
                    resultsView.string = "Ошибка: \(error.localizedDescription)"
                }
            }
        }
    }

    @objc func reindexSemanticSearchAction() {
        let ipcClient = self.ipcClient
        semanticStatusLabel.stringValue = "Переиндексирую… (может занять минуту)"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let r = try ipcClient.call(
                    method: "semantic_search_reindex",
                    params: ["force": false]
                )
                nonisolated(unsafe) let result = r["result"] as? [String: Any] ?? [:]
                let indexed = result["indexed"] as? Int ?? 0
                let skipped = result["skipped"] as? Int ?? 0
                let errors = result["errors"] as? Int ?? 0
                let reason = result["reason"] as? String
                DispatchQueue.main.async {
                    let text: String
                    if let reason = reason {
                        text = "Не выполнено: \(reason)"
                    } else {
                        text = "Готово: проиндексировано \(indexed), пропущено \(skipped), ошибок \(errors)"
                    }
                    self?.semanticStatusLabel.stringValue = text
                    SettingsA11y.announce(text)
                }
            } catch {
                DispatchQueue.main.async {
                    let text = "Ошибка: \(error.localizedDescription)"
                    self?.semanticStatusLabel.stringValue = text
                    SettingsA11y.announce(text)
                }
            }
        }
    }

    @objc func refreshSemanticStatusAction() {
        let ipcClient = self.ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let r = try ipcClient.call(method: "semantic_search_status", params: [:])
                nonisolated(unsafe) let result = r["result"] as? [String: Any] ?? [:]
                let enabled = result["enabled"] as? Bool ?? false
                let modelLoaded = result["model_loaded"] as? Bool ?? false
                let modelName = result["model_name"] as? String ?? "—"
                let modelError = result["model_error"] as? String
                let indexed = result["indexed_count"] as? Int ?? 0
                // Состояния словами, а не глифами ✓/✗: глиф VoiceOver читает как «галочка».
                let summary = HistoryPanelController.semanticStatusSummary(
                    enabled: enabled,
                    modelLoaded: modelLoaded,
                    modelName: modelName,
                    indexed: indexed,
                    modelError: modelError
                )
                DispatchQueue.main.async {
                    let text = "Статус: \(summary)"
                    self?.semanticStatusLabel.stringValue = text
                    SettingsA11y.announce(text)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.semanticStatusLabel.stringValue = "Статус: ошибка \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Pure helpers (testable)

    /// Сводка статуса семантического поиска словами (раньше состояния были глифами ✓/✗).
    nonisolated static func semanticStatusSummary(
        enabled: Bool,
        modelLoaded: Bool,
        modelName: String,
        indexed: Int,
        modelError: String?
    ) -> String {
        var parts = [
            "включён: \(enabled ? "да" : "нет")",
            "модель: \(modelLoaded ? "загружена" : "не загружена") (\(modelName))",
            "проиндексировано: \(indexed)"
        ]
        if let modelError, !modelError.isEmpty { parts.append("ошибка модели: \(modelError)") }
        return parts.joined(separator: " · ")
    }

    /// Простой keyword-фолбэк на стороне клиента — используется когда mode = "Только keyword".
    /// Дублирует логику `keyword_fallback_search` из backend/semantic_search.py.
    nonisolated static func keywordFallback(
        query: String,
        items: [[String: String]],
        topK: Int
    ) -> [(String, Double)] {
        let queryWords = Set(query.lowercased().split(separator: " ").map(String.init))
        guard !queryWords.isEmpty else { return [] }
        var results: [(String, Double)] = []
        for item in items {
            guard let id = item["id"], !id.isEmpty,
                  let text = item["text"]?.lowercased(), !text.isEmpty else { continue }
            let matched = queryWords.filter { text.contains($0) }.count
            if matched > 0 {
                let score = Double(matched) / Double(max(queryWords.count, 1))
                results.append((id, score))
            }
        }
        return Array(results.sorted { $0.1 > $1.1 }.prefix(topK))
    }

    // MARK: - Click-to-jump (double-click on result line)

    /// Обрабатывает double-click внутри `semanticResultsView`. Определяет строку
    /// под курсором, извлекает ID prefix (`abc12345`) через `extractItemIDPrefix`,
    /// находит запись в `self.items` и скроллит к ней главную таблицу истории.
    @objc func handleSemanticResultsDoubleClick(_ sender: NSClickGestureRecognizer) {
        guard let textView = sender.view as? NSTextView else { return }
        let location = sender.location(in: textView)

        // Получаем character index по координатам клика.
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }
        let charIndex = layoutManager.characterIndex(
            for: location,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: nil
        )
        let fullText = textView.string
        guard charIndex < fullText.utf16.count else { return }

        // Извлекаем строку (line) под курсором.
        let nsText = fullText as NSString
        let lineRange = nsText.lineRange(for: NSRange(location: min(charIndex, nsText.length - 1), length: 0))
        let line = nsText.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)

        guard let idPrefix = HistoryPanelController.extractItemIDPrefix(from: line) else {
            semanticStatusLabel.stringValue = "Не удалось распарсить ID из строки. Кликни по строке вида '1. [82%] abc12345…'"
            return
        }

        guard let row = items.firstIndex(where: { $0.id.hasPrefix(idPrefix) }) else {
            semanticStatusLabel.stringValue = "Запись \(idPrefix)… не на текущей странице. Сбрось фильтры или загрузи больше истории."
            return
        }

        // Переключаемся на History tab и скроллим к найденной строке.
        if mainTabView.selectedTabViewItem?.identifier as? String != PanelTab.history.rawValue {
            selectPanelTab(.history)
        }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        semanticStatusLabel.stringValue = "Перешёл к записи \(idPrefix)… (строка \(row + 1))"
    }

    /// Парсит prefix ID из строки результата формата `"N. [PCT%] abc12345…  …"`.
    /// Возвращает `"abc12345"` (8 hex chars) или nil если строка не распарсилась.
    /// Pure helper — `nonisolated`, тестируется без instance.
    nonisolated static func extractItemIDPrefix(from line: String) -> String? {
        // Pattern: "N. [PCT%] HEXPREFIX…  …"
        // Регекс: \d+\.\s+\[\d+%\]\s+([a-fA-F0-9]+)…
        let pattern = #"^\s*\d+\.\s+\[\d+%\]\s+([a-fA-F0-9]{4,})…"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let range = NSRange(line.startIndex..., in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges >= 2 else {
            return nil
        }
        let groupRange = match.range(at: 1)
        guard let swiftRange = Range(groupRange, in: line) else {
            return nil
        }
        return String(line[swiftRange])
    }

    /// Форматирует список (id, score) в человекочитаемый текст для NSTextView.
    nonisolated static func formatSearchResults(
        results: [(String, Double)],
        items: [HistoryItem],
        mode: String
    ) -> String {
        if results.isEmpty {
            return "Ничего не найдено (режим: \(mode))."
        }
        let byID: [String: HistoryItem] = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var lines = ["Режим: \(mode)  ·  результатов: \(results.count)\n"]
        for (i, pair) in results.enumerated() {
            let scorePct = String(format: "%.0f%%", pair.1 * 100)
            let idShort = String(pair.0.prefix(8))
            let preview: String
            if let item = byID[pair.0] {
                let raw = item.text.replacingOccurrences(of: "\n", with: " ")
                preview = raw.count > 100 ? String(raw.prefix(100)) + "…" : raw
            } else {
                preview = "(не найдено в текущей странице истории)"
            }
            lines.append("\(i + 1). [\(scorePct)] \(idShort)…  \(preview)")
        }
        return lines.joined(separator: "\n")
    }
}
