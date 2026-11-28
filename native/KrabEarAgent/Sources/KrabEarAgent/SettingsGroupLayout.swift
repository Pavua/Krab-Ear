import AppKit

/// Группы настроек для владельца (PR 5a редизайна, docs/design/PR5_SETTINGS_PLAN_2026-11.md).
///
/// Только представление: секции строятся как раньше (те же экземпляры контролов,
/// те же target/action и IPC-ключи), здесь решается лишь порядок и заголовки групп.
/// Привязка — по `CollapsibleSectionView.sectionId`; идентификаторы не меняются,
/// поэтому сохранённая свёрнутость (`CollapsibleSection_<sectionId>`) остаётся.
enum SettingsGroup: String, CaseIterable {
    case dictation
    case recognition
    case textAndAI
    case assistantAndCalls
    case privacy
    case system
    case developer

    /// Заголовок группы на экране.
    var title: String {
        switch self {
        case .dictation: return "Диктовка"
        case .recognition: return "Распознавание"
        case .textAndAI: return "Текст и нейросети"
        case .assistantAndCalls: return "Голосовой ассистент и звонки"
        case .privacy: return "Безопасность и приватность"
        case .system: return "Система"
        case .developer: return "Для разработчика"
        }
    }

    /// Идентификатор заголовка группы (для тестов и VoiceOver-навигации).
    var headerIdentifier: String { "settings_group_\(rawValue)" }
}

enum SettingsGroupLayout {

    /// Вариант дизайна панели: Gemini (`settingsBar`) или Claude Design (`settingsBarCD`).
    enum Variant {
        case gemini
        case claudeDesign
    }

    /// Состав групп варианта Gemini: все 31 секция, порядок внутри группы — как на экране.
    static let gemini: [(group: SettingsGroup, sectionIds: [String])] = [
        (.dictation, [
            "dictation_recording", "dictation_hotkeys", "settings_quick_presets",
            "dictation_audio_pipeline", "dictation_profile_audio", "dictation_voice_commands",
            "settings_quick_capture",
        ]),
        (.recognition, [
            "dictation_stt_engines", "stt_model_memory", "dictation_calibration",
            "recommended_setup", "dictation_stt_vocabulary", "dictation_phonetic_vocab",
        ]),
        (.textAndAI, [
            "dictation_llm", "cloud_rewriter", "dictation_text_snippets", "output_templates",
            "dictation_summary_profiles", "settings_selection_translate",
        ]),
        (.assistantAndCalls, [
            "settings_voice_assistant", "call_observer_settings",
        ]),
        (.privacy, [
            "privacy_dashboard", "history_security_settings", "history_retention_settings",
        ]),
        (.system, [
            "dictation_system_settings", "dictation_config_presets", "recording_scheduler",
        ]),
        (.developer, [
            "dictation_diagnostics", "dictation_clipboard", "webhook_manager", "all_settings_table",
        ]),
    ]

    /// Состав групп варианта Claude Design. Три секции есть только здесь
    /// (`cd_translation`, `cd_call_automation`, `cd_interface`); «Диагностика» своей
    /// CD-версии не имеет и переносится Gemini-view (`dictation_diagnostics`).
    static let claudeDesign: [(group: SettingsGroup, sectionIds: [String])] = [
        (.dictation, [
            "cd_recording_stt", "cd_hotkeys", "cd_settings_quick_presets",
            "cd_dictation_audio_pipeline", "cd_dictation_profile_audio", "cd_voice_commands",
            "cd_settings_quick_capture",
        ]),
        (.recognition, [
            "cd_stt_engines", "cd_stt_model_memory", "cd_calibration",
            "cd_recommended_setup", "cd_stt_vocabulary", "cd_phonetic_vocab",
        ]),
        (.textAndAI, [
            "cd_llm", "cloud_rewriter", "cd_text_snippets", "cd_output_templates",
            "cd_summary_profiles", "cd_settings_selection_translate", "cd_translation",
        ]),
        (.assistantAndCalls, [
            "cd_settings_voice_assistant", "cd_call_observer_settings", "cd_call_automation",
        ]),
        (.privacy, [
            "cd_privacy_dashboard", "cd_history_security", "cd_history_retention",
        ]),
        (.system, [
            "cd_settings_system", "cd_config_presets", "cd_recording_scheduler", "cd_interface",
        ]),
        (.developer, [
            "dictation_diagnostics", "cd_dictation_clipboard", "cd_webhook_manager",
            "cd_all_settings_table",
        ]),
    ]

