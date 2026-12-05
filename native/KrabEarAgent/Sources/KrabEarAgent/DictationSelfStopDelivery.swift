/*
 DictationSelfStopDelivery — что делать с результатом диктовки, которая
 остановилась сама.

 Обычная диктовка вставляется в приложение, где началась (захваченная цель всегда
 побеждает). После самоостановки пользователь мог давно уйти, поэтому вставка
 разрешена только свежему результату в том же приложении
 (`DictationSelfStopPastePolicy`). Иначе приложение не активируется и ничего не
 вставляется: текст остаётся в «последнем результате», в истории и, если это
 разрешает настройка буфера, в буфере обмена.
*/

import AppKit
import Foundation

extension AgentAppDelegate {

    /// Держит ли незабранный результат локальный флаг записи при этом снимке.
    /// Идущий stop не считается препятствием: повторное нажатие во время
    /// получения результата не должно «освобождать» диктовку.
    func keepsLocalDictationForSelfStop(_ snapshot: RecordingStateSnapshot) -> Bool {
        guard isSelfStoppedDictation(activeGenerationToken) else { return false }
        var local = dictationSelfStopLocalState()
        local.isProcessing = false
        return DictationSelfStopPolicy.evidence(local: local, snapshot: snapshot) != .absent
    }

    /// Почему результат нельзя вставить сейчас; nil — можно.
    func selfStopPasteHold(
        detectedAt: ContinuousClock.Instant?,
        target: NSRunningApplication?
    ) -> DictationSelfStopPasteHold? {
        let now = dictationSelfStopWatch.now()
        let aliveTarget = target.flatMap { $0.isTerminated ? nil : $0 }
        return DictationSelfStopPastePolicy.holdReason(
            elapsedSinceDetection: detectedAt.map { $0.duration(to: now) } ?? .zero,
            targetPID: aliveTarget?.processIdentifier,
            frontmostPID: pasteFrontmostApplication()?.processIdentifier
        )
    }

    /// Сохранить текст там, откуда его можно взять, не активируя и не вставляя.
    /// Streaming paste намеренно не финализируется: он вставил бы в активное окно.
    func holdSelfStoppedResult(
        text: String,
        historyId: String?,
        reason: DictationSelfStopPasteHold
    ) {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }
        logger.warn("Результат самоостановившейся диктовки не вставлен: \(reason)")
        // Обычный ответ stop уже заполнил «последний результат» вместе с переводом.
        if lastResult?.finalText.trimmingCharacters(in: .whitespacesAndNewlines) != cleanText {
            lastResult = LastTranscriptionSnapshot(
                finalText: cleanText,
                originalText: cleanText,
                translatedText: "",
                historyId: historyId,
                translationMode: "off",
                translationStatus: "not_requested"
            )
        }
        let copied: Bool? = DictationSelfStopPastePolicy.copiesHeldText(
            autoPaste: settings.autoPaste, clipboardMode: settings.clipboardMode
        ) ? pasteService.putToClipboard(cleanText) : nil
        // «Последний результат» живёт в меню; без значка в headless его не взять.
        if settings.mode != "menubar" {
            ensureStatusItem()
            refreshStatusItemTitle()
        }
        rebuildStatusMenu()
        ensureHistoryItem(text: cleanText, existingId: historyId) { [weak self] id in
            guard let self else { return }
            self.markPasteStatus(historyId: id, status: "failed")
            self.historyPanel?.onHistoryDidUpdate()
            self.notify(
                title: "Krab Ear",
                body: DictationSelfStopNotice.held(reason, inHistory: id != nil, copied: copied)
            )
        }
    }

    /// Аналог `recoverFromPreviewFallback` для самоостановившейся диктовки:
    /// решение о вставке принимается в момент доставки превью-текста.
    func recoverSelfStoppedPreview(
        reason: String,
        detectedAt: ContinuousClock.Instant?,
        target: NSRunningApplication?,
        failureMessage: String
    ) {
        logger.warn("Fallback из realtime preview после самоостановки: \(reason)")
        let client = ipcClient
        Task { @MainActor [weak self] in
            let state = try? await client.callAsync(
                method: "get_recording_state",
                params: [:],
                timeoutSec: IPCClient.quickTimeoutSec
            )
            guard let self else { return }
            let raw = (state?["result"] as? [String: Any])?["preview_text"] as? String
            let preview = self.sanitizePreviewFallbackText(raw ?? "")
            guard preview.count >= 8 else {
                self.notify(title: "Krab Ear", body: failureMessage)
                return
            }
            let added = try? await client.callAsync(
                method: "add_history_item",
                params: ["text": preview, "paste_status": "failed"],
                timeoutSec: IPCClient.quickTimeoutSec
            )
            let historyId = (added?["result"] as? [String: Any])?["id"] as? String
            if let hold = self.selfStopPasteHold(detectedAt: detectedAt, target: target) {
                self.holdSelfStoppedResult(text: preview, historyId: historyId, reason: hold)
            } else {
                self.handleTranscriptionResult(
                    text: preview, historyId: historyId, pasteTargetOverride: target
                )
            }
            self.notify(title: "Krab Ear", body: "Использован fallback realtime-текста: \(reason)")
        }
    }
}
