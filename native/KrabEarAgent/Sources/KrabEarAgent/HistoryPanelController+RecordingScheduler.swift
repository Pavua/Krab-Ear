/*
 * Запланированные записи (RecordingScheduler) — секция настроек.
 *
 * IPC-контракты (все существуют в бэкенде):
 *   - list_scheduled_recordings {} -> result.schedules, result.count
 *   - schedule_recording {start_time: String, duration_sec: Int, label: String} -> result.schedule
 *   - cancel_scheduled_recording {schedule_id: String} -> result.cancelled
 *
 * Правила AGENT-3: IPC строго в DispatchQueue.global, мутации UI — строго в DispatchQueue.main.
 */

import AppKit
import Foundation

// MARK: - Associated-object ключи

enum RecordingSchedulerAssocKeys {
    nonisolated(unsafe) static var sectionCard: UInt8 = 0
    nonisolated(unsafe) static var datePicker: UInt8 = 0
    nonisolated(unsafe) static var durationField: UInt8 = 0
    nonisolated(unsafe) static var labelField: UInt8 = 0
    nonisolated(unsafe) static var submitButton: UInt8 = 0
}

/// Снимок формы на момент клика «Запланировать» (SCH-03): ответ приходит позже, а поля
/// за это время мог начать править пользователь.
struct SchedulerFormSnapshot: Equatable {
    let date: Date
    let durationText: String
    let labelText: String
}

/// Тексты меток VoiceOver для карточки расписания.
enum SchedulerA11y {
    static let dateLabel = "Дата и время начала записи"
    static let durationLabel = "Длительность записи в минутах"
    static let labelFieldLabel = "Метка записи"

    /// Кнопка отмены в строке списка: время и метка отличают строки друг от друга.
    static func cancelLabel(displayTime: String, label: String) -> String {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Отменить запись на \(displayTime)" }
        return "Отменить запись «\(SettingsA11y.shortened(name))» на \(displayTime)"
    }
}

/// Исход отправки schedule_recording (SCH-04): «неизвестно» — не то же самое, что «не сохранено».
private enum SchedulerSubmitOutcome {
    case saved
    case rejected(String)
    case unknown(String)
}

extension HistoryPanelController {

    /// Строит секцию «Запланированные записи» для Gemini-дизайна (settingsBar).
    @MainActor
    // MARK: - Helpers

    func makeSchedulerTimeField() -> NSDatePicker {
        let datePicker = NSDatePicker()
        datePicker.datePickerStyle = .textFieldAndStepper
        datePicker.datePickerElements = [.yearMonthDay, .hourMinute]
        datePicker.dateValue = Date().addingTimeInterval(3600)
        datePicker.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        SettingsA11y.describe(datePicker, label: SchedulerA11y.dateLabel)
        return datePicker
    }
    
    func makeSchedulerDurationField() -> NSTextField {
        let durationField = NSTextField(frame: .zero)
        durationField.placeholderString = "30"
        durationField.widthAnchor.constraint(equalToConstant: 40).isActive = true
        configureSchedulerFieldsA11y(duration: durationField)
        return durationField
    }
    
    func makeSchedulerDescField() -> NSTextField {
        let labelField = NSTextField(frame: .zero)
        labelField.placeholderString = "Зум-колл..."
        labelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        configureSchedulerFieldsA11y(label: labelField)
        return labelField
    }

    /// Метка и Return для полей формы: длительность → метка, из метки — «Запланировать».
    @MainActor
    private func configureSchedulerFieldsA11y(duration: NSTextField? = nil, label: NSTextField? = nil) {
        if let duration {
            SettingsA11y.describe(duration, label: SchedulerA11y.durationLabel, help: "От 1 до 120; пусто — 30.")
            duration.target = self
            duration.action = #selector(onSchedulerFieldReturn(_:))
        }
        if let label {
            SettingsA11y.describe(label, label: SchedulerA11y.labelFieldLabel, help: "Необязательно.")
            label.target = self
            label.action = #selector(onSchedulerFieldReturn(_:))
        }
    }

