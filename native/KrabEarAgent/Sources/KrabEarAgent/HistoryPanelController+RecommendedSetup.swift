/*
 Рекомендованная настройка (A1): секция Настроек с превью dry_run
 apply_recommended_setup + кнопками «Применить рекомендуемое» / «Отменить последнее».

 IPC-контракт:
   - apply_recommended_setup {dry_run: true}
       -> result {ok, dry_run, tier, applied: [{key, old_value, new_value, restart_required}],
                  skipped: [{key, reason}], rationale, snapshot_id, restart_required}
   - apply_recommended_setup {dry_run: false} -> тот же shape, snapshot_id заполнен.
   - list_settings_backups {limit: 10} -> {backups: [{backup_id, ts, reason, ...}]}
     — БЕЗ server-side фильтра по reason; секция фильтрует клиентски
     reason == "before_recommended_setup", берёт САМЫЙ СВЕЖИЙ (backups отсортированы
     от новых к старым, см. settings_service.py handle_list_settings_backups).
   - restore_settings_backup {backup_id} -> {restored_settings, backup_id[, warning,
     dropped_fields]}.

 Архитектура (зеркало HistoryPanelController+Calibration.swift):
   - buildRecommendedSetupSection() / cdBuildRecommendedSetupSection()
   - fetchAndRebuildRecommendedSetupCard(isClaudeDesign:) — dry_run превью, off-main.
   - onApplyRecommendedSetup(_:) — apply_recommended_setup{dry_run:false} off-main.
   - onUndoLastRecommendedSetup(_:) — находит последний backup с
     reason=before_recommended_setup, restore_settings_backup off-main.

 Правила AGENT-3: IPC строго DispatchQueue.global, UI-мутации строго main.
 Визуал — docs/design-briefs/2026-07-07-recommended-setup-ui.md (agy, отдельно).
*/

import AppKit
import Foundation

private enum RecommendedSetupAssocKeys {
    nonisolated(unsafe) static var card: UInt8 = 0
    nonisolated(unsafe) static var cdCard: UInt8 = 0
    nonisolated(unsafe) static var lastPreview: UInt8 = 0
}

/// Отмена при неизвестной политике приватности не вызывается: backend всё равно
/// откажет, а `performSettingsMutation` к этому моменту уже поставил бы отметку
/// неподтверждённой записи privacy и не назвал бы причину. Прежняя отметка не
/// трогается. Сбой чтения или ответ без поля — поведение прежнее.
enum RecommendedSetupUndoPreflight {
    /// Причина отказа для владельца; nil — отмену можно отправлять.
    static func refusal(settings: [String: Any]?) -> String? {
        guard settings?["privacy_policy_state"] as? String == "unknown" else { return nil }
        return IPCPrivacyPolicyUnknownRefusal().errorDescription
    }
}

struct RecommendedSetupPreview {
    let tier: String
    let applied: [[String: Any]]
    let skipped: [[String: Any]]
    let rationale: String
}

extension HistoryPanelController {

