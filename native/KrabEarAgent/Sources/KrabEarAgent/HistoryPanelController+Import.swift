/*
 Расширение HistoryPanelController — методы импорта аудио.

 Содержит:
 - onImportAudio / onCancelImport / onToggleImportPause / onOpenImportReport
 - enqueueImport / processNextImportIfNeeded / finishImportQueueIfNeeded
 - sendImportNotification / updateImportStatusLabel
 - startImportElapsedTimer / stopImportElapsedTimer
 - normalizedImportSignature / writeImportQueueReport
 - ImportDropZoneView (drag-and-drop зона)
*/

import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Import methods

extension HistoryPanelController {

    @objc func onImportAudio() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "Выберите аудиофайлы или папки"
        panel.message = "Выберите аудиофайлы или папки с записями звонков для транскрибации"
        panel.prompt = "Транскрибировать"

        presentPanelSheet(panel, for: self.window) { [weak self] resp in
            guard let self, resp == .OK else { return }
            let paths = panel.urls.map(\.path)
            self.enqueueImport(paths: paths, sourceTag: "open_panel")
        }
    }

    @objc func onCancelImport() {
        guard isImportRunning || !importQueue.isEmpty else { return }
        // IMP-01: отмена обесценивает все preview, которые ещё в полёте.
        importEpoch &+= 1
        let wasRunning = isImportRunning
        // IMP-02: флаги отмены имеют смысл только при активной задаче; иначе они
        // «залипают» и отменяют/стирают следующий независимый импорт.
        importCancellationRequested = wasRunning
        importCancelNotice = nil
        isImportPaused = false
        discardQueuedImportJobs()
        if let currentImportJob {
            importJobSignatures = [normalizedImportSignature(currentImportJob.paths)]
        } else {
            importJobSignatures.removeAll()
        }
        cancelImportButton.isEnabled = false
        pauseImportButton.isEnabled = false
        pauseImportButton.title = "Пауза импорта"

        guard wasRunning else {
            // Нет активной задачи (пауза + очередь): завершаем сессию сразу.
            importCancellationPending = false
            processNextImportIfNeeded()
            return
        }
        importStatusLabel.stringValue = "Импорт: остановка после текущей задачи..."

        // Async PR #14: отменяем активную backend-задачу, чтобы STT-пайплайн остановился
        // после текущего файла (без прерывания частичной транскрибации).
        if let jobID = currentTranscribeJobID {
            sendCancelTranscribeJob(jobID: jobID, endpoint: ipcClient.endpoint)
        } else {
            // G3-MEM-06 (M06-05): job_id ещё не дошёл до backend — ставим флаг,
            // cancellation отправится сразу после получения job_id в
            // handleAsyncTranscribeStarted.
            importCancellationPending = true
        }
    }

    /// Убирает из очереди ещё не стартовавшие задачи и откатывает их вклад в план сессии,
    /// иначе `importJobsCompleted < importJobsPlanned` навсегда блокирует финализацию.
    func discardQueuedImportJobs() {
        let dropped = importQueue
        importQueue.removeAll()
        importJobsPlanned = max(0, importJobsPlanned - dropped.count)
        importFilesPlanned = max(0, importFilesPlanned - dropped.reduce(0) { $0 + $1.audioCount })
        importBytesPlanned = max(0, importBytesPlanned - dropped.reduce(0) { $0 + $1.totalBytes })
        for job in dropped {
            Self.decrement(&importSourceStats, key: job.sourceTag, by: 1)
            for (ext, count) in job.byExtension {
                Self.decrement(&importFormatStats, key: ext, by: count)
            }
        }
    }

    private static func decrement(_ stats: inout [String: Int], key: String, by amount: Int) {
        guard let current = stats[key] else { return }
        let next = current - amount
        if next > 0 { stats[key] = next } else { stats.removeValue(forKey: key) }
    }

    /// Отправка `cancel_transcribe_job` вне main. Транспортная/backend-ошибка и ответ
    /// `cancelled: false` не проглатываются: пользователь видит, что отмена не подтверждена.
    func sendCancelTranscribeJob(jobID: String, endpoint: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let client = IPCClient(socketPath: endpoint)
            do {
                let response = try client.call(method: "cancel_transcribe_job", params: ["job_id": jobID])
                let reply = CancelTranscribeReply.decode(response)
                DispatchQueue.main.async {
                    self?.handleCancelTranscribeReply(jobID: jobID, reply: reply)
                }
            } catch {
                let detail = error.localizedDescription
                DispatchQueue.main.async {
                    self?.handleCancelTranscribeFailure(jobID: jobID, detail: detail)
                }
            }
        }
    }

    func handleCancelTranscribeFailure(jobID: String, detail: String) {
        NSLog("[Import] cancel_transcribe_job(%@) не выполнен: %@", jobID, detail)
        // Если задача уже завершилась — отмена не нужна, ошибку только логируем.
        guard currentTranscribeJobID == jobID else { return }
        importErrorMessages.append(HistoryPanelController.importCancelFailureText(detail: detail))
        showImportCancelNotice(CancelTranscribeReply.failedStatusText)
    }

    /// Ответ backend на отмену: всё, кроме `cancelled: true`, пользователь видит.
    func handleCancelTranscribeReply(jobID: String, reply: CancelTranscribeReply) {
        guard let detail = reply.unconfirmedDetail else { return }
        NSLog("[Import] cancel_transcribe_job(%@) не подтверждён: %@", jobID, detail)
        // Задача уже закрыта на нашей стороне — её итог пользователь видит и так.
        guard currentTranscribeJobID == jobID else { return }
        importErrorMessages.append(CancelTranscribeReply.unconfirmedText(detail: detail))
        showImportCancelNotice(CancelTranscribeReply.unconfirmedStatusText)
    }

    /// Показывает предупреждение об отмене и возвращает кнопку: запрос можно повторить.
    private func showImportCancelNotice(_ text: String) {
        importCancelNotice = text
        importStatusLabel.stringValue = text
        cancelImportButton.isEnabled = true
    }

    @objc func onToggleImportPause() {
        guard isImportRunning || !importQueue.isEmpty else { return }
        isImportPaused.toggle()
        pauseImportButton.title = isImportPaused ? "Продолжить импорт" : "Пауза импорта"
        if isImportPaused {
            importStatusLabel.stringValue = "Импорт: пауза (текущая задача завершится, новые не стартуют)"
            return
        }
        updateImportStatusLabel()
        processNextImportIfNeeded()
    }

    @objc func onOpenImportReport() {
        guard let lastImportReportPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: lastImportReportPath))
    }

    func enqueueImport(paths: [String], sourceTag: String) {
        // IMP-06: пути не обрезаем — пробел/перевод строки на краю имени каталога допустим
        // в ФС, а обрезанный путь указывает на другой объект. Отбрасываем только пустые.
        let clean = paths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !clean.isEmpty else { return }
        let signature = normalizedImportSignature(clean)
        if importJobSignatures.contains(signature) {
            importStatusLabel.stringValue = "Импорт: дубликат задачи пропущен"
            return
        }
        if importQueue.count >= 30 {
            showInfoAlert(title: "Импорт аудио", body: "Очередь переполнена (макс. 30 задач). Дождитесь завершения текущих задач.")
            return
        }

        // G3-MEM-06 (M06-13): резервируем signature ДО IPC preview — пока preview
        // идёт (1+ сек), другой поток не может дублировать ту же задачу.
        importJobSignatures.insert(signature)

        // Wave 59: preview IPC moved off-main to avoid AppHang (5 s timeout).
        // Show interim status immediately; enqueue job after background fetch completes.
        importStatusLabel.stringValue = "Импорт: проверяем файлы..."
        let endpoint = ipcClient.endpoint
        // IMP-01: эпоха на момент постановки; отмена увеличит её, и поздний ответ будет отброшен.
        let epoch = importEpoch
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let client = IPCClient(socketPath: endpoint)
            let outcome: ImportPreviewOutcome
            do {
                let response = try client.call(
                    method: "preview_transcribe_paths",
                    params: ["paths": clean, "sample_limit": 3])
                outcome = HistoryPanelController.importPreviewOutcome(
                    result: response["result"] as? [String: Any])
            } catch {
                // IMP-04: сбой IPC — это не «аудиофайлов нет».
                outcome = .failure(error.localizedDescription)
            }
            DispatchQueue.main.async {
                self?.applyImportPreview(
                    paths: clean, sourceTag: sourceTag,
                    signature: signature, epoch: epoch, outcome: outcome)
            }
        }
    }

    /// Завершает добавление задачи в очередь — вызывается на main thread после
    /// background fetch preview. Разделение необходимо чтобы избежать захвата
    /// [String: Any] (non-Sendable) через границу concurrency.
    func applyImportPreview(
        paths: [String],
        sourceTag: String,
        signature: String,
        epoch: Int,
        outcome: ImportPreviewOutcome
    ) {
        // IMP-01: ответ, начатый до отмены, не имеет права ни ставить задачу, ни запускать
        // импорт. Резерв signature уже сбросил сам onCancelImport — здесь его не трогаем,
        // иначе можно снять резерв более новой задачи с теми же путями.
        guard epoch == importEpoch else {
            if !isImportRunning { updateImportStatusLabel() }
            return
        }
        let preview: ImportPreview
        switch outcome {
        case .success(let value):
            preview = value
        case .failure(let detail):
            importJobSignatures.remove(signature)
            importStatusLabel.stringValue = "Импорт: ошибка проверки файлов"
            showInfoAlert(
                title: "Импорт аудио",
                body: "Не удалось проверить файлы: \(detail). Повторите попытку.")
            return
        }
        if preview.audioCount == 0 {
            // M06-13: ничего не откладываем — освобождаем зарезервированный signature.
            importJobSignatures.remove(signature)
            importStatusLabel.stringValue = "Импорт: готов"
            showInfoAlert(title: "Импорт аудио", body: "Не найдено поддерживаемых аудиофайлов.")
            return
        }

        // M06-13: перепроверка перед enqueue — preview мог меняться пока шёл.
        if importQueue.count >= 30 {
            importJobSignatures.remove(signature)
            showInfoAlert(title: "Импорт аудио", body: "Очередь переполнена (макс. 30 задач). Дождитесь завершения текущих задач.")
            return
        }

        // Новая осознанная задача после отмены не должна быть стёрта «хвостом» старой отмены.
        importCancellationRequested = false
        if importSessionStartedAt == nil {
            importSessionStartedAt = Date()
            lastImportReportPath = nil
            openImportReportButton.isEnabled = false
        }
        importQueue.append(
            ImportJob(
                paths: paths,
                sourceTag: sourceTag,
                audioCount: preview.audioCount,
                folderCount: preview.folderCount,
                totalBytes: preview.totalBytes,
                byExtension: preview.byExtension
            )
        )
        importJobSignatures.insert(signature)
        importJobsPlanned += 1
        importFilesPlanned += preview.audioCount
        importBytesPlanned += preview.totalBytes
        importSourceStats[sourceTag, default: 0] += 1
        for (ext, count) in preview.byExtension {
            importFormatStats[ext, default: 0] += count
        }
        cancelImportButton.isEnabled = true
        pauseImportButton.isEnabled = true
        pauseImportButton.title = isImportPaused ? "Продолжить импорт" : "Пауза импорта"
        let extSummary = preview.byExtension
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")
        let folderLine = preview.folderCount > 1
            ? "Папок: \(preview.folderCount)\n"
            : ""
        importStatusLabel.toolTip = preview.sample.isEmpty
            ? "\(folderLine)Подготовлено файлов: \(preview.audioCount)\nОбъём: \(HistoryPanelController.formatBytes(preview.totalBytes))\nФорматы: \(extSummary)"
            : "\(folderLine)Подготовлено файлов: \(preview.audioCount)\nОбъём: \(HistoryPanelController.formatBytes(preview.totalBytes))\nФорматы: \(extSummary)\nПримеры:\n\(preview.sample.joined(separator: "\n"))"
        updateImportStatusLabel()
        processNextImportIfNeeded()
    }

    func processNextImportIfNeeded() {
        guard !isImportRunning else { return }
        // IMP-03: пустая очередь финализируется ДО проверки паузы — иначе пауза,
        // нажатая на последней задаче, оставляет сессию без итога и с мёртвыми кнопками.
        guard !importQueue.isEmpty else {
            finishImportQueueIfNeeded()
            return
        }
        guard !isImportPaused else {
            updateImportStatusLabel()
            return
        }

        isImportRunning = true
        currentImportJob = importQueue.removeFirst()
        currentImportJobStartedAt = Date()
        importProgressBar.isHidden = false
        importProgressBar.doubleValue = importJobsPlanned > 0
            ? (Double(importJobsCompleted) / Double(importJobsPlanned)) * 100.0
            : 0.0
        startImportElapsedTimer()
        updateImportStatusLabel()

        guard let job = currentImportJob else {
            isImportRunning = false
            stopImportElapsedTimer()
            return
        }
        let endpoint = ipcClient.endpoint
        let settings = settingsProvider()
        let jobPaths = job.paths
        let qualityProfile = settings.qualityProfile
        let cleanupProfile = settings.cleanupProfile
        let translationMode = settings.translationMode
        let translationStyle = settings.translationStyle
        let translateAndPaste = settings.translateAndPaste
        let startedAt = Date()
        let signature = normalizedImportSignature(jobPaths)

        // Async PR #14: отправляем transcribe_paths_async → получаем job_id → опрашиваем
        // get_transcribe_progress каждую секунду, показывая этап, file_index/total_files,
        // elapsed + ETA. Снимает блокировку IPC сокета на весь STT.
        transcribeProgressFailCount = 0
        let params: [String: Any] = [
            "paths": jobPaths,
            "quality_profile": qualityProfile,
            "cleanup_profile": cleanupProfile,
            "translation_mode": translationMode,
            "translation_style": translationStyle,
            "translate_and_paste": translateAndPaste,
        ]
        dispatchAsyncTranscribeStart(
            endpoint: endpoint,
            params: params,
            signature: signature,
            startedAt: startedAt
        )
    }

    /// Разбивка на 2 функции + explicit types уменьшает работу type-checker — Swift 6
    /// крашился SIGSEGV при объединённом closure из-за optional chaining + nested async.
    ///
    /// Swift 6 Sendable: `[String: Any]` не Sendable, поэтому сериализуем params в JSON Data
    /// (Sendable) до отправки в background thread, а в background десериализуем обратно.
    private func dispatchAsyncTranscribeStart(
        endpoint: String,
        params: [String: Any],
        signature: String,
        startedAt: Date
    ) {
        // Сериализуем params в Data на main thread — Data является Sendable, и это
        // снимает варнинг capture of non-Sendable type в @Sendable closure.
        let paramsData: Data
        do {
            paramsData = try JSONSerialization.data(withJSONObject: params)
        } catch {
            handleAsyncTranscribeStarted(
                jobID: nil,
                endpoint: endpoint,
                signature: signature,
                startedAt: startedAt
            )
            return
        }

        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async { [weak self] in
            let jobID: String? = Self.requestAsyncJobID(endpoint: endpoint, paramsData: paramsData)
            DispatchQueue.main.async {
                self?.handleAsyncTranscribeStarted(
                    jobID: jobID,
                    endpoint: endpoint,
                    signature: signature,
                    startedAt: startedAt
                )
            }
        }
    }

    /// Синхронный (в рамках background thread) IPC-вызов transcribe_paths_async.
    ///
    /// `nonisolated` — функция вызывается из background thread, без main-actor context.
    /// Принимает JSON-сериализованные params (Sendable), десериализует локально.
    nonisolated private static func requestAsyncJobID(endpoint: String, paramsData: Data) -> String? {
        guard let params = (try? JSONSerialization.jsonObject(with: paramsData)) as? [String: Any] else {
            return nil
        }
        let client = IPCClient(socketPath: endpoint)
        guard let response = try? client.call(method: "transcribe_paths_async", params: params) else {
            return nil
        }
        let result = response["result"] as? [String: Any]
        return result?["job_id"] as? String
    }

    /// Обработка ответа transcribe_paths_async на main thread.
    private func handleAsyncTranscribeStarted(
        jobID: String?,
        endpoint: String,
        signature: String,
        startedAt: Date
    ) {
        guard let jobID, !jobID.isEmpty else {
            importErrorMessages.append("Не удалось запустить асинхронную транскрибацию")
            completeImportJob(
                signature: signature,
                processed: 0,
                errors: 1,
                failed: true,
                startedAt: startedAt
            )
            return
        }
        currentTranscribeJobID = jobID
        // M06-05: отмена была запрошена до получения job_id — сразу отправляем
        // cancellation теперь, когда ID есть.
        if importCancellationPending {
            importCancellationPending = false
            sendCancelTranscribeJob(jobID: jobID, endpoint: endpoint)
        }
        startTranscribeProgressTimer(
            jobID: jobID,
            endpoint: endpoint,
            signature: signature,
            startedAt: startedAt
        )
    }

    // MARK: - Async transcribe polling (PR #14)

    /// Запускает таймер опроса get_transcribe_progress с шагом 1 секунда.
    /// При status == done|failed|cancelled останавливает таймер и вызывает completeImportJob.
    func startTranscribeProgressTimer(jobID: String, endpoint: String, signature: String, startedAt: Date) {
        stopTranscribeProgressTimer()
        transcribeProgressFailCount = 0
        transcribeProgressInFlight = false
        transcribeProgressTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                // IMP-05: один запрос опроса за раз — ответы не обгоняют друг друга и не
                // накапливаются на зависшем backend.
                guard let self, !self.transcribeProgressInFlight else { return }
                self.transcribeProgressInFlight = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let client = IPCClient(socketPath: endpoint)
                    let response = try? client.call(
                        method: "get_transcribe_progress",
                        params: ["job_id": jobID]
                    )
                    DispatchQueue.main.async {
                        self.transcribeProgressInFlight = false
                        self.handleTranscribeProgress(
                            response: response,
                            jobID: jobID,
                            signature: signature,
                            startedAt: startedAt
                        )
                    }
                }
            }
        }
    }

    func stopTranscribeProgressTimer() {
        transcribeProgressTimer?.invalidate()
        transcribeProgressTimer = nil
    }

    /// Обрабатывает один tick ответа от get_transcribe_progress.
    private func handleTranscribeProgress(
        response: [String: Any]?,
        jobID: String,
        signature: String,
        startedAt: Date
    ) {
        // Таймер мог быть сброшен параллельно (cancel, timeout).
        guard currentTranscribeJobID == jobID else { return }

        guard let result = response?["result"] as? [String: Any] else {
            // G3-MEM-06 (M06-06): потеря связи не равна провалу — backend может
            // продолжать работу. Состояние unknown/running, очередь приостанавливается,
            // сверку состояния продолжаем (таймер повторно опрашивает).
            transcribeProgressFailCount += 1
            if transcribeProgressFailCount >= HistoryPanelController.transcribeProgressLinkLostThreshold {
                importStatusLabel.stringValue = HistoryPanelController.importLinkLostStatusText
                isImportPaused = true
                pauseImportButton.title = "Продолжить импорт"
            }
            return
        }
        // Сбрасываем счётчик после любого успешного ответа.
        transcribeProgressFailCount = 0

        let status = (result["status"] as? String) ?? "running"
        let currentStage = (result["current_stage"] as? String) ?? "idle"
        let fileIndex = (result["file_index"] as? Int) ?? 0
        let totalFiles = (result["total_files"] as? Int) ?? max(currentImportJob?.audioCount ?? 0, 1)
        let elapsedSec = (result["elapsed_sec"] as? Double) ?? Date().timeIntervalSince(startedAt)
        let etaSec = (result["eta_sec"] as? Double) ?? 0

        // Обновляем статус-строку + progress bar (file_index/total_files * 100).
        let stageText = stageRu(currentStage)
        let elapsedText = mmss(elapsedSec)
        let etaText = etaSec > 0 ? mmss(etaSec) : "--:--"
        let progressText =
            "Импорт: файл \(fileIndex)/\(totalFiles) — \(stageText), прошло \(elapsedText), ETA \(etaText)"
        importStatusLabel.stringValue = importCancelNotice ?? progressText
        if totalFiles > 0 {
            importProgressBar.isHidden = false
            importProgressBar.doubleValue = Double(fileIndex) / Double(totalFiles) * 100.0
        }

        // Терминальные состояния: извлекаем items/errors, завершаем job.
        if status == "done" || status == "failed" || status == "cancelled" {
            let items = (result["items"] as? [[String: Any]]) ?? []
            let errorsList = (result["errors"] as? [String]) ?? []
            let processedFromServer = (result["processed"] as? Int) ?? items.count
            let processed = max(processedFromServer, items.count)
            let failed = (status == "failed")

            // Накапливаем тексты ошибок от backend для итогового отчёта.
            for errText in errorsList where !errText.isEmpty {
                importErrorMessages.append(errText)
            }
            if status == "cancelled" {
                importErrorMessages.append("Задача отменена пользователем")
            }

            completeImportJob(
                signature: signature,
                processed: processed,
                errors: errorsList.count + (failed ? 1 : 0),
                failed: failed,
                startedAt: startedAt
            )
        }
    }

    /// Завершение текущего ImportJob: сброс счётчиков, остановка таймеров, следующий шаг очереди.
    /// Реплицирует блок, который раньше был внутри DispatchQueue.main.async завершения sync transcribe_paths.
    private func completeImportJob(
        signature: String,
        processed: Int,
        errors: Int,
        failed: Bool,
        startedAt: Date
    ) {
        stopTranscribeProgressTimer()
        currentTranscribeJobID = nil
        transcribeProgressFailCount = 0
        // IMP-02: отложенная отмена относилась к этой задаче и не должна пережить её
        // (например, если job_id так и не пришёл).
        importCancellationPending = false
        importCancelNotice = nil

        let durationSec = Date().timeIntervalSince(startedAt)

        isImportRunning = false
        stopImportElapsedTimer()
        currentImportJobStartedAt = nil
        importJobsCompleted += 1
        importProcessedTotal += processed
        importErrorsTotal += failed ? max(errors, 1) : errors
        importDurationTotalSec += durationSec
        importJobSignatures.remove(signature)
        currentImportJob = nil
        loadInitial()

        if importCancellationRequested {
            importCancellationRequested = false
            isImportPaused = false
            discardQueuedImportJobs()
        }
        updateImportStatusLabel()
        processNextImportIfNeeded()
    }

    /// Русские подписи стадий пайплайна транскрибации для статус-строки.
    private func stageRu(_ stage: String) -> String {
        HistoryPanelController.stageRuStatic(stage)
    }

    /// Форматирует секунды в строку MM:SS (напр. 754.2 → "12:34").
    private func mmss(_ sec: Double) -> String {
        HistoryPanelController.mmssStatic(sec)
    }

    func finishImportQueueIfNeeded() {
        stopImportElapsedTimer()
        guard importJobsPlanned > 0 else {
            importStatusLabel.stringValue = "Импорт: idle"
            cancelImportButton.isEnabled = false
            pauseImportButton.isEnabled = false
            pauseImportButton.title = "Пауза импорта"
            // Планировать нечего (например, всё отменено): сбрасываем хвосты сессии.
            isImportPaused = false
            importProgressBar.isHidden = true
            importSessionStartedAt = nil
            importSourceStats.removeAll()
            importFormatStats.removeAll()
            importFilesPlanned = 0
            importBytesPlanned = 0
            return
        }
        if importJobsCompleted < importJobsPlanned {
            return
        }

        cancelImportButton.isEnabled = false
        pauseImportButton.isEnabled = false
        pauseImportButton.title = "Пауза импорта"
        isImportPaused = false
        importProgressBar.doubleValue = 100.0
        importProgressBar.isHidden = true
        let totalSec = max(0, Int(importDurationTotalSec.rounded()))
        let summary = "Импорт завершён: файлов \(importProcessedTotal)/\(importFilesPlanned), ошибок \(importErrorsTotal), задач \(importJobsCompleted), время \(totalSec)с."
        importStatusLabel.stringValue = summary
        let reportPath = writeImportQueueReport(summary: summary)
        lastImportReportPath = reportPath
        openImportReportButton.isEnabled = (reportPath != nil)
        // IMP-07: «см. отчёт» — только если отчёт реально записан.
        let errorsPreview = HistoryPanelController.errorsPreviewText(
            errorMessages: importErrorMessages, hasReport: reportPath != nil)
        if let reportPath {
            showInfoAlert(title: "Импорт аудио", body: "\(summary)\(errorsPreview)\nОтчёт: \(reportPath)")
        } else {
            importStatusLabel.stringValue = "\(summary) Отчёт не сохранён."
            showInfoAlert(
                title: "Импорт аудио",
                body: "\(summary)\(errorsPreview)\nОтчёт не сохранён (причина — в журнале агента).")
        }

        // macOS-уведомление для случая, когда пользователь переключился в другое приложение.
        sendImportNotification(
            filesProcessed: importProcessedTotal,
            errors: importErrorsTotal,
            duration: totalSec
        )
        // Звук завершения импорта (off main thread: AudioQueueXPC.Start синхронный).
        DispatchQueue.global(qos: .userInitiated).async {
            NSSound(named: "Purr")?.play()
        }

        // Сбрасываем агрегаторы для следующей очереди.
        importJobsPlanned = 0
        importJobsCompleted = 0
        importProcessedTotal = 0
        importErrorsTotal = 0
        importErrorMessages.removeAll()
        importDurationTotalSec = 0
        importSessionStartedAt = nil
        importJobSignatures.removeAll()
        importSourceStats.removeAll()
        importFormatStats.removeAll()
        importFilesPlanned = 0
        importBytesPlanned = 0
        importErrorMessages.removeAll()
    }

    func sendImportNotification(filesProcessed: Int, errors: Int, duration: Int) {
        notificationService.notify(
            title: "Krab Ear — Импорт завершён",
            body: "Файлов: \(filesProcessed), ошибок: \(errors), время: \(duration)с"
        )
    }

    func updateImportStatusLabel() {
        if isImportRunning {
            // IMP-05: таймер «прошло Xс» не имеет права затирать предупреждение о потере связи.
            if transcribeProgressFailCount >= HistoryPanelController.transcribeProgressLinkLostThreshold {
                importStatusLabel.stringValue = HistoryPanelController.importLinkLostStatusText
                return
            }
            if let importCancelNotice {
                importStatusLabel.stringValue = importCancelNotice
                return
            }
            let _ = min(importJobsPlanned, importJobsCompleted + 1)
            let avgSec = importJobsCompleted > 0 ? (importDurationTotalSec / Double(importJobsCompleted)) : 0
            let remainingJobs = max(0, importJobsPlanned - importJobsCompleted)
            let eta = Int((Double(remainingJobs) * avgSec).rounded())
            let currentFiles = currentImportJob?.audioCount ?? 0
            let currentFolders = currentImportJob?.folderCount ?? 0
            let elapsed = currentImportJobStartedAt.map { Int(Date().timeIntervalSince($0).rounded()) } ?? 0
            let folderSuffix = currentFolders > 1 ? " (\(currentFolders) папок)" : ""
            importStatusLabel.stringValue = "Импорт: \(importJobsCompleted + 1)/\(importJobsPlanned) задач" +
                (importFilesPlanned > 0 ? ", файлов \(importProcessedTotal + 1)/\(importFilesPlanned)" : ", файлов \(currentFiles)\(folderSuffix)") +
                ", \(elapsed)с" + (eta > 0 ? ", ETA ~\(eta)с" : "")
            // Update progress bar: progress by jobs completed (file-level is approximated per-job)
            let progress = importJobsPlanned > 0
                ? (Double(importJobsCompleted) / Double(importJobsPlanned)) * 100.0
                : 0.0
            importProgressBar.isHidden = false
            importProgressBar.doubleValue = progress
            return
        }
        importProgressBar.isHidden = true
        if isImportPaused {
            importStatusLabel.stringValue = "Импорт: пауза, в очереди \(importQueue.count), обработано \(importProcessedTotal)/\(importFilesPlanned)"
            return
        }
        if !importQueue.isEmpty {
            let totalFolders = importQueue.reduce(0) { $0 + $1.folderCount }
            let folderSuffix = totalFolders > 1 ? " в \(totalFolders) папках" : ""
            importStatusLabel.stringValue = "Импорт: в очереди \(importQueue.count), файлов \(importFilesPlanned)\(folderSuffix), объём \(HistoryPanelController.formatBytes(importBytesPlanned))"
            return
        }
        if importJobsPlanned > 0 && importJobsCompleted >= importJobsPlanned {
            importStatusLabel.stringValue = "Импорт: завершён"
            return
        }
        importStatusLabel.stringValue = "Импорт: idle"
    }

    func startImportElapsedTimer() {
        stopImportElapsedTimer()
        importElapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isImportRunning else { return }
                self.updateImportStatusLabel()
            }
        }
    }

    func stopImportElapsedTimer() {
        importElapsedTimer?.invalidate()
        importElapsedTimer = nil
    }

    func normalizedImportSignature(_ paths: [String]) -> String {
        HistoryPanelController.normalizedImportSignatureStatic(paths)
    }

    func writeImportQueueReport(summary: String) -> String? {
        let reportsDir = (NSString(string: "~/Library/Application Support/KrabEar/reports").expandingTildeInPath)
        do {
            try FileManager.default.createDirectory(
                atPath: reportsDir,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            NSLog("[Import] не удалось создать каталог отчётов: %@", error.localizedDescription)
            return nil
        }
        let reportPath = (reportsDir as NSString).appendingPathComponent(
            HistoryPanelController.importReportFileName(date: Date()))
        let startedText = importSessionStartedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-"
        let finishedText = ISO8601DateFormatter().string(from: Date())

        let errorsSection: String
        if importErrorMessages.isEmpty {
            errorsSection = ""
        } else {
            let bullets = importErrorMessages.map { "- \($0)" }.joined(separator: "\n")
            errorsSection = "\n\n## Errors\n\(bullets)\n"
        }

        let body = """
        # Import Queue Report

        - started_at: \(startedText)
        - finished_at: \(finishedText)
        - planned_jobs: \(importJobsPlanned)
        - completed_jobs: \(importJobsCompleted)
        - planned_files: \(importFilesPlanned)
        - processed_files: \(importProcessedTotal)
        - planned_bytes: \(importBytesPlanned)
        - errors: \(importErrorsTotal)
        - duration_sec: \(Int(importDurationTotalSec.rounded()))
        - sources: \(importSourceStats.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", "))
        - formats: \(importFormatStats.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", "))

        ## Summary
        \(summary)\(errorsSection)
        """

        do {
            try PrivateFileWriter.write(body, to: URL(fileURLWithPath: reportPath))
            return reportPath
        } catch {
            NSLog("[Import] не удалось записать отчёт: %@", error.localizedDescription)
            return nil
        }
    }
}

