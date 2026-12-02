/*
 DiagnosticsAccessibilityTests — карточка A4: доступность вкладки «Диагностика».

 Без окна, без viewDidLoad (нет таймера и стартовых IPC), без живого backend и без VoiceOver:
 IPC подменяется провайдером, объявления — записывающим замыканием. Буфер обмена не трогаем.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

// MARK: - Помощники тестов

private struct DiagA11yProvider: IPCSocketProviding {
    let responseJSON: String

    func send(payload: Data, timeoutSec: Int) async throws -> Data {
        let response = IPCFakeServerSupport.echoingRequestID(request: Array(payload), into: responseJSON)
        return Data((response + "\n").utf8)
    }
}

@MainActor
private final class DiagA11yRecorder {
    private(set) var phrases: [String] = []
    var onRecord: (() -> Void)?

    func record(_ text: String) {
        phrases.append(text)
        onRecord?()
    }
}

@MainActor
private final class DiagA11yToastPresenter: ToastPresenting {
    var onPresent: (() -> Void)?

    func present(error: KrabErrorPayload) {
        onPresent?()
    }
}

private func diagA11yPayload(
    severity: String,
    component: String = "mlx",
    message: String = "Модель не загрузилась",
    actionId: String? = nil
) -> KrabErrorPayload {
    KrabErrorPayload(
        severity: severity,
        component: component,
        code: "TEST",
        message_user: message,
        message_debug: "",
        timestamp: "2026-12-02T10:00:00.000Z",
        actionable: actionId != nil,
        action_id: actionId
    )
}

// MARK: - Чистые фразы

final class DiagnosticsA11yPhraseTests: XCTestCase {
    func test_actionLabel_namesComponentAndShortensMessage() {
        XCTAssertEqual(
            DiagnosticsA11y.actionLabel(title: "Исправить", component: "MLX", message: "Нет памяти"),
            "Исправить — MLX: Нет памяти"
        )
        let long = DiagnosticsA11y.actionLabel(
            title: "Исправить", component: "MLX", message: String(repeating: "я", count: 300)
        )
        XCTAssertLessThan(long.count, 120)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func test_filterPhrases() {
        XCTAssertTrue(DiagnosticsA11y.filterHelp(isOn: true).hasSuffix("показаны."))
        XCTAssertTrue(DiagnosticsA11y.filterHelp(isOn: false).hasSuffix("скрыты."))
        XCTAssertEqual(DiagnosticsA11y.filterResult(shown: 1, total: 4), "Показано записей: 1 из 4")
    }

    func test_outputAnnouncement_readsHeaderErrorOrWarning_neverContent() {
        XCTAssertEqual(
            HistoryPanelController.diagnosticsAnnouncement("=== Метрики ===\nkey: value"),
            "Обновлён вывод диагностики: Метрики"
        )
        XCTAssertEqual(
            HistoryPanelController.diagnosticsAnnouncement("Ошибка: не удалось получить метрики"),
            "Ошибка: не удалось получить метрики"
        )
        let restore = HistoryPanelController.restorePendingWarning(["restore": ["pending": true]])
        XCTAssertNotNil(restore)
        let withWarning = HistoryPanelController.diagnosticsAnnouncement((restore ?? "") + "\n\n=== Диагностика ===")
        XCTAssertTrue(withWarning.hasPrefix("Восстановление истории не завершено"), withWarning)
        XCTAssertEqual(
            HistoryPanelController.diagnosticsAnnouncement("личный текст из буфера обмена"),
            "Обновлён вывод диагностики"
        )
    }
}

// MARK: - Контроллер вкладки без окна

@MainActor
final class DiagnosticsAccessibilityTests: XCTestCase {

    private func makeController(
        response: String = #"{"ok":true,"result":{}}"#,
        presenter: DiagA11yToastPresenter? = nil
    ) -> (DiagnosticsTabViewController, DiagA11yRecorder) {
        _ = NSApplication.shared
        let ipc = IPCClient(socketPath: "/unused", socketProvider: DiagA11yProvider(responseJSON: response))
        let vc = DiagnosticsTabViewController(ipcClient: ipc, toastPresenter: presenter)
        let recorder = DiagA11yRecorder()
        vc.announce = { recorder.record($0) }
        vc.loadView()
        return (vc, recorder)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func button(titled title: String, in root: NSView) throws -> NSButton {
        try XCTUnwrap(descendants(of: root).compactMap { $0 as? NSButton }.first { $0.title == title }, title)
    }

    private func chip(_ severity: String, in root: NSView) throws -> NSButton {
        try XCTUnwrap(descendants(of: root).compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "chip_\(severity)"
        })
    }

    private func popup(in root: NSView) throws -> NSPopUpButton {
        try XCTUnwrap(descendants(of: root).compactMap { $0 as? NSPopUpButton }.first)
    }

    private func table(in root: NSView) throws -> NSTableView {
        try XCTUnwrap(descendants(of: root).compactMap { $0 as? NSTableView }.first)
    }

    private func isStruckThrough(_ button: NSButton) -> Bool {
        button.attributedTitle.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) != nil
    }

    private func cell(_ column: String, of vc: DiagnosticsTabViewController) throws -> NSView {
        let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column))
        return try XCTUnwrap(vc.tableView(NSTableView(), viewFor: tableColumn, row: 0), column)
    }

    func test_controlsHaveNames() throws {
        let (vc, _) = makeController()
        XCTAssertEqual(try popup(in: vc.view).accessibilityLabel(), "Фильтр по компоненту")
        XCTAssertEqual(try table(in: vc.view).accessibilityLabel(), "Журнал ошибок")
        XCTAssertEqual(try button(titled: "Очистить", in: vc.view).accessibilityLabel(), "Очистить журнал ошибок")
        XCTAssertEqual(try button(titled: "Скопировать", in: vc.view).accessibilityLabel(),
                       "Скопировать показанные ошибки")
        XCTAssertFalse((try button(titled: "Открыть лог", in: vc.view).accessibilityHelp() ?? "").isEmpty)
    }

    func test_severityChip_offStateIsNotColorOnly_andResultIsAnnounced() throws {
        let (vc, recorder) = makeController()
        vc.allErrors = [diagA11yPayload(severity: "warn"), diagA11yPayload(severity: "error")]
        vc.applyFilter()
        XCTAssertTrue(recorder.phrases.isEmpty, "фоновое применение фильтра не озвучивается")
        let warn = try chip("warn", in: vc.view)
        XCTAssertFalse(isStruckThrough(warn))
        XCTAssertEqual(warn.accessibilityHelp(), DiagnosticsA11y.filterHelp(isOn: true))

        warn.performClick(nil)

        XCTAssertEqual(warn.state, .off)
        XCTAssertTrue(isStruckThrough(warn), "выключенный фильтр различим без цвета")
        XCTAssertEqual(warn.accessibilityHelp(), DiagnosticsA11y.filterHelp(isOn: false))
        XCTAssertEqual(warn.title, "Внимание")
        XCTAssertEqual(warn.accessibilityLabel(), "Внимание")
        XCTAssertEqual(recorder.phrases, ["Показано записей: 1 из 2"])

        warn.performClick(nil)

        XCTAssertFalse(isStruckThrough(warn))
        XCTAssertEqual(warn.accessibilityHelp(), DiagnosticsA11y.filterHelp(isOn: true))
        XCTAssertEqual(recorder.phrases.last, "Показано записей: 2 из 2")
    }

    func test_severityChip_programmaticStateUpdatesAppearance() throws {
        let (vc, _) = makeController()
        let info = try chip("info", in: vc.view)
        info.state = .off
        XCTAssertTrue(isStruckThrough(info))
        info.state = .on
        XCTAssertFalse(isStruckThrough(info))
    }

    func test_componentFilter_announcesResult() throws {
        let (vc, recorder) = makeController()
        vc.allErrors = [diagA11yPayload(severity: "warn", component: "stt"), diagA11yPayload(severity: "error")]
        let componentPopup = try popup(in: vc.view)
        componentPopup.selectItem(withTitle: "STT")
        _ = componentPopup.sendAction(componentPopup.action, to: componentPopup.target)
        XCTAssertEqual(recorder.phrases, ["Показано записей: 1 из 2"])
    }

    func test_rows_actionNamesError_iconIsDecorative_messageHasToolTip() throws {
        let (vc, _) = makeController()
        vc.filteredErrors = [diagA11yPayload(severity: "error", actionId: "unload_model")]

        let actionButton = try XCTUnwrap(try cell("action", of: vc).subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(actionButton.title, "Исправить")
        XCTAssertEqual(actionButton.accessibilityLabel(), "Исправить — MLX: Модель не загрузилась")

        let message = try XCTUnwrap(try cell("message", of: vc) as? NSTableCellView)
        XCTAssertEqual(message.textField?.toolTip, "Модель не загрузилась")

        let severity = try XCTUnwrap(try cell("severity", of: vc) as? NSTableCellView)
        XCTAssertEqual(severity.imageView?.cell?.isAccessibilityElement(), false)
    }

    func test_textIsNotBelowReadableSize() throws {
        let (vc, _) = makeController()
        let minimum = KrabEarTheme.Typography.minimumPointSize
        let columns = try table(in: vc.view).tableColumns
        XCTAssertEqual(columns.map { $0.title }, ["Время", "Серьёзность", "Компонент", "Сообщение", "Действие"])
        for column in columns {
            let font = try XCTUnwrap(column.headerCell.attributedStringValue.attribute(
                .font, at: 0, effectiveRange: nil) as? NSFont)
            XCTAssertGreaterThanOrEqual(font.pointSize, minimum, column.title)
        }
        vc.filteredErrors = [diagA11yPayload(severity: "error")]
        let time = try XCTUnwrap(try cell("time", of: vc) as? NSTableCellView)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(time.textField?.font).pointSize, minimum)
        let memory = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }.first {
            $0.stringValue.hasPrefix("Память")
        })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(memory.font).pointSize, minimum)
    }

    func test_memoryLine_keepsFullTextInToolTip_withoutAnnouncement() async throws {
        let (vc, recorder) = makeController(
            response: #"{"ok":true,"result":{"ok":true,"processes":[{"kind":"backend","rss_mb":730}]}}"#
        )
        let memory = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? NSTextField }.first {
            $0.stringValue.hasPrefix("Память")
        })
        await vc.refreshMemoryStats()
        XCTAssertEqual(memory.stringValue, "Память: Backend: 730 MB")
        XCTAssertEqual(memory.toolTip, memory.stringValue)
        XCTAssertTrue(recorder.phrases.isEmpty, "периодическое обновление не озвучивается")
    }

    func test_clear_announcesSuccessAndFailure() async throws {
        for (response, phrase) in [
            // Wire-форма backend: успех очистки всегда несёт целое `cleared`.
            (#"{"ok":true,"result":{"cleared":0}}"#, "Журнал ошибок очищен"),
            (#"{"ok":false,"error":{"message":"отказ"}}"#, "Не удалось очистить журнал ошибок"),
        ] {
            let (vc, recorder) = makeController(response: response)
            let announced = expectation(description: phrase)
            recorder.onRecord = { announced.fulfill() }
            try button(titled: "Очистить", in: vc.view).performClick(nil)
            await fulfillment(of: [announced], timeout: 5.0)
            XCTAssertEqual(recorder.phrases, [phrase])
        }
    }

    func test_executedAction_isAnnounced() async {
        let (vc, recorder) = makeController(response: #"{"ok":true,"result":{"executed":true}}"#)
        let announced = expectation(description: "Успех действия озвучен")
        recorder.onRecord = { announced.fulfill() }
        vc.filteredErrors = [diagA11yPayload(severity: "error", actionId: "unload_model")]
        vc.handleActionButtonTap(at: 0)
        await fulfillment(of: [announced], timeout: 5.0)
        XCTAssertEqual(recorder.phrases, ["Действие выполнено"])
    }

    func test_refusedAction_isLeftToToast() async {
        let presenter = DiagA11yToastPresenter()
        let (vc, recorder) = makeController(
            response: #"{"ok":true,"result":{"executed":false,"reason":"занято"}}"#, presenter: presenter
        )
        let shown = expectation(description: "Тост показан")
        presenter.onPresent = { shown.fulfill() }
        vc.filteredErrors = [diagA11yPayload(severity: "error", actionId: "unload_model")]
        vc.handleActionButtonTap(at: 0)
        await fulfillment(of: [shown], timeout: 5.0)
        XCTAssertTrue(recorder.phrases.isEmpty, "отказ озвучивает сам тост, без дубля")
    }
}
