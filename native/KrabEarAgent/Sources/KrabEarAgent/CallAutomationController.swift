/*
 CallAutomationController — NSViewController для вкладки «Автозвонки».

 Отправляет IPC-команды (call_session_create, call_session_end, call_intervene) и отображает
 активную сессию: статус, живой транскрипт, длительность, текущую стоимость,
 историю последних 10 звонков.

 Если backend возвращает "gateway_not_configured" → показывает баннер настройки.

 Polish v2:
   1. Cost estimator preview (call_estimate_cost IPC) показывает ~$X.XXX/min (Country, Provider)
   2. Phone validation tooltip + красная обводка если не E.164
   3. Call history table: Date | To | Duration | Cost | Status icon | Goal (truncated)
      Click row → modal с полным транскриптом
   4. Emergency stop — большая красная кнопка ЭКСТРЕННО ПРЕРВАТЬ, всегда видна при активном звонке
   5. Клиент Voice Gateway — состояние подключения и настройки интеграции
*/

import AppKit
import Foundation

// MARK: - CallSession model (клиентская сторона)

struct CallSession {
    enum Status: String {
        case idle        = "idle"
        case dialing     = "dialing"
        case connected   = "connected"
        case talking     = "talking"
        case ending      = "ending"
        case ended       = "ended"
        case error       = "error"

        /// Звонок идёт: видны «Положить трубку», «Вмешаться» и экстренная остановка.
        static let liveCallStatuses: Set<Status> = [.dialing, .connected, .talking]

        var displayTitle: String {
            switch self {
            case .idle:      return "Ожидание"
            case .dialing:   return "Набор номера..."
            case .connected: return "Подключено"
            case .talking:   return "Разговор"
            case .ending:    return "Завершение..."
            case .ended:     return "Завершён"
            case .error:     return "Ошибка"
            }
        }

        var badgeColor: NSColor {
            switch self {
            case .idle, .ending, .ended: return .secondaryLabelColor
            case .dialing:               return .systemOrange
            case .connected, .talking:   return .systemGreen
            case .error:                 return .systemRed
            }
        }

        /// Иконка-символ для колонки истории
        var historyIcon: String {
            switch self {
            case .ended:            return "✓"
            case .error:            return "✗"
            case .ending:           return "⏱"
            default:                return "•"
            }
        }

        var historyIconColor: NSColor {
            switch self {
            case .ended:   return .systemGreen
            case .error:   return .systemRed
            case .ending:  return .systemOrange
            default:       return .secondaryLabelColor
            }
        }
    }

    var sessionID: String
    var status: Status
    var phone: String
    var goal: String
    var startedAt: Date?
    var endedAt: Date?
    var transcript: String
    var costUSD: Double
    var errorMessage: String?
}

struct CallHistoryItem {
    let sessionID: String
    let phone: String
    let goal: String
    let status: String
    let durationSec: Double
    let costUSD: Double
    let startedAt: String
    let summary: String