    /// Return в поле формы расписания.
    @objc func onSchedulerFieldReturn(_ sender: NSTextField) {
        let durationField = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.durationField) as? NSTextField
        let labelField = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.labelField) as? NSTextField
        if sender === durationField, let labelField {
            sender.window?.makeFirstResponder(labelField)
        } else {
            onScheduleRecording(sender)
        }
    }
    
    func makeSchedulerSubmitButton() -> ThemePrimaryButton {
        let button = ThemePrimaryButton(title: "Запланировать", target: self, action: #selector(onScheduleRecording(_:)))
        // SCH-03: кнопка блокируется на время отправки.
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.submitButton, button, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return button
    }

    func buildRecordingSchedulerSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "recording_scheduler",
            title: "Запланированные записи",
            isExpanded: false,
            iconSymbol: "calendar.badge.clock"
        )

        let card = ThemeCardView()

        // 1. Форма добавления

        // Date Picker
        let datePicker = makeSchedulerTimeField()
        
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.datePicker, datePicker, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Duration Field (minutes)
        let durationField = NSTextField(frame: .zero)
        durationField.placeholderString = "30"
        durationField.font = KrabEarTheme.Typography.body
        durationField.bezelStyle = .roundedBezel
        durationField.isBordered = true
        durationField.widthAnchor.constraint(equalToConstant: 50).isActive = true
        configureSchedulerFieldsA11y(duration: durationField)
        
        let durationLabel = NSTextField(labelWithString: "мин")
        durationLabel.font = KrabEarTheme.Typography.body
        durationLabel.textColor = KrabEarTheme.Colors.textSecondary
        // Единица уже названа в метке поля («в минутах») — лишний «мин» VoiceOver не читает.
        durationLabel.setAccessibilityElement(false)
        
        let durationStack = NSStackView(views: [durationField, durationLabel])
        durationStack.orientation = .horizontal
        durationStack.spacing = 4
        durationStack.alignment = .centerY
        
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.durationField, durationField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Label Field
        let labelField = NSTextField(frame: .zero)
        labelField.placeholderString = "Описание (опционально)"
        labelField.font = KrabEarTheme.Typography.body
        labelField.bezelStyle = .roundedBezel
        labelField.isBordered = true
        labelField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        configureSchedulerFieldsA11y(label: labelField)
        
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.labelField, labelField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Submit Button
        let submitButton = makeSchedulerSubmitButton()
        submitButton.setContentHuggingPriority(.required, for: .horizontal)

        // Compositing form
        let formRow1 = makeSettingRow(label: "Начало", control: datePicker)
        let formRow2 = makeSettingRow(label: "Длительность", control: durationStack)
        let formRow3 = makeSettingRow(label: "Метка", control: labelField)
        
        let submitRow = NSStackView(views: [submitButton])
        submitRow.orientation = .horizontal
        submitRow.alignment = .trailing
        submitRow.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        
        let formStack = NSStackView(views: [formRow1, formRow2, formRow3, submitRow])
        formStack.orientation = .vertical
        formStack.spacing = KrabEarTheme.Metrics.tight
        formStack.alignment = .leading

        let mainRow = makeSettingRow(
            label: "Новая запись",
            description: "Назначьте время и длительность для автоматического старта записи.",
            control: formStack
        )

        // Загрузочная карточка
        let loadingLabel = NSTextField(labelWithString: "Загрузка…")
        loadingLabel.font = KrabEarTheme.Typography.caption
        loadingLabel.textColor = KrabEarTheme.Colors.textSecondary

        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.sectionCard, card, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        card.contentStackView.addArrangedSubview(mainRow)
        card.contentStackView.addArrangedSubview(schedulerMakeSeparator())
        card.contentStackView.addArrangedSubview(loadingLabel)

        section.contentStackView.addArrangedSubview(card)

        // Первоначальная загрузка списка
        fetchAndRebuildSchedulerCard()

        return section
    }

    // MARK: - Загрузка списка

    /// SCH-02: у каждого запроса списка свой токен поколения; ответ применяется к карточке,
    /// только если после него не начался более новый запрос. Поздняя ошибка старого запроса
    /// («недоступен») тоже отбрасывается, а не затирает свежий список.
    func fetchAndRebuildSchedulerCard() {
        let state = panelRequestState
        let call = state.ipcCall(ipcClient)
        let token = state.scheduler.begin()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let schedules: [[String: Any]]?
            do {
                let resp = try call("list_scheduled_recordings", [:])
                let result = resp["result"] as? [String: Any]
                schedules = result?["schedules"] as? [[String: Any]]
            } catch {
                schedules = nil
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, state.scheduler.isCurrent(token) else { return }
                self.rebuildSchedulerCard(schedules: schedules)
            }
        }
    }

    @MainActor
    private func rebuildSchedulerCard(schedules: [[String: Any]]?) {
        guard let card = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.sectionCard) as? NSView else { return }

        let isCD = card is CDSettingsCardView
        let stack = (card as? ThemeCardView)?.contentStackView ?? (card as? CDSettingsCardView)?.contentStackView
        guard let contentStack = stack else { return }
        let arrangedViews = contentStack.arrangedSubviews
        // Строка списка с фокусом (кнопка «Отменить») исчезнет — фокус вернём на поле даты формы.
        let focusLost = SettingsA11y.focusIsInside(Array(arrangedViews.dropFirst(2)))
        defer {
            SettingsA11y.restoreFocus(
                focusLost,
                to: objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.datePicker) as? NSView
            )
        }
        // Сохраняем первые 2 вьюхи (форму добавления и разделитель)
        for v in arrangedViews.dropFirst(2) {
            contentStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let subhead: NSTextField
        if isCD {
            subhead = NSTextField(labelWithString: "ОЖИДАЮЩИЕ ЗАПИСИ")
            subhead.font = KrabEarTheme.Typography.caption
            subhead.textColor = KrabEarTheme.Colors.textSecondary
            subhead.isEditable = false
            subhead.isBordered = false
            subhead.drawsBackground = false
            // Трекинг прописных букв согласно токенам типографики Claude Design
            let attrs: [NSAttributedString.Key: Any] = [
                .kern: 0.5 as NSNumber,
                .font: KrabEarTheme.Typography.caption,
                .foregroundColor: KrabEarTheme.Colors.textSecondary,
            ]
            subhead.attributedStringValue = NSAttributedString(string: "ОЖИДАЮЩИЕ ЗАПИСИ", attributes: attrs)
        } else {
            subhead = makeSubhead("ОЖИДАЮЩИЕ ЗАПИСИ")
        }
        contentStack.addArrangedSubview(subhead)
        if isCD {
            contentStack.setCustomSpacing(KrabEarTheme.Metrics.tight, after: subhead)
        }

        let pendingSchedules = schedules?.filter { ($0["status"] as? String) == "pending" } ?? []

        if pendingSchedules.isEmpty {
            let empty = NSTextField(labelWithString: schedules == nil
                ? "Список запланированных записей недоступен" : "Нет запланированных записей")
            empty.font = KrabEarTheme.Typography.caption
            empty.textColor = KrabEarTheme.Colors.textSecondary
            empty.isEditable = false
            empty.isBordered = false
            empty.drawsBackground = false
            contentStack.addArrangedSubview(empty)
        } else {
            // Сортировка по времени (строки ISO8601 сортируются лексикографически корректно)
            let sortedSchedules = pendingSchedules.sorted { a, b in
                let t1 = a["start_time"] as? String ?? ""
                let t2 = b["start_time"] as? String ?? ""
                return t1 < t2
            }

            let dateFormatter = ISO8601DateFormatter()
            dateFormatter.formatOptions = [.withInternetDateTime]
            
            let displayFormatter = DateFormatter()
            displayFormatter.dateStyle = .medium
            displayFormatter.timeStyle = .short

            for (index, schedule) in sortedSchedules.enumerated() {
                guard let id = schedule["id"] as? String,
                      let startTimeStr = schedule["start_time"] as? String,
                      let durationSec = schedule["duration_sec"] as? Int else { continue }
                
                let label = schedule["label"] as? String ?? ""
                
                var displayTime = startTimeStr
                if let date = dateFormatter.date(from: startTimeStr) {
                    displayTime = displayFormatter.string(from: date)
                }
                
                let durationMin = durationSec / 60
                
                if isCD && index > 0 {
                    contentStack.addArrangedSubview(cdMakeSeparator())
                }
                
                let row = makeScheduleRow(id: id, displayTime: displayTime, durationMin: durationMin, label: label, isCD: isCD)
                contentStack.addArrangedSubview(row)
            }
        }
    }

    @MainActor
    private func makeScheduleRow(id: String, displayTime: String, durationMin: Int, label: String, isCD: Bool = false) -> NSView {
        let timeLabel = NSTextField(labelWithString: "\(displayTime) (\(durationMin) мин)")
        // В режиме Claude Design используем размер Typography.body с начертанием medium
        timeLabel.font = isCD
            ? .systemFont(ofSize: KrabEarTheme.Typography.body.pointSize, weight: .medium)
            : NSFont.systemFont(ofSize: 13, weight: .medium)
        timeLabel.textColor = KrabEarTheme.Colors.textPrimary
        timeLabel.isEditable = false
        timeLabel.isBordered = false
        timeLabel.drawsBackground = false
        timeLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let descLabel = NSTextField(labelWithString: label.isEmpty ? "Без названия" : label)
        descLabel.font = KrabEarTheme.Typography.caption
        descLabel.textColor = KrabEarTheme.Colors.textSecondary
        descLabel.lineBreakMode = .byTruncatingTail
        descLabel.isEditable = false
        descLabel.isBordered = false
        descLabel.drawsBackground = false
        descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        
        let textStack = NSStackView(views: [timeLabel, descLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let cancelButton: NSButton
        if isCD {
            let btn = ThemeSecondaryButton(title: "Отменить", target: self, action: #selector(onCancelScheduledRecording(_:)))
            btn.controlSize = .small
            btn.font = KrabEarTheme.Typography.captionMedium
            btn.identifier = NSUserInterfaceItemIdentifier(id)
            btn.setContentHuggingPriority(.required, for: .horizontal)
            cancelButton = btn
        } else {
            cancelButton = NSButton(title: "Отменить", target: self, action: #selector(onCancelScheduledRecording(_:)))
            cancelButton.bezelStyle = .inline
            cancelButton.identifier = NSUserInterfaceItemIdentifier(id)
            cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        }

        SettingsA11y.describe(cancelButton, label: SchedulerA11y.cancelLabel(displayTime: displayTime, label: label))

        let row = NSStackView(views: [textStack, cancelButton])
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = KrabEarTheme.Metrics.standard
        row.edgeInsets = isCD
            ? NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
            : NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        return row
    }

    // MARK: - Обработчики действий

    @objc func onScheduleRecording(_ sender: Any) {
        guard let datePicker = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.datePicker) as? NSDatePicker,
              let durationField = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.durationField) as? NSTextField,
              let labelField = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.labelField) as? NSTextField else { return }

        let state = panelRequestState
        // SCH-03: пока предыдущая отправка не завершилась, повторный клик дубликат не создаёт.
        guard !state.schedulerSubmitInFlight else { return }

        let date = datePicker.dateValue

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startTimeStr = formatter.string(from: date)

        let durationRaw = durationField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let durationMin = durationRaw.isEmpty ? 30 : Int(durationRaw),
              (1...120).contains(durationMin) else {
            state.toast("Введите длительность от 1 до 120 минут", 4.0)
            return
        }
        let durationSec = durationMin * 60

        let label = labelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        // SCH-03: снимок формы на момент отправки. Успешный ответ сбрасывает только те поля,
        // которые пользователь с тех пор не менял (черновик следующей записи не затирается).
        let snapshot = SchedulerFormSnapshot(
            date: date,
            durationText: durationField.stringValue,
            labelText: labelField.stringValue
        )

        state.schedulerSubmitInFlight = true
        let submitButton = objc_getAssociatedObject(self, &RecordingSchedulerAssocKeys.submitButton) as? NSButton
        submitButton?.isEnabled = false

        let call = state.ipcCall(ipcClient)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: SchedulerSubmitOutcome
            do {
                let resp = try call("schedule_recording", [
                    "start_time": startTimeStr,
                    "duration_sec": durationSec,
                    "label": label
                ])

                if let ok = resp["ok"] as? Bool, !ok {
                    let errorMessage = (resp["error"] as? [String: Any])?["message"] as? String ?? "Неизвестная ошибка"
                    outcome = .rejected(errorMessage)
                } else {
                    outcome = .saved
                }
            } catch {
                // Обрыв IPC мог случиться ПОСЛЕ записи на диске backend: исход неизвестен.
                outcome = .unknown(error.localizedDescription)
            }

            DispatchQueue.main.async {
                state.schedulerSubmitInFlight = false
                submitButton?.isEnabled = true
                switch outcome {
                case .saved:
                    // Успех: сброс полей, если их не успели переписать.
                    if durationField.stringValue == snapshot.durationText { durationField.stringValue = "" }
                    if labelField.stringValue == snapshot.labelText { labelField.stringValue = "" }
                    if datePicker.dateValue == snapshot.date {
                        datePicker.dateValue = Date().addingTimeInterval(3600)
                    }
                    state.toast("Запись запланирована", 2.0)
                case .rejected(let message):
                    state.toast("Ошибка планирования: \(message)", 4.0)
                case .unknown(let message):
                    // Форму не сбрасываем: пользователь должен сверить список, а не нажимать повторно вслепую.
                    state.toast(
                        "Сбой планирования записи: \(message). Проверьте список: запись могла сохраниться.",
                        6.0
                    )
                }
                // SCH-04: список обновляется при любом исходе, как и после отмены.
                self?.fetchAndRebuildSchedulerCard()
            }
        }
    }

    @objc func onCancelScheduledRecording(_ sender: NSButton) {
        guard let scheduleId = sender.identifier?.rawValue, !scheduleId.isEmpty else { return }

        let state = panelRequestState
        let call = state.ipcCall(ipcClient)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let message: (text: String, duration: TimeInterval)
            do {
                let resp = try call("cancel_scheduled_recording", ["schedule_id": scheduleId])

                // Проверяем cancelled в result или корне
                let cancelledInRoot = resp["cancelled"] as? Bool
                let resultObj = resp["result"] as? [String: Any]
                let cancelledInResult = resultObj?["cancelled"] as? Bool

                if let isCancelled = cancelledInRoot ?? cancelledInResult, isCancelled {
                    message = ("Запланированная запись отменена", 2.0)
                } else {
                    let errorMessage = (resp["error"] as? [String: Any])?["message"] as? String ?? "Не удалось отменить запись"
                    message = ("Ошибка отмены: \(errorMessage)", 4.0)
                }
            } catch {
                message = ("Сбой отмены записи: \(error.localizedDescription)", 4.0)
            }
            DispatchQueue.main.async {
                state.toast(message.text, message.duration)
                // Список обновляется при любом исходе; токен берётся на main, в порядке событий.
                self?.fetchAndRebuildSchedulerCard()
            }
        }
    }

    @MainActor
    private func schedulerMakeSeparator() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        return separator
    }

    // MARK: - CD Builders

    /// Строит секцию «Запланированные записи» в компактном стиле Claude Design.
    @MainActor
    func cdBuildRecordingSchedulerSection() -> CollapsibleSectionView {
        let section = CollapsibleSectionView(
            sectionId: "cd_recording_scheduler",
            title: "Запланированные записи",
            isExpanded: false
        )
        let card = CDSettingsCardView()
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.sectionCard, card, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Поля формы с регистрацией в associated-keys для CD-варианта
        let datePicker = makeSchedulerTimeField()
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.datePicker, datePicker, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let durationField = makeSchedulerDurationField()
        durationField.font = KrabEarTheme.Typography.body
        durationField.bezelStyle = .roundedBezel
        durationField.isBordered = true
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.durationField, durationField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let durationLabel = NSTextField(labelWithString: "мин")
        durationLabel.font = KrabEarTheme.Typography.body
        durationLabel.textColor = KrabEarTheme.Colors.textSecondary
        durationLabel.setAccessibilityElement(false)

        let durationStack = NSStackView(views: [durationField, durationLabel])
        durationStack.orientation = .horizontal
        durationStack.spacing = 4
        durationStack.alignment = .centerY

        let descField = makeSchedulerDescField()
        descField.font = KrabEarTheme.Typography.body
        descField.bezelStyle = .roundedBezel
        descField.isBordered = true
        objc_setAssociatedObject(self, &RecordingSchedulerAssocKeys.labelField, descField, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let submitButton = makeSchedulerSubmitButton()
        submitButton.setContentHuggingPriority(.required, for: .horizontal)

        let formRow1 = cdMakeRow(label: "Начало", control: datePicker)
        let formRow2 = cdMakeRow(label: "Длительность", control: durationStack)
        let formRow3 = cdMakeRow(label: "Метка", control: descField)

        let submitRow = NSStackView(views: [submitButton])
        submitRow.orientation = .horizontal
        submitRow.alignment = .trailing
        submitRow.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)

        let formStack = NSStackView(views: [
            formRow1,
            cdMakeSeparator(),
            formRow2,
            cdMakeSeparator(),
            formRow3,
            cdMakeSeparator(),
            submitRow,
        ])
        formStack.orientation = .vertical
        formStack.spacing = KrabEarTheme.Metrics.tight
        formStack.alignment = .leading

        card.contentStackView.addArrangedSubview(formStack)
        card.contentStackView.addArrangedSubview(cdMakeSeparator())

        section.contentStackView.addArrangedSubview(card)

        // Загрузка списка запланированных записей
        fetchAndRebuildSchedulerCard()

        return section
    }
}