    /// CD-секция → Gemini-секция с теми же настройками (паритет вариантов).
    /// Сверяется только присутствие: состав контролов пар не сравнивается.
    static let claudeDesignToGemini: [String: String] = [
        "cd_recording_stt": "dictation_recording",
        "cd_hotkeys": "dictation_hotkeys",
        "cd_settings_quick_presets": "settings_quick_presets",
        "cd_dictation_audio_pipeline": "dictation_audio_pipeline",
        "cd_dictation_profile_audio": "dictation_profile_audio",
        "cd_voice_commands": "dictation_voice_commands",
        "cd_settings_quick_capture": "settings_quick_capture",
        "cd_stt_engines": "dictation_stt_engines",
        "cd_stt_model_memory": "stt_model_memory",
        "cd_calibration": "dictation_calibration",
        "cd_recommended_setup": "recommended_setup",
        "cd_stt_vocabulary": "dictation_stt_vocabulary",
        "cd_phonetic_vocab": "dictation_phonetic_vocab",
        "cd_llm": "dictation_llm",
        "cloud_rewriter": "cloud_rewriter",
        "cd_text_snippets": "dictation_text_snippets",
        "cd_output_templates": "output_templates",
        "cd_summary_profiles": "dictation_summary_profiles",
        "cd_settings_selection_translate": "settings_selection_translate",
        "cd_settings_voice_assistant": "settings_voice_assistant",
        "cd_call_observer_settings": "call_observer_settings",
        "cd_privacy_dashboard": "privacy_dashboard",
        "cd_history_security": "history_security_settings",
        "cd_history_retention": "history_retention_settings",
        "cd_settings_system": "dictation_system_settings",
        "cd_config_presets": "dictation_config_presets",
        "cd_recording_scheduler": "recording_scheduler",
        "dictation_diagnostics": "dictation_diagnostics",
        "cd_dictation_clipboard": "dictation_clipboard",
        "cd_webhook_manager": "webhook_manager",
        "cd_all_settings_table": "all_settings_table",
    ]

    static func table(for variant: Variant) -> [(group: SettingsGroup, sectionIds: [String])] {
        switch variant {
        case .gemini: return gemini
        case .claudeDesign: return claudeDesign
        }
    }

    /// Раскладка по группам: индексы входного массива по группам (в порядке таблицы)
    /// и индексы секций, которых нет в таблице (`nil` — view без sectionId).
    /// Неизвестные не теряются: вызывающий кладёт их в конец.
    static func plan(sectionIds: [String?], variant: Variant)
        -> (groups: [(group: SettingsGroup, indices: [Int])], unknown: [Int]) {
        var used = Set<Int>()
        var groups: [(group: SettingsGroup, indices: [Int])] = []
        for entry in table(for: variant) {
            var indices: [Int] = []
            for id in entry.sectionIds {
                if let idx = sectionIds.indices.first(where: { !used.contains($0) && sectionIds[$0] == id }) {
                    used.insert(idx)
                    indices.append(idx)
                }
            }
            if !indices.isEmpty { groups.append((entry.group, indices)) }
        }
        let unknown = sectionIds.indices.filter { !used.contains($0) }
        return (groups, unknown)
    }
}

extension HistoryPanelController {

    /// Кладёт секции настроек в стек по группам владельца, с заголовком над каждой
    /// группой. Секции вне таблицы идут в конец без заголовка — ничего не теряется.
    /// Ширины здесь не активируются: их ставит applyVisualTheme() ПОСЛЕ того, как
    /// стек добавлен в иерархию (KRAB-EAR-AGENT-2).
    ///
    /// Возвращает view каждой группы (заголовок + секции) для фильтра раздела
    /// «Настройки» (PR 5b); секции вне таблицы относятся к «Для разработчика».
    @MainActor
    @discardableResult
    func arrangeSettingsGroups(_ sections: [NSView], into stack: NSStackView,
                               variant: SettingsGroupLayout.Variant) -> [SettingsGroup: [NSView]] {
        let ids = sections.map { ($0 as? CollapsibleSectionView)?.sectionId }
        let plan = SettingsGroupLayout.plan(sectionIds: ids, variant: variant)
        var byGroup: [SettingsGroup: [NSView]] = [:]
        for entry in plan.groups {
            let header = makeCategoryHeader(text: entry.group.title, identifier: entry.group.headerIdentifier)
            stack.addArrangedSubview(header)
            byGroup[entry.group, default: []].append(header)
            for idx in entry.indices {
                stack.addArrangedSubview(sections[idx])
                byGroup[entry.group, default: []].append(sections[idx])
            }
        }
        for idx in plan.unknown {
            NSLog("[KrabEar] settings: секция вне групп — %@", ids[idx] ?? "без sectionId")
            stack.addArrangedSubview(sections[idx])
            byGroup[.developer, default: []].append(sections[idx])
        }
        return byGroup
    }
}