    /// Отформатированная длительность mm:ss
    var durationFormatted: String {
        let total = Int(durationSec)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Controller

@MainActor
final class CallAutomationController: NSViewController {

    // MARK: - Dependencies

    let ipcClient: IPCClient

    // MARK: - State

    private var currentSession: CallSession?

    /// Нажатие «Начать звонок», исход которого ещё не ясен.
    private struct PendingDial {
        let phone: String
        let goal: String
        let startedAt: Date
    }
    private enum DialPhase {
        case ready
        case requesting
        /// Ищем в журнале звонок, ответ на набор которого потерян.
        case verifying
        /// Звонка в журнале не нашли, но линия всё равно могла подняться.
        case unconfirmed(PendingDial)
    }
    private var dialPhase: DialPhase = .ready
    /// Столько опросов подряд без статуса — и звонок считается потерянным.
    static let lostPollThreshold = 5
    private var pollFailureCount = 0
    /// Незавершённый звонок, поверх которого владелец явно разрешил новый набор.
    private var unlockedSessionID: String?
    /// Судьба завершения звонка кнопкой («Положить трубку» или экстренная остановка).
    private enum EndCheck {
        case notFailed
        /// Завершение не подтверждено; ждём, что скажет следующий опрос.
        case awaitingPoll
        /// Опрос всё ещё видит звонок идущим: журнал может не закрыться никогда.
        case stillLive
    }
    private var endCheck = EndCheck.notFailed
    /// Сессия, к которой относятся счётчик, разрешение и судьба завершения выше.
    private var dialGuardSessionID: String?
    private static let lostStatusNotice = "Ошибка автозвонка. Статус звонка не читается: звонок мог "
        + "остаться активным. Проверьте Voice Gateway. «Разблокировать набор» разрешит новый звонок."
    private static let stuckEndNotice = "Ошибка автозвонка. Завершение не подтверждено, а звонок всё "
        + "ещё числится идущим. Повторите; если в Voice Gateway его нет, «Разблокировать набор» "
        + "разрешит новый звонок."

    private var interveneState = CallInterveneState()
    /// Озвучка исхода «Вмешаться» для VoiceOver: строка уведомления фокус не берёт.
    private let interveneAnnouncer = ToastAnnouncer()
    /// Сессия, к которой относится видимая строка уведомления: при переходе на другую сессию строка гаснет.
    private var callNoticeSessionID: String?
    /// Важность видимой строки («info»/«warn»/«error»): ошибку не затирает менее важный исход.
    private var callNoticeSeverity: String?
    private var callHistory: [CallHistoryItem] = []
    private var durationTimer: Timer?
    private var pollTimer: Timer?

    /// Текущий выбранный провайдер
    /// Провайдер один: линия принадлежит Voice Gateway (волна консолидации
    /// 03.09.2026, спека docs/superpowers/specs/2026-09-03-telephony-consolidation.md).
    /// Собственные адаптеры Telnyx/Twilio/SIP удалены — они не совершили ни
    /// одного звонка и не были подключены к дороге вызова вовсе.
    enum CallProvider: Int {
        case gateway = 0
        var settingKey: String { "gateway" }
    }
    private var selectedProvider: CallProvider = .gateway

    // MARK: - UI: Provider switcher

    private let providerSegmented: NSSegmentedControl = {
        let sc = NSSegmentedControl(labels: ["Voice Gateway"], trackingMode: .selectOne, target: nil, action: nil)
        sc.selectedSegment = 0
        sc.font = KrabEarTheme.Typography.captionLarge
        sc.setAccessibilityLabel("Провайдер звонков")

        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let providerStatusDot: NSImageView = {
        let img = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "статус провайдера")
        let iv = NSImageView(image: img ?? NSImage())
        iv.contentTintColor = .systemGray
        iv.toolTip = "API key и from-number не настроены"
        // Точка только дублирует слово рядом: VoiceOver читает слово, не «статус провайдера» без значения.
        // Скрывать надо ЯЧЕЙКУ: у NSImageView элемент доступности — NSImageCell, и
        // setAccessibilityElement(false) на самом view дерево не меняет (проверено замером).
        iv.cell?.setAccessibilityElement(false)
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    /// Статус провайдера словом: точка одним цветом неразличима при дальтонизме и на слух.
    private let providerStatusLabel: NSTextField = {
        let l = NSTextField(labelWithString: "Проверяю…")
        l.font = KrabEarTheme.Typography.captionLarge
        l.textColor = KrabEarTheme.Colors.textSecondary
        return l
    }()

    // MARK: - UI: Input

    private let phoneLabel: NSTextField = {
        let l = NSTextField(labelWithString: "Номер телефона (E.164):")
        l.font = KrabEarTheme.Typography.bodyLarge
        return l
    }()
    private let phoneField: NSTextField = {
        let f = NSTextField(string: "")
        f.placeholderString = "+79991234567"
        f.setAccessibilityLabel("Номер телефона")
        f.font = KrabEarTheme.Typography.bodyLarge
        f.isEditable = true
        return f
    }()
    private let phoneValidationLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.font = KrabEarTheme.Typography.captionLarge
        l.textColor = .systemRed
        return l
    }()

    private let goalLabel: NSTextField = {
        let l = NSTextField(labelWithString: "Цель звонка:")
        l.font = KrabEarTheme.Typography.bodyLarge
        return l
    }()
    private let goalField: NSTextField = {
        let f = NSTextField(string: "")
        f.placeholderString = "Узнать график работы"
        f.setAccessibilityLabel("Цель звонка")
        f.font = KrabEarTheme.Typography.bodyLarge
        f.isEditable = true
        return f
    }()

    // MARK: - UI: Cost estimator preview

    private let costEstimateLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.font = KrabEarTheme.Typography.captionLarge
        l.textColor = KrabEarTheme.Colors.textSecondary
        l.toolTip = "Примерная стоимость на основе номера и провайдера"
        return l
    }()

    private let startButton = ThemePrimaryButton(title: "Начать звонок", target: nil, action: nil)

    // MARK: - UI: Active call panel

    private let activeCallCard: NSVisualEffectView = {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        v.layer?.cornerCurve = .continuous
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()
    private let statusBadgeLabel: NSTextField = {
        let l = NSTextField(labelWithString: "Ожидание")
        l.font = .systemFont(ofSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .medium)
        l.textColor = .secondaryLabelColor
        return l
    }()
    private let durationLabel: NSTextField = {
        let l = NSTextField(labelWithString: "00:00")
        l.font = .monospacedDigitSystemFont(ofSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .medium)
        l.textColor = KrabEarTheme.Colors.textPrimary
        l.isHidden = true
        return l
    }()
    private let costLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.font = KrabEarTheme.Typography.captionLarge
        l.textColor = KrabEarTheme.Colors.textSecondary
        l.isHidden = true
        return l
    }()

    private let transcriptScrollView: NSScrollView = {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.borderType = .noBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.heightAnchor.constraint(equalToConstant: 120).isActive = true
        return sv
    }()
    private let transcriptTextView: NSTextView = {
        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.backgroundColor = .clear
        tv.drawsBackground = false
        tv.font = KrabEarTheme.Typography.bodyLarge
        tv.setAccessibilityLabel("Транскрипт звонка")
        tv.textContainerInset = NSSize(width: 4, height: 4)
        return tv
    }()

    private let hangupButton: ThemeSecondaryButton = {
        let b = ThemeSecondaryButton(title: "Положить трубку", target: nil, action: nil)
        b.isHidden = true
        return b
    }()
    private let interveneButton: ThemeSecondaryButton = {
        let b = ThemeSecondaryButton(title: "Вмешаться", target: nil, action: nil)
        b.isHidden = true
        b.toolTip = "Пометка вмешательства оператора. Ботом звонка Voice Gateway из Krab Ear управлять нельзя"
        return b
    }()

    /// Исход «Вмешаться» — строкой в карточке звонка, НЕ sheet: window-modal sheet перекрывал
    /// экстренную остановку и «Положить трубку» (K12-C), а для линии шлюза отказ приходит на каждое нажатие.
    private let interveneNoticeLabel: NSTextField = {
        let l = NSTextField(wrappingLabelWithString: "")
        l.font = KrabEarTheme.Typography.captionLarge
        l.textColor = KrabEarTheme.Colors.textSecondary
        l.isHidden = true
        l.setAccessibilityIdentifier("callInterveneNotice")
        return l
    }()

    // MARK: - UI: Emergency stop button

    /// Большая красная кнопка — экстренный hangup без confirmation dialog.
    private let emergencyStopButton: NSButton = {
        let b = NSButton(title: "🛑 ЭКСТРЕННО ПРЕРВАТЬ", target: nil, action: nil)
        b.bezelStyle = .rounded
        b.font = .systemFont(ofSize: 13, weight: .bold)
        b.contentTintColor = .white
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor.systemRed.cgColor
        b.layer?.cornerRadius = 8
        b.isHidden = true
        b.translatesAutoresizingMaskIntoConstraints = false
        b.toolTip = "Немедленно завершить звонок без подтверждения"
        return b
    }()

    // MARK: - UI: Config-not-set banner

    private let configBannerCard: NSVisualEffectView = {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        v.layer?.cornerCurve = .continuous
        v.layer?.borderWidth = 0.5
        v.translatesAutoresizingMaskIntoConstraints = false
        v.isHidden = true
        return v
    }()
    private let configBannerLabel: NSTextField = {
        let l = NSTextField(wrappingLabelWithString:
            "Звонки выполняются через Voice Gateway. Проверьте его адрес и ключ в настройках интеграции.")
        l.font = KrabEarTheme.Typography.bodyLarge
        l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    // MARK: - UI: History

    private let historyLabel: NSTextField = {
        let l = NSTextField(labelWithString: "ПОСЛЕДНИЕ ЗВОНКИ")
        l.font = .systemFont(ofSize: KrabEarTheme.Typography.minimumPointSize, weight: .semibold)
        l.textColor = KrabEarTheme.Colors.textSecondary
        return l
    }()
    private let historyTableView = NSTableView()
    private let historyScrollView: NSScrollView = {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.borderType = .noBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    // MARK: - Init

    init(ipcClient: IPCClient) {
        self.ipcClient = ipcClient
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:)")
    }

    // MARK: - Lifecycle

    override func loadView() {
        self.view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        wireTargets()
        updateSessionUI(session: nil)
        loadCallHistory()
        refreshProviderStatus()
    }

    // MARK: - Build UI

    private func buildUI() {
        view.wantsLayer = true

        let scrollOuter = NSScrollView()
        scrollOuter.hasVerticalScroller = true
        scrollOuter.drawsBackground = false
        scrollOuter.borderType = .noBorder
        scrollOuter.translatesAutoresizingMaskIntoConstraints = false

        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.spacing = KrabEarTheme.Metrics.standard
        outerStack.alignment = .leading
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        outerStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        // ---- Provider switcher row ----

        let providerRow = NSStackView(views: [providerSegmented, providerStatusDot, providerStatusLabel, NSView()])
        providerRow.orientation = .horizontal
        providerRow.spacing = 6
        providerRow.alignment = .centerY
        outerStack.addArrangedSubview(providerRow)

        // ---- Emergency stop (fixed above input, visible during active call) ----

        outerStack.addArrangedSubview(emergencyStopButton)
        emergencyStopButton.heightAnchor.constraint(equalToConstant: 36).isActive = true

        // ---- Input section ----

        let inputCard = makeCard()
        let inputStack = NSStackView()
        inputStack.orientation = .vertical
        inputStack.spacing = KrabEarTheme.Metrics.tight
        inputStack.alignment = .leading
        inputStack.translatesAutoresizingMaskIntoConstraints = false

        let phoneLabelRow = makeRow(label: phoneLabel, control: phoneField)
        inputStack.addArrangedSubview(phoneLabelRow)
        inputStack.addArrangedSubview(phoneValidationLabel)
        inputStack.addArrangedSubview(costEstimateLabel)
        let goalLabelRow = makeRow(label: goalLabel, control: goalField)
        inputStack.addArrangedSubview(goalLabelRow)

        startButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        inputStack.addArrangedSubview(startButton)

        let inputCardInner = inputCard.subviews[0]
        inputCardInner.addSubview(inputStack)
        NSLayoutConstraint.activate([
            inputStack.topAnchor.constraint(equalTo: inputCardInner.topAnchor, constant: 12),
            inputStack.leadingAnchor.constraint(equalTo: inputCardInner.leadingAnchor, constant: 12),
            inputStack.trailingAnchor.constraint(equalTo: inputCardInner.trailingAnchor, constant: -12),
            inputStack.bottomAnchor.constraint(equalTo: inputCardInner.bottomAnchor, constant: -12),
        ])
        outerStack.addArrangedSubview(inputCard)

        // ---- Config banner ----

        configBannerCard.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.4).cgColor
        let bannerInner = makeCardInner()
        bannerInner.addSubview(configBannerLabel)
        NSLayoutConstraint.activate([
            configBannerLabel.topAnchor.constraint(equalTo: bannerInner.topAnchor, constant: 10),
            configBannerLabel.leadingAnchor.constraint(equalTo: bannerInner.leadingAnchor, constant: 12),
            configBannerLabel.trailingAnchor.constraint(equalTo: bannerInner.trailingAnchor, constant: -12),
            configBannerLabel.bottomAnchor.constraint(equalTo: bannerInner.bottomAnchor, constant: -10),
        ])
        configBannerCard.addSubview(bannerInner)
        NSLayoutConstraint.activate([
            bannerInner.topAnchor.constraint(equalTo: configBannerCard.topAnchor),
            bannerInner.leadingAnchor.constraint(equalTo: configBannerCard.leadingAnchor),
            bannerInner.trailingAnchor.constraint(equalTo: configBannerCard.trailingAnchor),
            bannerInner.bottomAnchor.constraint(equalTo: configBannerCard.bottomAnchor),
        ])
        outerStack.addArrangedSubview(configBannerCard)

        // ---- Active call card ----

        let activeCardInner = makeCardInner()
        activeCallCard.addSubview(activeCardInner)
        NSLayoutConstraint.activate([
            activeCardInner.topAnchor.constraint(equalTo: activeCallCard.topAnchor),
            activeCardInner.leadingAnchor.constraint(equalTo: activeCallCard.leadingAnchor),
            activeCardInner.trailingAnchor.constraint(equalTo: activeCallCard.trailingAnchor),
            activeCardInner.bottomAnchor.constraint(equalTo: activeCallCard.bottomAnchor),
        ])

        let activeStack = NSStackView()
        activeStack.orientation = .vertical
        activeStack.spacing = KrabEarTheme.Metrics.tight
        activeStack.alignment = .leading
        activeStack.translatesAutoresizingMaskIntoConstraints = false
        activeStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)

        // Status row
        let statusRow = NSStackView(views: [statusBadgeLabel, NSView(), durationLabel, costLabel])
        statusRow.orientation = .horizontal
        statusRow.spacing = KrabEarTheme.Metrics.standard
        statusRow.alignment = .centerY

        let transcriptHeader = NSTextField(labelWithString: "Транскрипт:")
        transcriptHeader.font = .systemFont(ofSize: KrabEarTheme.Typography.captionLarge.pointSize, weight: .medium)
        transcriptHeader.textColor = KrabEarTheme.Colors.textSecondary

        transcriptScrollView.documentView = transcriptTextView
        transcriptTextView.autoresizingMask = [.width]

        // Buttons row
        let callButtonsRow = NSStackView(views: [hangupButton, interveneButton, NSView()])
        callButtonsRow.orientation = .horizontal
        callButtonsRow.spacing = KrabEarTheme.Metrics.standard
        callButtonsRow.alignment = .centerY

        activeStack.addArrangedSubview(statusRow)
        activeStack.addArrangedSubview(transcriptHeader)
        activeStack.addArrangedSubview(transcriptScrollView)
        activeStack.addArrangedSubview(callButtonsRow)
        activeStack.addArrangedSubview(interveneNoticeLabel)

        activeCardInner.addSubview(activeStack)
        NSLayoutConstraint.activate([
            activeStack.topAnchor.constraint(equalTo: activeCardInner.topAnchor),
            activeStack.leadingAnchor.constraint(equalTo: activeCardInner.leadingAnchor),
            activeStack.trailingAnchor.constraint(equalTo: activeCardInner.trailingAnchor),
            activeStack.bottomAnchor.constraint(equalTo: activeCardInner.bottomAnchor),
            transcriptScrollView.widthAnchor.constraint(equalTo: activeStack.widthAnchor),
        ])
        // Перенос строк по ширине карточки (за вычетом полей стека). Приоритет 490, как у
        // KrabEarTheme.fillWidth: обязательное «== ширина стека» конфликтовало с обязательным
        // «≤ ширина стека − поля», которое wrapLongLabels ставит каждой подписи (PanelLiveResizeTests),
        // а приоритет выше 500 позволял бы тексту распирать окно.
        let noticeFill = interveneNoticeLabel.widthAnchor.constraint(
            equalTo: activeStack.widthAnchor,
            constant: -(activeStack.edgeInsets.left + activeStack.edgeInsets.right))
        noticeFill.priority = NSLayoutConstraint.Priority(490)
        noticeFill.isActive = true

        outerStack.addArrangedSubview(activeCallCard)

        // ---- History ----

        outerStack.addArrangedSubview(historyLabel)

        historyTableView.style = .inset
        historyTableView.intercellSpacing = NSSize(width: 0, height: 2)
        historyTableView.rowHeight = 32
        historyTableView.setAccessibilityLabel("Последние звонки")
        historyTableView.backgroundColor = .clear
        historyTableView.gridStyleMask = []
        historyTableView.dataSource = self
        historyTableView.delegate = self
        historyTableView.doubleAction = #selector(onHistoryRowDoubleClick)
        historyTableView.target = self

        // Columns: Date/Time | To | Duration | Cost | Status | Goal
        let colDate = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("date"))
        colDate.title = "Дата"
        colDate.width = 100