// MARK: - Testable static helpers (pure functions)

extension HistoryPanelController {
    /// Статическая версия stageRu — доступна без инстанцирования для юнит-тестов.
    static func stageRuStatic(_ stage: String) -> String {
        switch stage {
        case "audio_load": return "загрузка"
        case "normalize": return "нормализация"
        case "stt": return "распознавание"
        case "cleanup": return "обработка текста"
        case "diarize": return "разделение говорящих"
        case "translate": return "перевод"
        case "llm_rewrite": return "LLM-правка"
        case "idle": return "ожидание"
        default: return stage
        }
    }

    /// Статическая версия mmss — доступна без инстанцирования для юнит-тестов.
    static func mmssStatic(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded()))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Статическая версия normalizedImportSignature — для юнит-тестов.
    ///
    /// IMP-06: пути не обрезаются (край имени каталога может быть пробелом), а разделитель —
    /// NUL, который не бывает в пути: `"|"` легален в именах и склеивал разные наборы.
    static func normalizedImportSignatureStatic(_ paths: [String]) -> String {
        let normalized = paths
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted()
        return normalized.joined(separator: "\u{0}")
    }

    /// Статическая версия errorsPreview-блока — для юнит-тестов.
    /// `hasReport == false`: отчёта нет, ссылаться на него нельзя.
    static func errorsPreviewText(errorMessages: [String], hasReport: Bool = true) -> String {
        guard !errorMessages.isEmpty else { return "" }
        let shown = errorMessages.prefix(3).map { "• \($0)" }.joined(separator: "\n")
        let hint = hasReport ? " (см. отчёт)" : ""
        let more = errorMessages.count > 3 ? "\n… +ещё \(errorMessages.count - 3)\(hint)" : ""
        return "\n\nОшибки:\n\(shown)\(more)"
    }

    /// Имя файла отчёта очереди. Миллисекунды: два завершения очереди в одну секунду
    /// не затирают отчёт друг друга (PrivateFileWriter переименовывает поверх цели).
    static func importReportFileName(date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return "import_queue_\(formatter.string(from: date)).md"
    }

    /// Сколько подряд неудачных опросов прогресса считается потерей связи с backend.
    static let transcribeProgressLinkLostThreshold = 3
    static let importLinkLostStatusText =
        "Импорт: потеряна связь с backend — верификация задачи (не перезапускать)"

    static func importCancelFailureText(detail: String) -> String {
        "Не удалось отменить задачу на backend: \(detail)"
    }

    /// Результат preview: успех либо сбой проверки, а не «аудиофайлов не найдено».
    enum ImportPreviewOutcome {
        case success(ImportPreview)
        case failure(String)
    }

    /// Разбор `result` ответа `preview_transcribe_paths`. Ответ без `audio_count`
    /// (например, `{"items": [], "errors": [...]}` для пути вне разрешённых каталогов)
    /// — сбой проверки, а не ноль файлов.
    nonisolated static func importPreviewOutcome(result: [String: Any]?) -> ImportPreviewOutcome {
        guard let result else {
            return .failure("backend вернул ответ без результата")
        }
        guard let audioCount = result["audio_count"] as? Int else {
            let errors = (result["errors"] as? [String]) ?? []
            if let first = errors.first(where: { !$0.isEmpty }) {
                return .failure(first)
            }
            return .failure("в ответе backend нет audio_count")
        }
        return .success(ImportPreview(
            audioCount: audioCount,
            folderCount: (result["folder_count"] as? Int) ?? 0,
            sample: (result["sample"] as? [String]) ?? [],
            byExtension: (result["by_ext"] as? [String: Int]) ?? [:],
            totalBytes: (result["total_bytes"] as? Int) ?? 0))
    }
}

