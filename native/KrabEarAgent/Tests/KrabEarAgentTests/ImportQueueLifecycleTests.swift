/*
 ImportQueueLifecycleTests — карточка K4 (импорт аудио, находки IMP-01…IMP-07).

 Реальный HistoryPanelController без окна (`windowFactory: { nil }`), без живого IPC
 (провайдер всегда отказывает) и без записи отчётов: состояние очереди выставляется
 напрямую, финализация с `importJobsPlanned > 0` в тестах не запускается (она пишет
 отчёт в Application Support, шлёт уведомление и играет звук).
*/

import AppKit
import XCTest
@testable import KrabEarAgent

@MainActor
// XCTest вызывает синхронные lifecycle hooks вне actor-аннотации;
// всё изменяемое состояние этого финального класса защищено MainActor.
final class ImportQueueLifecycleTests: XCTestCase, @unchecked Sendable {

    private var controllers: [HistoryPanelController] = []

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            QuietTestUI.install(in: self)
            _ = NSApplication.shared
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated { controllers.removeAll() }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeController() -> HistoryPanelController {
        let ipc = IPCClient(socketPath: "/unused", socketProvider: RefusingImportProvider())
        let controller = HistoryPanelController(
            ipcClient: ipc, plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default }, settingsUpdater: { _ in .default },
            onToggleRecording: {}, onRestartAgent: {}, onStopAgent: {},
            onPasteHistoryItem: { _ in }, onSwapRuEsDirection: {}, windowFactory: { nil }
        )
        controllers.append(controller)
        return controller
    }

    private func job(
        _ path: String, files: Int = 2, bytes: Int = 100,
        source: String = "drop_zone", ext: [String: Int] = ["mp3": 2]
    ) -> HistoryPanelController.ImportJob {
        HistoryPanelController.ImportJob(
            paths: [path], sourceTag: source, audioCount: files,
            folderCount: 1, totalBytes: bytes, byExtension: ext)
    }

    private func preview(files: Int = 3) -> HistoryPanelController.ImportPreviewOutcome {
        .success(HistoryPanelController.ImportPreview(
            audioCount: files, folderCount: 1, sample: [], byExtension: ["mp3": files], totalBytes: 10))
    }

    private func sourceText(_ name: String = "HistoryPanelController+Import.swift") throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KrabEarAgent/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Тело функции: от `func <name>(` до следующего объявления метода на том же уровне.
    private func body(of name: String, in source: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: "func \(name)("), "нет func \(name)")
        let rest = source[start.upperBound...]
        let markers = ["\n    func ", "\n    private func ", "\n    @objc func ", "\n    nonisolated ",
                       "\n    static func ", "\n    private static func "]
        let end = markers.compactMap { rest.range(of: $0)?.lowerBound }.min() ?? rest.endIndex
        return String(rest[..<end])
    }

    // MARK: - IMP-01: поздний preview после отмены

    /// Пауза + задача X в очереди, preview B в полёте, «Отмена», затем приходит preview B:
    /// раньше B ставился в очередь и стартовал вопреки отмене.
    func test_imp01_stalePreviewAfterCancel_isDropped() {
        let c = makeController()
        c.isImportPaused = true
        c.importQueue = [job("/x")]
        c.importJobsPlanned = 1
        c.importFilesPlanned = 2
        c.importJobSignatures = ["/x"]

        let epoch = c.importEpoch               // enqueueImport(B) запомнил эпоху…
        c.importJobSignatures.insert("/b")      // …и зарезервировал signature
        c.onCancelImport()                      // отмена, пока preview B в полёте

        c.applyImportPreview(
            paths: ["/b"], sourceTag: "drop_zone", signature: "/b", epoch: epoch, outcome: preview())

        XCTAssertTrue(c.importQueue.isEmpty, "поздний preview не должен ставить задачу")
        XCTAssertFalse(c.isImportRunning, "и тем более запускать импорт")
        XCTAssertNil(c.currentImportJob)
        XCTAssertEqual(c.importJobsPlanned, 0)
        XCTAssertEqual(c.importFilesPlanned, 0)
        XCTAssertFalse(c.importJobSignatures.contains("/b"))
    }

    func test_imp01_cancelBumpsEpoch() {
        let c = makeController()
        c.importQueue = [job("/x")]
        c.importJobsPlanned = 1
        let before = c.importEpoch
        c.onCancelImport()
        XCTAssertNotEqual(c.importEpoch, before)
    }

    /// Контроль: preview, начатый ПОСЛЕ отмены, принимается (пауза — чтобы импорт не стартовал).
    func test_imp01_freshPreviewAfterCancel_isAccepted() {
        let c = makeController()
        c.importQueue = [job("/x")]
        c.importJobsPlanned = 1
        c.onCancelImport()

        c.isImportPaused = true
        c.importJobSignatures.insert("/b")
        c.applyImportPreview(
            paths: ["/b"], sourceTag: "drop_zone", signature: "/b", epoch: c.importEpoch,
            outcome: preview(files: 3))

        XCTAssertEqual(c.importQueue.count, 1)
        XCTAssertEqual(c.importJobsPlanned, 1)
        XCTAssertEqual(c.importFilesPlanned, 3)
        XCTAssertTrue(c.importJobSignatures.contains("/b"))
        XCTAssertFalse(c.isImportRunning)
    }

    /// Поздний ответ не снимает резерв более новой задачи с теми же путями.
    func test_imp01_stalePreview_doesNotReleaseNewerReservation() {
        let c = makeController()
        c.importQueue = [job("/x")]
        c.importJobsPlanned = 1
        let staleEpoch = c.importEpoch
        c.onCancelImport()
        c.importJobSignatures.insert("/b")      // новая постановка тех же путей после отмены

        c.applyImportPreview(
            paths: ["/b"], sourceTag: "drop_zone", signature: "/b", epoch: staleEpoch, outcome: preview())

        XCTAssertTrue(c.importJobSignatures.contains("/b"))
    }

    func test_imp01_applyImportPreview_checksEpochBeforeAppend() throws {
        let fn = try body(of: "applyImportPreview", in: try sourceText())
        let guardAt = try XCTUnwrap(fn.range(of: "epoch == importEpoch"), "нет сверки эпохи")
        let appendAt = try XCTUnwrap(fn.range(of: "importQueue.append("))
        XCTAssertLessThan(guardAt.lowerBound, appendAt.lowerBound, "эпоха должна проверяться до append")
    }

    // MARK: - IMP-02: отмена и счётчики/флаги

    func test_imp02_cancelPausedQueue_rollsBackPlanAndLeavesNoStickyFlags() {
        let c = makeController()
        c.isImportPaused = true
        c.importQueue = [
            job("/x", files: 2, bytes: 100, source: "drop_zone", ext: ["mp3": 2]),
            job("/y", files: 3, bytes: 50, source: "open_panel", ext: ["wav": 3]),
        ]
        c.importJobsPlanned = 2
        c.importFilesPlanned = 5
        c.importBytesPlanned = 150
        c.importSourceStats = ["drop_zone": 1, "open_panel": 1]
        c.importFormatStats = ["mp3": 2, "wav": 3]
        c.importJobSignatures = ["/x", "/y"]

        c.onCancelImport()

        XCTAssertTrue(c.importQueue.isEmpty)
        XCTAssertEqual(c.importJobsPlanned, 0, "план не должен остаться завышенным")
        XCTAssertEqual(c.importFilesPlanned, 0)
        XCTAssertEqual(c.importBytesPlanned, 0)
        XCTAssertTrue(c.importSourceStats.isEmpty)
        XCTAssertTrue(c.importFormatStats.isEmpty)
        XCTAssertTrue(c.importJobSignatures.isEmpty)
        XCTAssertFalse(c.isImportPaused)
        XCTAssertFalse(c.importCancellationRequested, "нет активной задачи — флаг не должен залипнуть")
        XCTAssertFalse(c.importCancellationPending, "иначе следующий импорт отменится сам")
        XCTAssertEqual(c.importStatusLabel.stringValue, "Импорт: idle")
        XCTAssertFalse(c.cancelImportButton.isEnabled)
    }

    func test_imp02_cancelRunning_keepsCurrentJobInPlanAndDropsQueued() {
        let c = makeController()
        c.isImportRunning = true
        c.currentImportJob = job("/a", files: 2, bytes: 100)
        c.importQueue = [job("/b", files: 4, bytes: 10), job("/c", files: 6, bytes: 20)]
        c.importJobsPlanned = 3
        c.importFilesPlanned = 12
        c.importBytesPlanned = 130
        c.importJobSignatures = ["/a", "/b", "/c"]

        c.onCancelImport()

        XCTAssertEqual(c.importJobsPlanned, 1, "текущая задача остаётся в плане, чтобы сессия финализировалась")
        XCTAssertEqual(c.importFilesPlanned, 2)
        XCTAssertEqual(c.importBytesPlanned, 100)
        XCTAssertEqual(c.importJobSignatures, ["/a"])
        XCTAssertTrue(c.importCancellationRequested)
        XCTAssertTrue(c.importCancellationPending, "job_id ещё не пришёл — отмена отложена")
        XCTAssertTrue(c.isImportRunning)
    }

    func test_imp02_cancelFailureIsSurfacedOnlyForActiveJob() {
        let c = makeController()
        c.currentTranscribeJobID = "j1"
        c.handleCancelTranscribeFailure(jobID: "j1", detail: "нет сокета")
        XCTAssertEqual(c.importErrorMessages,
                       [HistoryPanelController.importCancelFailureText(detail: "нет сокета")])

        c.importErrorMessages.removeAll()
        c.handleCancelTranscribeFailure(jobID: "old", detail: "нет сокета")
        XCTAssertTrue(c.importErrorMessages.isEmpty, "задача уже завершилась — ошибка отмены не нужна")
    }

    func test_imp02_cancelUsesErrorAwareSender() throws {
        let source = try sourceText()
        XCTAssertFalse(source.contains("_ = try? client.call(method: \"cancel_transcribe_job\""),
                       "ошибка cancel_transcribe_job не должна проглатываться")
        XCTAssertTrue(source.contains("sendCancelTranscribeJob("))
    }

    // MARK: - Отмена: ответ backend `cancelled`

    func test_cancelReply_decodesCancelledFlag() {
        XCTAssertEqual(CancelTranscribeReply.decode(["ok": true, "result": ["cancelled": true]]), .accepted)
        XCTAssertEqual(CancelTranscribeReply.decode(["ok": true, "result": ["cancelled": false]]), .refused)
        XCTAssertEqual(CancelTranscribeReply.decode(["ok": true, "result": [String: Any]()]), .unknown)
        XCTAssertEqual(CancelTranscribeReply.decode(["ok": true]), .unknown)
        XCTAssertEqual(CancelTranscribeReply.decode(nil), .unknown)
        XCTAssertNil(CancelTranscribeReply.accepted.unconfirmedDetail)
        XCTAssertNotNil(CancelTranscribeReply.refused.unconfirmedDetail)
        XCTAssertNotNil(CancelTranscribeReply.unknown.unconfirmedDetail)
    }

    func test_unconfirmedCancel_isShownAndSurvivesStatusRefresh() {
        let c = makeController()
        c.currentTranscribeJobID = "j1"
        c.isImportRunning = true
        c.importJobsPlanned = 1
        c.cancelImportButton.isEnabled = false

        c.handleCancelTranscribeReply(jobID: "j1", reply: .refused)

        XCTAssertEqual(c.importStatusLabel.stringValue, CancelTranscribeReply.unconfirmedStatusText)
        XCTAssertEqual(c.importErrorMessages.count, 1)
        XCTAssertTrue(c.cancelImportButton.isEnabled, "отмену можно повторить")
        c.updateImportStatusLabel()  // тик таймера «прошло Xс» не затирает предупреждение
        XCTAssertEqual(c.importStatusLabel.stringValue, CancelTranscribeReply.unconfirmedStatusText)

        c.currentTranscribeJobID = nil  // повтор без job_id: IPC не уходит, предупреждение снимается
        c.onCancelImport()
        XCTAssertNil(c.importCancelNotice)
    }

    func test_acceptedOrStaleCancelReply_addsNoWarning() {
        let c = makeController()
        c.currentTranscribeJobID = "j1"
        c.handleCancelTranscribeReply(jobID: "j1", reply: .accepted)
        c.handleCancelTranscribeReply(jobID: "old", reply: .refused)
        XCTAssertTrue(c.importErrorMessages.isEmpty)
        XCTAssertNil(c.importCancelNotice)
    }

    func test_cancelSender_readsBackendReply() throws {
        let fn = try body(of: "sendCancelTranscribeJob", in: try sourceText())
        XCTAssertTrue(fn.contains("CancelTranscribeReply.decode(response)"), "ответ cancelled не отбрасывается")
        XCTAssertTrue(fn.contains("handleCancelTranscribeReply(jobID: jobID, reply: reply)"))
    }

    // MARK: - IMP-03: пауза на последней задаче

    func test_imp03_emptyQueueWhilePaused_finalizesInsteadOfHanging() {
        let c = makeController()
        c.isImportPaused = true
        c.pauseImportButton.isEnabled = true
        c.cancelImportButton.isEnabled = true

        c.processNextImportIfNeeded()

        XCTAssertFalse(c.isImportPaused, "пауза не должна переживать пустую очередь")
        XCTAssertFalse(c.pauseImportButton.isEnabled)
        XCTAssertFalse(c.cancelImportButton.isEnabled)
        XCTAssertEqual(c.importStatusLabel.stringValue, "Импорт: idle")
    }

    func test_imp03_processNext_finalizesBeforePauseGuard() throws {
        let fn = try body(of: "processNextImportIfNeeded", in: try sourceText())
        let finish = try XCTUnwrap(fn.range(of: "finishImportQueueIfNeeded()"))
        let pause = try XCTUnwrap(fn.range(of: "guard !isImportPaused"))
        XCTAssertLessThan(finish.lowerBound, pause.lowerBound)
    }

    // MARK: - IMP-04: сбой preview ≠ «файлов нет»

    func test_imp04_previewOutcome_nilResultIsFailure() {
        guard case .failure = HistoryPanelController.importPreviewOutcome(result: nil) else {
            return XCTFail("ответ без result — сбой проверки")
        }
    }

    func test_imp04_previewOutcome_errorsWithoutAudioCountIsFailureWithDetail() {
        let outcome = HistoryPanelController.importPreviewOutcome(
            result: ["items": [], "processed": 0, "errors": ["Path outside allowed directories: /etc"]])
        guard case .failure(let detail) = outcome else { return XCTFail("ожидался сбой") }
        XCTAssertTrue(detail.contains("outside allowed"))
    }

    func test_imp04_previewOutcome_zeroAudioCountIsSuccess() {
        let outcome = HistoryPanelController.importPreviewOutcome(result: ["audio_count": 0, "folder_count": 0])
        guard case .success(let preview) = outcome else { return XCTFail("честный ноль — это успех") }
        XCTAssertEqual(preview.audioCount, 0)
    }

    func test_imp04_previewOutcome_parsesFields() {
        let outcome = HistoryPanelController.importPreviewOutcome(result: [
            "audio_count": 4, "folder_count": 2, "sample": ["a.mp3"], "by_ext": [".mp3": 4], "total_bytes": 99,
        ])
        guard case .success(let preview) = outcome else { return XCTFail("ожидался успех") }
        XCTAssertEqual(preview.audioCount, 4)
        XCTAssertEqual(preview.folderCount, 2)
        XCTAssertEqual(preview.sample, ["a.mp3"])
        XCTAssertEqual(preview.byExtension, [".mp3": 4])
        XCTAssertEqual(preview.totalBytes, 99)
    }

    func test_imp04_failedPreview_reportsCheckErrorAndReleasesSignature() {
        let c = makeController()
        c.importJobSignatures = ["/b"]
        c.applyImportPreview(
            paths: ["/b"], sourceTag: "drop_zone", signature: "/b", epoch: c.importEpoch,
            outcome: .failure("нет сокета"))

        XCTAssertEqual(c.importStatusLabel.stringValue, "Импорт: ошибка проверки файлов")
        XCTAssertFalse(c.importJobSignatures.contains("/b"))
        XCTAssertTrue(c.importQueue.isEmpty)
    }

    func test_imp04_zeroFilesPreview_keepsNoAudioPath() {
        let c = makeController()
        c.importJobSignatures = ["/b"]
        c.applyImportPreview(
            paths: ["/b"], sourceTag: "drop_zone", signature: "/b", epoch: c.importEpoch, outcome: preview(files: 0))

        XCTAssertEqual(c.importStatusLabel.stringValue, "Импорт: готов")
        XCTAssertFalse(c.importJobSignatures.contains("/b"))
    }

    func test_imp04_enqueueImport_doesNotSwallowIPCErrorWithTry() throws {
        let fn = try body(of: "enqueueImport", in: try sourceText())
        XCTAssertFalse(fn.contains("try? client.call"), "ошибка preview не должна превращаться в ноль файлов")
    }

    // MARK: - IMP-05: опрос и предупреждение о связи

    func test_imp05_elapsedTickDoesNotOverwriteLinkLostWarning() {
        let c = makeController()
        c.isImportRunning = true
        c.importJobsPlanned = 1
        c.transcribeProgressFailCount = HistoryPanelController.transcribeProgressLinkLostThreshold

        c.updateImportStatusLabel()

        XCTAssertEqual(c.importStatusLabel.stringValue, HistoryPanelController.importLinkLostStatusText)
        XCTAssertTrue(c.importStatusLabel.stringValue.contains("потеряна связь"))
    }

    func test_imp05_runningWithoutLinkLoss_showsNormalStatus() {
        let c = makeController()
        c.isImportRunning = true
        c.importJobsPlanned = 1
        c.transcribeProgressFailCount = 0

        c.updateImportStatusLabel()

        XCTAssertTrue(c.importStatusLabel.stringValue.hasPrefix("Импорт: 1/1 задач"))
    }

    func test_imp05_progressTimer_hasInFlightGuard() throws {
        let fn = try body(of: "startTranscribeProgressTimer", in: try sourceText())
        let guardAt = try XCTUnwrap(fn.range(of: "!self.transcribeProgressInFlight"), "нет in-flight гарда")
        let callAt = try XCTUnwrap(fn.range(of: "get_transcribe_progress"))
        XCTAssertLessThan(guardAt.lowerBound, callAt.lowerBound)
        XCTAssertTrue(fn.contains("self.transcribeProgressInFlight = false"), "флаг должен сниматься в main-блоке")
    }

    // MARK: - IMP-06: сигнатура и пути

    func test_imp06_signature_pipeInNameDoesNotCollide() {
        let a = HistoryPanelController.normalizedImportSignatureStatic(["/x/a|/y"])
        let b = HistoryPanelController.normalizedImportSignatureStatic(["/x/a", "/y"])
        XCTAssertNotEqual(a, b)
    }

    func test_imp06_signature_keepsTrailingSpaceInName() {
        let a = HistoryPanelController.normalizedImportSignatureStatic(["/a/Звонки /b.mp3 "])
        let b = HistoryPanelController.normalizedImportSignatureStatic(["/a/Звонки /b.mp3"])
        XCTAssertNotEqual(a, b)
    }

    func test_imp06_enqueueImport_doesNotTrimPaths() throws {
        let fn = try body(of: "enqueueImport", in: try sourceText())
        XCTAssertFalse(fn.contains(".map { $0.trimmingCharacters"), "путь отправляется в backend как есть")
    }

    // MARK: - IMP-07: отчёт

    func test_imp07_errorsPreview_withoutReport_doesNotReferToReport() {
        let msgs = ["e1", "e2", "e3", "e4", "e5"]
        let without = HistoryPanelController.errorsPreviewText(errorMessages: msgs, hasReport: false)
        XCTAssertFalse(without.contains("см. отчёт"))
        XCTAssertTrue(without.contains("+ещё 2"))
        let with = HistoryPanelController.errorsPreviewText(errorMessages: msgs, hasReport: true)
        XCTAssertTrue(with.contains("см. отчёт"))
        XCTAssertEqual(HistoryPanelController.errorsPreviewText(errorMessages: msgs), with, "по умолчанию отчёт есть")
    }

    func test_imp07_reportFileName_distinguishesSubSecondDates() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        let a = HistoryPanelController.importReportFileName(date: t)
        let b = HistoryPanelController.importReportFileName(date: t.addingTimeInterval(0.5))
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix("import_queue_"))
        XCTAssertTrue(a.hasSuffix(".md"))
    }

    func test_imp07_reportWriteFailure_isNotSilent() throws {
        let source = try sourceText()
        XCTAssertTrue(source.contains("Отчёт не сохранён"))
        let fn = try body(of: "writeImportQueueReport", in: source)
        XCTAssertFalse(fn.contains("catch {\n            return nil"), "ошибка записи должна логироваться")
    }
}

private struct RefusingImportProvider: IPCSocketProviding {
    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        throw IPCError.socketConnectFailed("тестовый провайдер")
    }
}