        let colPhone = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("phone"))
        colPhone.title = "Куда"
        colPhone.width = 120

        let colDuration = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("duration"))
        colDuration.title = "Длит."
        colDuration.width = 60

        let colCost = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("cost"))
        colCost.title = "Стоим."
        colCost.width = 65

        let colStatus = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("status"))
        colStatus.title = "Ст."
        colStatus.headerToolTip = "Статус"  // колонка 30 pt: полное слово не помещается
        colStatus.width = 30

        let colGoal = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("goal"))
        colGoal.title = "Цель"
        // Было 160: сумма колонок 535 + поля стиля .inset 32 = 567 > скролла окна 640 (536) —
        // после отрисовки таблица выходила за край и резала «Цель» (офлайн-рендер ресайза).
        // Автоподгонка последней колонки работает по ИЗМЕНЕНИЮ ширины клипа, не при первой
        // раскладке, — поэтому стартовая сумма обязана помещаться в 536: 375 + 120 + 32 = 527.
        colGoal.width = 120
        colGoal.minWidth = 60
        colGoal.resizingMask = .autoresizingMask
        historyTableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle

        for col in [colDate, colPhone, colDuration, colCost, colStatus, colGoal] {
            historyTableView.addTableColumn(col)
        }

        historyTableView.headerView = NSTableHeaderView()

        historyScrollView.documentView = historyTableView
        historyScrollView.heightAnchor.constraint(equalToConstant: 200).isActive = true
        outerStack.addArrangedSubview(historyScrollView)

        // Ширины детей — ширина стека МИНУС его поля (12+12): без вычета блоки выходили
        // за правый край раздела (замер ресайза 2026-11: «ПОСЛЕДНИЕ ЗВОНКИ» за границей).
        let inset = outerStack.edgeInsets.left + outerStack.edgeInsets.right
        for sub in [inputCard, configBannerCard, activeCallCard, historyScrollView] {
            sub.widthAnchor.constraint(equalTo: outerStack.widthAnchor, constant: -inset).isActive = true
        }
        for sub in [historyLabel, providerRow, emergencyStopButton] {
            sub.widthAnchor.constraint(equalTo: outerStack.widthAnchor, constant: -inset).isActive = true
        }

        // Embed in outer scroll. Клип flipped: короткое содержимое стоит у верха высокого окна,
        // а не уезжает вниз (документ-стек не flipped, y=0 внизу).
        scrollOuter.contentView = FlippedClipView()
        scrollOuter.documentView = outerStack

        view.addSubview(scrollOuter)
        NSLayoutConstraint.activate([
            scrollOuter.topAnchor.constraint(equalTo: view.topAnchor),
            scrollOuter.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollOuter.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollOuter.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            outerStack.widthAnchor.constraint(equalTo: scrollOuter.widthAnchor),
        ])
    }

    // MARK: - View helpers

    private func makeCard() -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = KrabEarTheme.Metrics.cardCornerRadius
        v.layer?.cornerCurve = .continuous
        v.layer?.borderWidth = 0.5
        v.layer?.borderColor = KrabEarTheme.Colors.border.cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        let inner = NSView()
        inner.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: v.topAnchor),
            inner.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            inner.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
        return v
    }

    private func makeCardInner() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    private func makeRow(label: NSView, control: NSView) -> NSStackView {
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let row = AdaptiveRowStackView()  // строка встаёт столбиком на узком окне
        row.setViews([label, control], in: .leading)
        row.orientation = .horizontal
        row.spacing = KrabEarTheme.Metrics.standard
        row.alignment = .centerY
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        return row
    }

    // MARK: - Targets

    private func wireTargets() {
        startButton.target = self
        startButton.action = #selector(onStartCall)
        hangupButton.target = self
        hangupButton.action = #selector(onHangup)
        interveneButton.target = self
        interveneButton.action = #selector(onIntervene)
        phoneField.target = self
        phoneField.action = #selector(onPhoneFieldCommit)
        phoneField.delegate = self as? NSTextFieldDelegate
        providerSegmented.target = self
        providerSegmented.action = #selector(onProviderChanged)
        emergencyStopButton.target = self
        emergencyStopButton.action = #selector(onEmergencyStop)
    }

    // MARK: - Actions

    @objc private func onPhoneFieldCommit() {
        validateAndPreviewCost()
    }

    /// Вызывается после каждого изменения номера: валидация + cost preview
    private func validateAndPreviewCost() {
        let raw = phoneField.stringValue.trimmingCharacters(in: .whitespaces)
        let valid = isValidE164(raw)

        // Обводка
        phoneField.layer?.borderWidth = 0
        if raw.isEmpty {
            phoneValidationLabel.stringValue = ""
            costEstimateLabel.stringValue = ""
        } else if valid {
            phoneValidationLabel.stringValue = "✓ Корректный формат E.164"
            phoneValidationLabel.textColor = .systemGreen
            phoneField.layer?.borderWidth = 0
            fetchCostEstimate(phone: raw)
        } else {
            phoneValidationLabel.stringValue = "Use E.164 format: +34612345678"
            phoneValidationLabel.textColor = .systemRed
            phoneField.wantsLayer = true
            phoneField.layer?.borderWidth = 1.5
            phoneField.layer?.borderColor = NSColor.systemRed.cgColor
            phoneField.layer?.cornerRadius = 3
            phoneField.toolTip = "Use E.164 format: +34612345678"
            costEstimateLabel.stringValue = ""
        }
        if raw.isEmpty || valid {
            phoneField.layer?.borderWidth = 0
            phoneField.toolTip = nil
        }
    }

    /// IPC вызов call_estimate_cost → показывает ~$X.XXX/min (Country, Provider)
    private func fetchCostEstimate(phone: String) {
        let provider = selectedProvider.settingKey
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = try? self.ipcClient.call(
                method: "call_estimate_cost",
                params: ["phone": phone, "provider": provider]
            )
            DispatchQueue.main.async {
                self.applyCostEstimate(result)
            }
        }
    }

    private func applyCostEstimate(_ response: [String: Any]?) {
        guard let result = response?["result"] as? [String: Any] else {
            costEstimateLabel.stringValue = ""
            return
        }
        let costPerMin  = (result["minute_rate_usd"] as? Double) ?? 0
        let country     = (result["destination"] as? String) ?? ""
        let provider    = (result["provider"] as? String) ?? selectedProvider.settingKey.capitalized

        if costPerMin > 0 {
            let providerTitle = provider.capitalized
            let countryStr = country.isEmpty ? "" : " \(country),"
            costEstimateLabel.stringValue = String(format: "~$%.3f/min (%@%@ %@)", costPerMin, countryStr.isEmpty ? "" : "", country, providerTitle)
            // Более читаемый вариант
            if country.isEmpty {
                costEstimateLabel.stringValue = String(format: "~$%.3f/min (%@)", costPerMin, providerTitle)
            } else {
                costEstimateLabel.stringValue = String(format: "~$%.3f/min (%@, %@)", costPerMin, country, providerTitle)
            }
        } else {
            costEstimateLabel.stringValue = ""
        }
    }

    @objc private func onStartCall() {
        switch dialPhase {
        case .requesting, .verifying: return
        case .ready, .unconfirmed: break
        }
        // Разблокировка — отдельное действие: это нажатие номер не набирает.
        if needsDialUnlock {
            unlockDial()
            return
        }
        // Гард и в действии, не только в доступности кнопки: после второго набора поверх живого
        // звонка первый теряет «Положить трубку» и экстренную остановку (backend набор пропускает).
        guard !isDialBlockedByCall else { return }

        let phone = phoneField.stringValue.trimmingCharacters(in: .whitespaces)
        let goal  = goalField.stringValue.trimmingCharacters(in: .whitespaces)

        guard isValidE164(phone) else {
            phoneValidationLabel.stringValue = "Use E.164 format: +34612345678"
            phoneValidationLabel.textColor = .systemRed
            phoneField.wantsLayer = true
            phoneField.layer?.borderWidth = 1.5
            phoneField.layer?.borderColor = NSColor.systemRed.cgColor
            phoneField.layer?.cornerRadius = 3
            return
        }

        dialPhase = .requesting
        renderStartButton()

        let dial = PendingDial(phone: phone, goal: goal, startedAt: Date())
        let providerKey = self.selectedProvider.settingKey
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // 🔴 До 03.09.2026 кнопка звала call_session_create — журнальную
            // запись, которая НЕ звонила: дороги от IPC до провайдера не
            // существовало. call_start — настоящий набор через Voice Gateway.
            // Без `try?`: брошенная ошибка отличает «не ушло» от «ответ потерян».
            let outcome: CallDialOutcome
            do {
                outcome = CallDialOutcome.parse(try self.ipcClient.call(
                    method: "call_start",
                    params: ["phone": phone, "goal_text": goal, "prompt": goal,
                             "provider": providerKey]
                ))
            } catch {
                outcome = CallDialOutcome.from(error: error)
            }
            DispatchQueue.main.async {
                self.handleDialOutcome(outcome, dial: dial)
            }
        }
    }

    // MARK: - Защита от второго набора

    /// Звонок, не дошедший до конечного статуса.
    private var unfinishedSession: CallSession? {
        guard let session = currentSession, session.status != .ended, session.status != .error else { return nil }
        return session
    }

    private var isCallStatusLost: Bool { pollFailureCount >= Self.lostPollThreshold }

    private var isDialBlockedByCall: Bool {
        guard let session = unfinishedSession else { return false }
        return unlockedSessionID != session.sessionID
    }

    /// Нужно явное действие владельца: исход прошлого набора неизвестен, звонок потерян
    /// или его не удаётся завершить.
    private var needsDialUnlock: Bool {
        if case .unconfirmed = dialPhase { return true }
        return (isCallStatusLost || endCheck == .stillLive) && isDialBlockedByCall
    }

    /// Единственное место, где меняются доступность и подпись кнопки набора.
    private func renderStartButton() {
        var title = "Начать звонок"
        var enabled = false
        var hint: String?
        switch dialPhase {
        case .requesting:
            title = "Набираем..."
        case .verifying:
            title = "Проверяю звонок…"
        case .ready, .unconfirmed:
            if needsDialUnlock {
                title = "Разблокировать набор"
                enabled = true
                hint = "Сначала убедитесь в Voice Gateway, что звонка нет. Это нажатие номер не набирает"
            } else if isDialBlockedByCall {
                hint = "Сначала завершите текущий звонок"
            } else {
                enabled = true
            }
        }
        startButton.title = title
        startButton.isEnabled = enabled
        startButton.toolTip = hint
    }

    private func unlockDial() {
        guard case .unconfirmed(let dial) = dialPhase else {
            // Потерянный или незавершаемый звонок: набор разрешён, но управление старым остаётся
            // до успешного нового набора.
            unlockedSessionID = currentSession?.sessionID
            renderStartButton()
            return
        }
        // Повторная сверка: backend мог записать звонок уже после первой.
        findDialedCall(dial) { [weak self] match in
            guard let self else { return }
            if let match {
                self.adoptDialedCall(match, dial: dial)
            } else {
                self.dialPhase = .ready
                self.renderStartButton()
            }
        }
    }

    private func verifyUnknownDial(_ dial: PendingDial, message: String) {
        findDialedCall(dial) { [weak self] match in
            guard let self else { return }
            if let match {
                self.adoptDialedCall(match, dial: dial)
                return
            }
            self.dialPhase = .unconfirmed(dial)
            self.renderStartButton()
            self.showCallError(message + " Набор заблокирован: убедившись в Voice Gateway, что звонка нет, "
                + "нажмите «Разблокировать набор».")
        }
    }

    private func findDialedCall(_ dial: PendingDial,
                                completion: @escaping @MainActor (CallDialRecovery.Match?) -> Void) {
        dialPhase = .verifying
        renderStartButton()
        let ipc = ipcClient
        Task { @MainActor in
            let response = try? await ipc.callAsync(
                method: "call_session_list",
                params: ["limit": 10],
                timeoutSec: IPCClient.quickTimeoutSec
            )
            completion(CallDialRecovery.liveMatch(in: response, phone: dial.phone, dialStartedAt: dial.startedAt))
        }
    }

    private func adoptDialedCall(_ match: CallDialRecovery.Match, dial: PendingDial) {
        dialPhase = .ready
        showStartedCall(sessionID: match.sessionID, status: match.status, dial: dial)
        showCallNotice("Ответ на набор не получен, но в журнале есть идущий звонок на этот номер: "
            + "управление восстановлено.", severity: "warn")
    }

    private func showStartedCall(sessionID: String, status: CallSession.Status, dial: PendingDial) {
        let session = CallSession(
            sessionID: sessionID,
            status: status,
            phone: dial.phone,
            goal: dial.goal,
            startedAt: dial.startedAt,
            endedAt: nil,
            transcript: "",
            costUSD: 0,
            errorMessage: nil
        )
        currentSession = session
        updateSessionUI(session: session)
        startSessionPolling(sessionID: sessionID)
    }

    /// Звонок, статус которого не читается (backend молчит, запись пропала), не должен запирать
    /// набор навсегда; первый снова прочитанный статус возвращает защиту.
    private func notePollResult(readable: Bool, sessionID: String) {
        guard let session = unfinishedSession, session.sessionID == sessionID else { return }
        if readable {
            if isCallStatusLost, interveneNoticeLabel.stringValue == Self.lostStatusNotice {
                hideCallNotice(keepingError: false)
            }
            pollFailureCount = 0
            // Разрешение, выданное из-за незавершаемого звонка, читаемый статус не отменяет.
            if endCheck != .stillLive { unlockedSessionID = nil }
            return
        }
        pollFailureCount += 1
        guard pollFailureCount == Self.lostPollThreshold else { return }
        renderStartButton()
        showCallNotice(Self.lostStatusNotice, severity: "error")
    }

    /// Завершение кнопкой не подтверждено. Сам по себе этот отказ набор не освобождает.
    private func noteUnconfirmedEnd() {
        if endCheck == .notFailed { endCheck = .awaitingPoll }
    }

    /// Звонок, который не удаётся завершить, а опрос видит идущим (шлюз не подтверждает сброс,
    /// журнал не закрывается), не должен запирать набор: предлагаем ту же явную разблокировку.
    private func confirmEndStillLive(sessionID: String) {
        guard endCheck == .awaitingPoll, unfinishedSession?.sessionID == sessionID else { return }
        endCheck = .stillLive
        renderStartButton()
        showCallNotice(Self.stuckEndNotice, severity: "error")
    }

    @objc private func onHangup() {
        guard let sessionID = currentSession?.sessionID else { return }
        hangupButton.isEnabled = false
        hideCallNotice(keepingError: false)  // прошлая ошибка не должна выглядеть ответом на этот запрос
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (response, error) = self.callSessionEnd(sessionID: sessionID)
            DispatchQueue.main.async {
                let outcome = error.map(CallEndOutcome.from(error:)) ?? CallEndOutcome.parse(response)
                self.applyHangupOutcome(outcome, sessionID: sessionID)
            }
        }
    }

    /// `call_session_end` без `try?`: брошенная ошибка нужна, чтобы отличить отказ от неизвестного исхода.
    nonisolated private func callSessionEnd(sessionID: String) -> ([String: Any]?, Error?) {
        do {
            let response = try ipcClient.call(method: "call_session_end",
                                              params: ["id": sessionID, "reason": "completed"])
            return (response, nil)
        } catch {
            return (nil, error)
        }
    }

    /// Исход «Положить трубку». internal — тесты подают исход без IPC.
    func applyHangupOutcome(_ outcome: CallEndOutcome, sessionID: String) {
        // Ответ по прошлой сессии: текущую (другую) не трогаем ни статусом, ни кнопкой, ни строкой.
        guard currentSession?.sessionID == sessionID else { return }
        // E4 п.2: `.ended` только при подтверждённом ответе. Отказ/неизвестность оставляет сессию
        // живой (polling продолжается), иначе живой звонок выглядел бы завершённым.
        guard case .ended = outcome else {
            // Конкурирующая экстренная остановка уже могла завершить сессию.
            guard CallEndOutcome.shouldRestoreAfterFailedEnd(
                sessionAlreadyEnded: currentSession?.status == .ended) else { return }
            noteUnconfirmedEnd()
            hangupButton.isEnabled = true
            showCallError(outcome == .unknown
                ? "Нет подтверждения завершения: звонок мог остаться активным, результат неизвестен. "
                    + "Статус обновится по опросу; при необходимости используйте экстренную остановку."
                : "Не удалось завершить звонок. Повторите или используйте экстренную остановку.")
            return
        }
        stopSessionPolling()
        var s = currentSession
        s?.status = .ended
        s?.endedAt = Date()
        currentSession = s
        updateSessionUI(session: currentSession)
        loadCallHistory()
    }

    /// Экстренная остановка — hangup БЕЗ confirmation dialog
    @objc private func onEmergencyStop() {
        guard let sessionID = currentSession?.sessionID else { return }
        emergencyStopButton.isEnabled = false
        hideCallNotice(keepingError: false)  // прошлая ошибка не должна выглядеть ответом на этот запрос
        stopSessionPolling()
        let statusBeforeStop = currentSession?.status
        var s = currentSession
        s?.status = .ending
        currentSession = s
        updateSessionUI(session: currentSession)

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            let (response, error) = self.callSessionEnd(sessionID: sessionID)
            DispatchQueue.main.async {
                let outcome = error.map(CallEndOutcome.from(error:)) ?? CallEndOutcome.parse(response)
                self.applyEmergencyStopOutcome(outcome, sessionID: sessionID, statusBeforeStop: statusBeforeStop)
            }
        }
    }

    /// Исход экстренной остановки. internal — тесты подают исход без IPC.
    func applyEmergencyStopOutcome(_ outcome: CallEndOutcome, sessionID: String,
                                   statusBeforeStop: CallSession.Status?) {
        // Ответ по прошлой сессии: статус и поллинг текущей не трогаем. Кнопку возвращаем —
        // updateSessionUI её не включает, иначе новая сессия осталась бы без экстренной остановки.
        guard currentSession?.sessionID == sessionID else {
            emergencyStopButton.isEnabled = true
            return
        }
        // E4 п.2: при отказе/неизвестности возвращаем прежний статус и polling — звонок мог остаться живым.
        guard case .ended = outcome else {
            // Конкурирующий hangup уже мог завершить сессию: «оживлять» её нельзя.
            guard CallEndOutcome.shouldRestoreAfterFailedEnd(
                sessionAlreadyEnded: currentSession?.status == .ended) else {
                emergencyStopButton.isEnabled = true
                return
            }
            var restored = currentSession
            if let statusBeforeStop { restored?.status = statusBeforeStop }
            currentSession = restored
            updateSessionUI(session: currentSession)
            noteUnconfirmedEnd()
            startSessionPolling(sessionID: sessionID)
            emergencyStopButton.isEnabled = true
            showCallError(outcome == .unknown
                ? "Нет подтверждения остановки: звонок мог остаться активным, результат неизвестен. "
                    + "Повторите экстренную остановку."
                : "Не удалось остановить звонок. Повторите попытку.")
            return
        }
        var s2 = currentSession
        s2?.status = .ended
        s2?.endedAt = Date()
        currentSession = s2
        updateSessionUI(session: currentSession)
        emergencyStopButton.isEnabled = true
        loadCallHistory()
    }

    @objc private func onIntervene() {
        // Кнопка не переключается заранее: только подтверждённый ответ (CallInterveneState).
        guard let request = interveneState.begin() else { return }
        renderInterveneButton()
        // Прошлый исход «Вмешаться» не должен выглядеть ответом на этот запрос. Ошибку завершения
        // звонка не прячем: звонок мог остаться живым, а нажатие «Вмешаться» её не исправляет.
        hideCallNotice(keepingError: true)
        let ipc = ipcClient
        Task { @MainActor [weak self] in
            let outcome: CallInterveneOutcome
            do {
                let response = try await ipc.callAsync(
                    method: request.method,
                    params: ["session_id": request.sessionID],
                    timeoutSec: IPCClient.quickTimeoutSec
                )
                outcome = CallInterveneOutcome.parse(response, request: request)
            } catch {
                outcome = CallInterveneOutcome.from(error: error)
            }
            self?.finishIntervene(request, outcome: outcome)
        }
    }

    private func finishIntervene(_ request: CallInterveneState.Request, outcome: CallInterveneOutcome) {
        // nil — ответ по прошлой или уже завершённой сессии: молча отбрасываем.
        guard let notice = interveneState.finish(request, outcome: outcome) else { return }
        renderInterveneButton()
        showInterveneNotice(notice, outcome: outcome)
    }

    /// Показ исхода без модальности: экстренная остановка и «Положить трубку» остаются доступны.
    func showInterveneNotice(_ notice: CallInterveneNotice, outcome: CallInterveneOutcome) {
        showCallNotice("\(notice.title). \(notice.message)", severity: outcome == .localOnly ? "info" : "warn")
    }

    /// Строка уведомления в карточке звонка + озвучка VoiceOver; привязана к текущей сессии.
    private func showCallNotice(_ text: String, severity: String) {
        // Видимая ошибка завершения/остановки этой же сессии важнее info/warn «Вмешаться»: поздний
        // исход вмешательства не должен затирать «Не удалось завершить звонок», пока звонок жив.
        // Сам исход всё равно озвучивается VoiceOver.
        if severity != "error", isCallErrorNoticeVisible {
            interveneAnnouncer.announce(message: text, severity: severity, element: interveneNoticeLabel)
            return
        }
        interveneNoticeLabel.stringValue = text
        interveneNoticeLabel.isHidden = false
        callNoticeSessionID = currentSession?.sessionID
        callNoticeSeverity = severity
        interveneAnnouncer.announce(message: text, severity: severity, element: interveneNoticeLabel)
    }

    /// На экране ошибка управления звонком, относящаяся к текущей сессии.
    private var isCallErrorNoticeVisible: Bool {
        !interveneNoticeLabel.isHidden && callNoticeSeverity == "error"
            && callNoticeSessionID != nil && callNoticeSessionID == currentSession?.sessionID
    }

    /// Прячет строку уведомления перед новым запросом; `keepingError` оставляет видимую ошибку сессии.
    private func hideCallNotice(keepingError: Bool) {
        if keepingError, isCallErrorNoticeVisible { return }
        interveneNoticeLabel.isHidden = true
    }

    /// Ошибка управления звонком. Пока звонок активен — строкой в карточке: sheet перекрыл бы
    /// «ЭКСТРЕННО ПРЕРВАТЬ» и повтор (K12-C). Без активного звонка — обычный sheet.
    private func showCallError(_ message: String) {
        if let status = currentSession?.status, CallSession.Status.liveCallStatuses.contains(status) {
            showCallNotice("Ошибка автозвонка. \(message)", severity: "error")
        } else {
            showError(message)
        }
    }

    private func renderInterveneButton() {
        interveneButton.title = interveneState.buttonTitle
        interveneButton.isEnabled = interveneState.isButtonEnabled
    }

    @objc private func onProviderChanged() {
        // Выбор из одного: провайдер остаётся шлюзом при любом сегменте.
        selectedProvider = .gateway
        refreshProviderStatus()
        // Если уже введён корректный номер — обновить estimate
        let raw = phoneField.stringValue.trimmingCharacters(in: .whitespaces)
        if isValidE164(raw) { fetchCostEstimate(phone: raw) }
    }

    /// Click по строке истории → показать полный транскрипт в modal
    @objc private func onHistoryRowDoubleClick() {
        let row = historyTableView.clickedRow
        guard row >= 0 && row < callHistory.count else { return }
        let item = callHistory[row]
        showTranscriptModal(for: item)
    }

    // MARK: - Provider status

    /// Опрашивает IPC get_settings → проверяет настроены ли параметры провайдера
    private func refreshProviderStatus() {
        let provider = selectedProvider.settingKey
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = try? self.ipcClient.call(method: "get_settings", params: [:])
            DispatchQueue.main.async {
                self.applyProviderStatus(result, provider: provider)
            }
        }
    }

    func applyProviderStatus(_ response: [String: Any]?, provider: String) {
        guard let settings = response?["result"] as? [String: Any] else {
            // Ответа нет: не «настроен» и не «не настроен» — честно «неизвестно», без вечного «Проверяю…».
            providerStatusLabel.stringValue = "Не удалось проверить"
            providerStatusLabel.toolTip = "Krab Ear не ответил на запрос настроек"
            return
        }
        // Готовность = настройки Voice Gateway. Ключи удалённых адаптеров
        // (telnyx_*, twilio_*, sip_*) больше ничего не значат.
        let url = (settings["voice_gateway_url"] as? String) ?? ""
        let key = (settings["voice_gateway_api_key"] as? String) ?? ""
        let isConfigured = !url.isEmpty && !key.isEmpty
        providerStatusDot.contentTintColor = isConfigured ? NSColor.systemGreen : NSColor.systemGray
        providerStatusDot.toolTip = isConfigured
            ? "Voice Gateway настроен"
            : "Voice Gateway: адрес или ключ не заданы в Настройках"
        providerStatusLabel.stringValue = isConfigured ? "Настроен" : "Не настроен"
        providerStatusLabel.toolTip = providerStatusDot.toolTip
    }

    // MARK: - Transcript modal

    private func showTranscriptModal(for item: CallHistoryItem) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
                           styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        panel.title = "Транскрипт — \(item.phone)"
        panel.isReleasedWhenClosed = false

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 48, width: 496, height: 320))
        scroll.autoresizingMask = [.width, .height]
        let tv = NSTextView(frame: scroll.bounds)
        tv.isEditable = false
        let text = item.summary.isEmpty ? "(нет записей транскрипта)" : item.summary
        tv.string = "Цель: \(item.goal)\nНомер: \(item.phone)\nДлительность: \(item.durationFormatted)\nСтоимость: \(item.costUSD > 0 ? String(format: "$%.3f", item.costUSD) : "—")\n\n\(text)"
        tv.font = KrabEarTheme.Typography.bodyLarge
        scroll.documentView = tv

        let closeBtn = ThemeSecondaryButton(title: "Закрыть", target: nil, action: nil)
        closeBtn.frame = NSRect(x: 420, y: 12, width: 88, height: 28)
        closeBtn.target = self
        closeBtn.action = #selector(onCloseTranscriptModal(_:))

        panel.contentView?.addSubview(scroll)
        panel.contentView?.addSubview(closeBtn)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func onCloseTranscriptModal(_ sender: NSButton) {
        sender.window?.close()
    }

    // MARK: - Dial response handler

    private func handleDialOutcome(_ outcome: CallDialOutcome, dial: PendingDial) {
        dialPhase = .ready
        renderStartButton()

        // E4 п.2: строгий разбор (CallDialOutcome): успех = непустой session_id и ok != false.
        switch outcome {
        case .notDelivered:
            showCallError("Нет связи с backend, запрос набора не отправлен. Убедитесь, что сервис запущен.")
        case .missingResponse:
            verifyUnknownDial(dial, message: "Ответ на набор не получен: звонок мог начаться.")
        case .needsConfiguration:
            // Не настроен провайдер — показать баннер, а не молчать.
            showConfigBanner(true)
        case .failed(let code) where CallDialOutcome.unknownDialCodes.contains(code):
            verifyUnknownDial(dial, message: CallDialOutcome.failureMessage(code: code))
        case .failed(let code):
            showCallError(CallDialOutcome.failureMessage(code: code))
        case .started(let sessionID, let statusRaw):
            showStartedCall(
                sessionID: sessionID,
                status: CallBackendStatus.uiRawValue(statusRaw).flatMap(CallSession.Status.init(rawValue:)) ?? .dialing,
                dial: dial
            )
        }
    }

    // MARK: - Session polling

    private func startSessionPolling(sessionID: String) {
        stopSessionPolling()  // перезапуск без invalidate оставил бы осиротевшие таймеры
        durationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateDurationLabel() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollSessionStatus(sessionID: sessionID) }
        }
    }

    private func stopSessionPolling() {
        durationTimer?.invalidate()
        durationTimer = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func pollSessionStatus(sessionID: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = try? self.ipcClient.call(
                method: "call_session_get",
                params: ["id": sessionID]
            )
            DispatchQueue.main.async {
                self.applySessionPoll(result, sessionID: sessionID)
            }
        }
    }

    /// internal — тесты подают ответ опроса без таймера.
    func applySessionPoll(_ response: [String: Any]?, sessionID: String) {
        notePollResult(readable: response?["result"] is [String: Any], sessionID: sessionID)
        guard var session = currentSession,
              let result = response?["result"] as? [String: Any] else { return }

        let statusRaw  = (result["status"] as? String) ?? session.status.rawValue
        let entries = result["transcript_history"] as? [[String: Any]] ?? []
        let transcript = entries.isEmpty
            ? session.transcript
            : entries.map { "\($0["speaker"] as? String ?? "?"): \($0["text"] as? String ?? "")" }.joined(separator: "\n")
        let cost       = (result["cost_usd"] as? Double) ?? session.costUSD

        // Журнал backend говорит completed/failed, UI — ended/error: без перевода конец не виден.
        session.status    = CallBackendStatus.uiRawValue(statusRaw).flatMap(CallSession.Status.init(rawValue:))
            ?? session.status
        session.transcript = transcript
        session.costUSD   = cost

        if session.status == .ended || session.status == .error {
            session.endedAt = Date()
            stopSessionPolling()
            loadCallHistory()
        }

        currentSession = session
        updateSessionUI(session: session)
        confirmEndStillLive(sessionID: sessionID)
    }

    // MARK: - UI update

    /// Текущая сессия + перерисовка. internal — тесты подставляют живую сессию без IPC-поллинга.
    func displaySession(_ session: CallSession?) {
        currentSession = session
        updateSessionUI(session: session)
    }

    /// Тестам: остались ли таймеры опроса и длительности.
    var hasSessionTimers: Bool { durationTimer != nil || pollTimer != nil }

    /// Тестам: остановить опрос, запущенный путём восстановления после неудачной остановки.
    func stopSessionPollingForTesting() { stopSessionPolling() }

    private func updateSessionUI(session: CallSession?) {
        if session?.sessionID != dialGuardSessionID {
            dialGuardSessionID = session?.sessionID
            pollFailureCount = 0
            unlockedSessionID = nil
            endCheck = .notFailed
        }
        renderStartButton()
        interveneState.bind(session: session)
        renderInterveneButton()
        guard let session else {
            statusBadgeLabel.stringValue = "●  Ожидание"
            statusBadgeLabel.textColor = .secondaryLabelColor
            durationLabel.isHidden = true
            costLabel.isHidden = true
            hangupButton.isHidden = true
            interveneButton.isHidden = true
            interveneNoticeLabel.isHidden = true
            emergencyStopButton.isHidden = true
            transcriptTextView.string = ""
            return
        }

        statusBadgeLabel.stringValue = "●  \(session.status.displayTitle)"
        statusBadgeLabel.textColor = session.status.badgeColor
        durationLabel.isHidden = session.startedAt == nil
        costLabel.isHidden = session.costUSD == 0

        if session.costUSD > 0 {
            costLabel.stringValue = String(format: "$%.3f", session.costUSD)
        }

        transcriptTextView.string = session.transcript.isEmpty
            ? (session.status == .idle ? "" : "Транскрипт появится здесь...")
            : session.transcript

        let isActive = CallSession.Status.liveCallStatuses.contains(session.status)
        hangupButton.isHidden = !isActive
        interveneButton.isHidden = !isActive
        // Уведомление относится к текущему звонку: после его конца или при переходе на другой не висит.
        if !isActive || session.sessionID != callNoticeSessionID { interveneNoticeLabel.isHidden = true }
        hangupButton.isEnabled = true

        // Кнопка экстренного прерывания — видна при ЛЮБОМ активном звонке
        emergencyStopButton.isHidden = !isActive
    }

    private func updateDurationLabel() {
        guard let startedAt = currentSession?.startedAt,
              currentSession?.endedAt == nil else { return }
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        let m = elapsed / 60
        let s = elapsed % 60
        durationLabel.stringValue = String(format: "%02d:%02d", m, s)
    }

    // MARK: - History

    private func loadCallHistory() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let response = try? self.ipcClient.call(
                method: "call_session_list",
                params: ["limit": 10]
            )
            DispatchQueue.main.async {
                self.applyHistoryResponse(response)
            }
        }
    }

    func applyHistoryResponse(_ response: [String: Any]?) {
        guard let items = (response?["result"] as? [String: Any])?["sessions"] as? [[String: Any]] else {
            return
        }
        callHistory = items.compactMap { dict -> CallHistoryItem? in
            guard let id = dict["id"] as? String else { return nil }
            return CallHistoryItem(
                sessionID: id,
                phone:    (dict["phone_number"] as? String) ?? "",
                goal:     (dict["goal_text"]    as? String) ?? "",
                status:   (dict["status"]   as? String) ?? "unknown",
                durationSec: (dict["duration_sec"] as? Double) ?? 0,
                costUSD:  (dict["cost_usd"] as? Double) ?? 0,
                startedAt:(dict["started_at"] as? String) ?? "",
                summary:  (dict["summary"]  as? String) ?? ""
            )
        }
        historyTableView.reloadData()
    }

    // MARK: - Helpers

    func isValidE164(_ s: String) -> Bool {
        let pattern = #"^\+[1-9]\d{6,14}$"#
        return s.range(of: pattern, options: .regularExpression) != nil
    }

    private func showError(_ msg: String, title: String = "Ошибка автозвонка") {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = msg
        alert.addButton(withTitle: "OK")
        if let window = view.window {
            AlertSheetPresentation.presenter.presentAlert(alert, for: window) { _ in }
        } else {
            // Без окна runModal() блокирует main thread → AppHang (KRAB-EAR-AGENT-E).
            // Call automation может выполняться в фоне, окно может быть не на переднем плане.
            NSLog("[KrabEar] CallAutomation showError bail (no window): %@", msg)
        }
    }

    func showConfigBanner(_ show: Bool) {
        configBannerCard.isHidden = !show
    }
}