    @MainActor
    func buildRecommendedSetupSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "recommended_setup",
            title: "Рекомендованная настройка",
            isExpanded: false,
            iconSymbol: "wand.and.stars"
        )
        let card = ThemeCardView()
        let loadingLabel = NSTextField(labelWithString: "Загрузка...")
        loadingLabel.font = KrabEarTheme.Typography.caption
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        card.contentStackView.addArrangedSubview(loadingLabel)

        objc_setAssociatedObject(self, &RecommendedSetupAssocKeys.card, card, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        section.contentStackView.addArrangedSubview(card)
        fetchAndRebuildRecommendedSetupCard(isClaudeDesign: false)
        return section
    }

    @MainActor
    func cdBuildRecommendedSetupSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_recommended_setup", title: "Рекомендованная настройка", isExpanded: false
        )
        let card = CDSettingsCardView()
        let loadingLabel = NSTextField(labelWithString: "Загрузка...")
        loadingLabel.font = .systemFont(ofSize: 12, weight: .regular)
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary
        card.contentStackView.addArrangedSubview(loadingLabel)

        objc_setAssociatedObject(self, &RecommendedSetupAssocKeys.cdCard, card, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        section.contentStackView.addArrangedSubview(card)
        fetchAndRebuildRecommendedSetupCard(isClaudeDesign: true)
        return section
    }

    func fetchAndRebuildRecommendedSetupCard(isClaudeDesign: Bool) {
        let ipc = ipcClient
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var preview: RecommendedSetupPreview?
            do {
                let resp = try ipc.call(method: "apply_recommended_setup", params: ["dry_run": true])
                let result = resp["result"] as? [String: Any] ?? [:]
                // M07-05: без подтверждённого ok (например ok=false) — не показываем preview.
                guard result["ok"] as? Bool == true else {
                    preview = nil
                    return
                }
                preview = RecommendedSetupPreview(
                    tier: (result["tier"] as? String) ?? "low",
                    applied: (result["applied"] as? [[String: Any]]) ?? [],
                    skipped: (result["skipped"] as? [[String: Any]]) ?? [],
                    rationale: (result["rationale"] as? String) ?? ""
                )
            } catch {
                preview = nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                objc_setAssociatedObject(
                    self, &RecommendedSetupAssocKeys.lastPreview, preview,
                    .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                )
                if isClaudeDesign {
                    self.rebuildCDRecommendedSetupCard(preview: preview)
                } else {
                    self.rebuildGeminiRecommendedSetupCard(preview: preview)
                }
            }
        }
    }

    @MainActor
    private func rebuildGeminiRecommendedSetupCard(preview: RecommendedSetupPreview?) {
        guard let card = objc_getAssociatedObject(self, &RecommendedSetupAssocKeys.card) as? ThemeCardView else { return }
        for v in card.contentStackView.arrangedSubviews {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let preview else {
            let fallback = NSTextField(labelWithString: "Нет данных — бэкенд недоступен")
            fallback.font = KrabEarTheme.Typography.caption
            fallback.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(fallback)
            return
        }
        let summary = NSTextField(labelWithString:
            "Класс: \(preview.tier). Будет включено: \(preview.applied.count). Пропущено: \(preview.skipped.count).")
        summary.font = KrabEarTheme.Typography.captionMedium
        card.contentStackView.addArrangedSubview(summary)
        if !preview.rationale.isEmpty {
            let rationale = NSTextField(wrappingLabelWithString: preview.rationale)
            rationale.font = KrabEarTheme.Typography.caption
            rationale.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(rationale)
        }
        card.contentStackView.addArrangedSubview(recommendedSetupButtonRow(isClaudeDesign: false))
    }

    @MainActor
    private func rebuildCDRecommendedSetupCard(preview: RecommendedSetupPreview?) {
        guard let card = objc_getAssociatedObject(self, &RecommendedSetupAssocKeys.cdCard) as? CDSettingsCardView else { return }
        for v in card.contentStackView.arrangedSubviews {
            card.contentStackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let preview else {
            let fallback = NSTextField(labelWithString: "Нет данных — бэкенд недоступен")
            fallback.font = .systemFont(ofSize: 12, weight: .regular)
            fallback.textColor = KrabEarTheme.Colors.textSecondary
            card.contentStackView.addArrangedSubview(fallback)
            return
        }
        let summary = NSTextField(labelWithString:
            "Класс: \(preview.tier). Будет включено: \(preview.applied.count). Пропущено: \(preview.skipped.count).")
        summary.font = .systemFont(ofSize: 12, weight: .regular)
        card.contentStackView.addArrangedSubview(summary)
        card.contentStackView.addArrangedSubview(recommendedSetupButtonRow(isClaudeDesign: true))
    }

    @MainActor
    private func recommendedSetupButtonRow(isClaudeDesign: Bool) -> NSView {
        let applyButton = ThemePrimaryButton(
            title: "Применить рекомендуемое", target: self,
            action: #selector(onApplyRecommendedSetup(_:))
        )
        let undoButton = ThemeSecondaryButton(
            title: "Отменить последнее", target: self,
            action: #selector(onUndoLastRecommendedSetup(_:))
        )
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = KrabEarTheme.Metrics.standard
        stack.addArrangedSubview(applyButton)
        stack.addArrangedSubview(undoButton)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(spacer)
        return stack
    }

    @objc func onApplyRecommendedSetup(_ sender: NSButton) {
        let ipc = ipcClient
        sender.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var ok = false
            var snapshotId: String?
            do {
                let resp = try ipc.call(method: "apply_recommended_setup", params: ["dry_run": false])
                let result = resp["result"] as? [String: Any]
                // M07-05: ok==true обязателен.
                ok = result?["ok"] as? Bool == true
                if ok {
                    snapshotId = result?["snapshot_id"] as? String
                }
            } catch {
                ok = false
            }
            // G3-MEM-07 (M07-14): привязываем snapshot конкретного применения.
            self.lastRecommendedSetupSnapshotId = snapshotId
            DispatchQueue.main.async { [weak self] in
                sender.isEnabled = true
                self?.recommendedSetupShowToast(ok ? "Рекомендованная настройка применена" : "Не удалось применить")
            }
            self.fetchAndRebuildRecommendedSetupCard(isClaudeDesign: false)
            self.fetchAndRebuildRecommendedSetupCard(isClaudeDesign: true)
        }
    }

    @objc func onUndoLastRecommendedSetup(_ sender: NSButton) {
        sender.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { sender.isEnabled = true }
            var message = "Нет сохранённого снимка для отмены"
            // G3-MEM-07 (M07-14): Undo привязан к snapshot_id конкретного применения,
            // а не к последнему backup по reason (мог откатить более поздние настройки).
            var targetId = self.lastRecommendedSetupSnapshotId
            if targetId == nil {
                do {
                    let resp = try await ipcClient.callAsync(method: "list_settings_backups", params: ["limit": 10])
                    let backups = (resp["result"] as? [String: Any])?["backups"] as? [[String: Any]] ?? []
                    if let last = backups.first(where: { ($0["reason"] as? String) == "before_recommended_setup" }),
                       let backupId = last["backup_id"] as? String {
                        targetId = backupId
                    }
                } catch {
                    targetId = nil
                }
            }
            var refusal: String?
            if targetId != nil {
                // Читаем политику перед самой мутацией, чтобы окно гонки было минимальным.
                let current = try? await ipcClient.callAsync(method: "get_settings", params: [:])
                refusal = RecommendedSetupUndoPreflight.refusal(settings: current?["result"] as? [String: Any])
            }
            do {
                if let refusal {
                    message = refusal
                } else if let backupId = targetId,
                   let delegate = NSApp.delegate as? AgentAppDelegate {
                    let operation = delegate.performSettingsMutation("restore_settings_backup",
                                                                      params: ["backup_id": backupId])
                    message = await operation.value
                        ? "Настройки возвращены к состоянию до применения"
                        : "Не удалось подтвердить восстановление настроек"
                } else if targetId == nil {
                    message = "Нет сохранённого снимка для отмены"
                } else {
                    message = "Не удалось восстановить настройки"
                }
            } catch {
                message = "Не удалось отменить: \(error.localizedDescription)"
            }
            self.recommendedSetupShowToast(message)
            self.fetchAndRebuildRecommendedSetupCard(isClaudeDesign: false)
            self.fetchAndRebuildRecommendedSetupCard(isClaudeDesign: true)
        }
    }

    @MainActor
    private func recommendedSetupShowToast(_ message: String) {
        BackendToast.shared.show(message)
    }
}