// MARK: - ImportDropZoneView

final class ImportDropZoneView: NSView {
    var onPathsDropped: (([String]) -> Void)?
    private let hintLabel = NSTextField(wrappingLabelWithString: "Перетащите сюда аудиофайлы или папки для пакетной транскрибации")
    private var isHighlighted = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = KrabEarTheme.Metrics.innerCornerRadius
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = KrabEarTheme.Colors.cardBackground.withAlphaComponent(0.25).cgColor

        registerForDraggedTypes([.fileURL])

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.alignment = .center
        hintLabel.font = KrabEarTheme.Typography.body
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.maximumNumberOfLines = 2
        hintLabel.lineBreakMode = .byWordWrapping
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            hintLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            hintLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        setHighlighted(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setHighlighted(false)
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setHighlighted(false)
        let pasteboard = sender.draggingPasteboard
        guard
            let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        else {
            return false
        }

        let paths = urls.map(\.path).filter { !$0.isEmpty }
        guard !paths.isEmpty else { return false }
        onPathsDropped?(paths)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        setHighlighted(false)
        super.concludeDragOperation(sender)
    }

    private func setHighlighted(_ value: Bool) {
        guard isHighlighted != value else { return }
        isHighlighted = value
        layer?.borderColor = value
            ? KrabEarTheme.Colors.accent.cgColor
            : NSColor.separatorColor.cgColor
        layer?.backgroundColor = value
            ? KrabEarTheme.Colors.accent.withAlphaComponent(0.15).cgColor
            : KrabEarTheme.Colors.cardBackground.withAlphaComponent(0.25).cgColor
        hintLabel.textColor = value ? KrabEarTheme.Colors.accent : NSColor.secondaryLabelColor
    }
}