// MARK: - NSTableViewDataSource & Delegate

extension CallAutomationController: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tableView: NSTableView) -> Int { callHistory.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = callHistory[row]
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: "")
        label.font = KrabEarTheme.Typography.captionLarge
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])

        switch tableColumn?.identifier.rawValue {
        case "date":
            // Показываем дату+время если есть
            let dateStr = item.startedAt
            label.stringValue = dateStr.count >= 16 ? String(dateStr.prefix(16)) : String(dateStr.prefix(10))

        case "phone":
            label.stringValue = item.phone

        case "duration":
            label.stringValue = item.durationFormatted

        case "cost":
            label.stringValue = item.costUSD > 0 ? String(format: "$%.3f", item.costUSD) : "—"

        case "status":
            // Иконка статуса
            let st = CallSession.Status(rawValue: item.status)
            let icon = st?.historyIcon ?? "•"
            label.stringValue = icon
            // Значок и цвет без слова: слово — для VoiceOver и во всплывающей подсказке.
            let word = st?.displayTitle ?? "Неизвестно"
            label.setAccessibilityLabel(word)
            label.toolTip = word
            label.textColor = st?.historyIconColor ?? .secondaryLabelColor
            label.font = .systemFont(ofSize: 14)
            label.alignment = .center

        case "goal":
            label.stringValue = item.goal

        default:
            break
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 28 }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }
}
