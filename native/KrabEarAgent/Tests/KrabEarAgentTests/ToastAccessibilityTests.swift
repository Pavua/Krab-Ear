/*
 ToastAccessibilityTests — доступность тостов и состояний панелей (карточка A1).

 Покрытие:
 1. ToastAnnouncer: приоритет и текст по severity, пустое сообщение не озвучивается.
 2. BackendToast.show озвучивает сообщение через подменённый poster.
 3. ErrorToastPresenter озвучивает тост при показе, подпись/роль кнопки закрытия,
    AXCancel закрывает critical-тост.
 4. PanelStateView: индикатор загрузки имеет подпись для VoiceOver.

 Реальный VoiceOver не используется: отправка подменяется записывающим poster.
*/

import XCTest
import AppKit
@testable import KrabEarAgent

// MARK: - Запись объявлений

@MainActor
private final class AnnouncementSpy {
    struct Call {
        let text: String
        let priority: NSAccessibilityPriorityLevel
    }

    private(set) var calls: [Call] = []

    func record(text: String, priority: NSAccessibilityPriorityLevel) {
        calls.append(Call(text: text, priority: priority))
    }

    func makeAnnouncer() -> ToastAnnouncer {
        ToastAnnouncer(poster: { [self] _, text, priority in
            self.record(text: text, priority: priority)
        })
    }
}

// MARK: - Панель без экрана

@MainActor
private final class A11yPanelFactory: ToastPanelFactory {
    func makePanel(frame: NSRect) -> NSPanel {
        NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
    }
}

// MARK: - Хелперы

@MainActor
private func makeA11yPayload(severity: String, message: String = "Движок не отвечает") -> KrabErrorPayload {
    KrabErrorPayload(
        severity: severity,
        component: "test",
        code: "a11y.\(severity)",
        message_user: message,
        message_debug: "",
        timestamp: "2026-12-01T00:00:00+00:00"
    )
}

@MainActor
private func collectSubviews<T: NSView>(of root: NSView, as type: T.Type) -> [T] {
    var found: [T] = []
    for sub in root.subviews {
        if let match = sub as? T { found.append(match) }
        found.append(contentsOf: collectSubviews(of: sub, as: type))
    }
    return found
}

@MainActor
private func findDismissButton(in root: NSView) -> NSButton? {
    collectSubviews(of: root, as: NSButton.self).first {
        $0.title == "×"
    }
}

// MARK: - Тесты

@MainActor
final class ToastAccessibilityTests: XCTestCase {

    // MARK: 1. ToastAnnouncer

    func test_priority_by_severity() {
        XCTAssertEqual(ToastAnnouncer.priority(forSeverity: "info"), .medium)
        XCTAssertEqual(ToastAnnouncer.priority(forSeverity: "warn"), .medium)
        XCTAssertEqual(ToastAnnouncer.priority(forSeverity: "error"), .high)
        XCTAssertEqual(ToastAnnouncer.priority(forSeverity: "critical"), .high)
        XCTAssertEqual(ToastAnnouncer.priority(forSeverity: "unknown"), .medium)
    }

    func test_announce_posts_severity_word_message_and_priority() {
        let spy = AnnouncementSpy()
        let announcer = spy.makeAnnouncer()

        announcer.announce(message: "Движок остановлен", severity: "critical", element: NSObject())

        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls.first?.text, "Критично: Движок остановлен")
        XCTAssertEqual(spy.calls.first?.priority, .high)
    }

    func test_announce_info_uses_medium_priority() {
        let spy = AnnouncementSpy()
        spy.makeAnnouncer().announce(message: "Модель загружена", severity: "info", element: NSObject())

        XCTAssertEqual(spy.calls.first?.text, "Инфо: Модель загружена")
        XCTAssertEqual(spy.calls.first?.priority, .medium)
    }

    func test_announce_skips_blank_message() {
        let spy = AnnouncementSpy()
        let announcer = spy.makeAnnouncer()

        announcer.announce(message: "", severity: "error", element: NSObject())
        announcer.announce(message: "  \n ", severity: "error", element: NSObject())

        XCTAssertTrue(spy.calls.isEmpty, "пустой тост не должен озвучиваться")
    }

    // MARK: 2. BackendToast

    func test_backend_toast_show_announces_message_with_medium_priority() {
        let spy = AnnouncementSpy()
        let toast = BackendToast(panelOrdering: RecordingPanelOrdering(), announcer: spy.makeAnnouncer())
        toast.prewarmPanel()
        XCTAssertTrue(spy.calls.isEmpty, "прогрев панели не озвучивается")

        toast.show("Backend перезапущен", duration: 5.0)

        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls.first?.text, "Внимание: Backend перезапущен")
        XCTAssertEqual(spy.calls.first?.priority, .medium)
    }

    func test_backend_toast_repeat_show_announces_new_text() {
        let spy = AnnouncementSpy()
        let toast = BackendToast(panelOrdering: RecordingPanelOrdering(), announcer: spy.makeAnnouncer())
        toast.prewarmPanel()

        toast.show("Первое", duration: 5.0)
        toast.show("Второе", duration: 5.0)

        XCTAssertEqual(spy.calls.map(\.text), ["Внимание: Первое", "Внимание: Второе"])
    }

    // MARK: 3. ErrorToastPresenter

    func test_presenter_announces_on_show_with_high_priority_for_critical() {
        let spy = AnnouncementSpy()
        let presenter = ErrorToastPresenter(panelFactory: A11yPanelFactory(), announcer: spy.makeAnnouncer())

        presenter.present(error: makeA11yPayload(severity: "critical"))

        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls.first?.text, "Критично: Движок не отвечает")
        XCTAssertEqual(spy.calls.first?.priority, .high)
        presenter.dismissCurrentToast()
    }

    func test_dismiss_button_has_label_and_button_role() throws {
        let presenter = ErrorToastPresenter(panelFactory: A11yPanelFactory(), announcer: AnnouncementSpy().makeAnnouncer())
        let view = presenter.buildToastView(for: makeA11yPayload(severity: "critical"))

        let button = try XCTUnwrap(findDismissButton(in: view), "кнопка закрытия не найдена")
        XCTAssertEqual(button.accessibilityLabel(), "Закрыть")
        XCTAssertEqual(button.accessibilityRole(), .button)
    }

    func test_toast_backdrop_is_labelled_group() throws {
        let presenter = ErrorToastPresenter(panelFactory: A11yPanelFactory(), announcer: AnnouncementSpy().makeAnnouncer())
        let view = presenter.buildToastView(for: makeA11yPayload(severity: "error", message: "Сбой записи"))

        XCTAssertTrue(view is ToastBackdropView)
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .group)
        XCTAssertEqual(view.accessibilityLabel(), "Ошибка: Сбой записи")
    }

    func test_accessibility_cancel_dismisses_critical_toast() throws {
        let spy = AnnouncementSpy()
        let presenter = ErrorToastPresenter(panelFactory: A11yPanelFactory(), announcer: spy.makeAnnouncer())
        presenter.present(error: makeA11yPayload(severity: "critical"))

        let panel = try XCTUnwrap(presenter.activePanel, "critical-тост должен висеть без таймера")
        let backdrop = try XCTUnwrap(panel.contentView as? ToastBackdropView)

        XCTAssertTrue(backdrop.accessibilityPerformCancel(), "AXCancel должен быть обработан")
        XCTAssertNil(presenter.activePanel, "после AXCancel тост закрыт")
    }

    func test_dismiss_button_click_closes_critical_and_drains_queue() throws {
        let presenter = ErrorToastPresenter(panelFactory: A11yPanelFactory(), announcer: AnnouncementSpy().makeAnnouncer())
        presenter.present(error: makeA11yPayload(severity: "critical", message: "Первая"))
        presenter.present(error: makeA11yPayload(severity: "error", message: "Вторая"))
        XCTAssertEqual(presenter.queue.count, 1, "вторая ошибка ждёт за critical")

        let first = try XCTUnwrap(presenter.activePanel?.contentView)
        let button = try XCTUnwrap(findDismissButton(in: first))
        button.performClick(nil)

        XCTAssertEqual(presenter.queue.count, 0, "после закрытия critical очередь продвинулась")
        XCTAssertNotNil(presenter.activePanel)
        presenter.dismissCurrentToast()
    }

    // MARK: 4. PanelStateView

    func test_loading_spinner_has_accessibility_label_from_state_text() throws {
        let view = PanelStateView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        view.show(.loading("Загружаю архив"))

        let spinner = try XCTUnwrap(collectSubviews(of: view, as: NSProgressIndicator.self).first)
        XCTAssertEqual(spinner.accessibilityLabel(), "Загружаю архив")
    }

    func test_loading_spinner_falls_back_to_default_label_for_empty_text() throws {
        let view = PanelStateView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        view.show(.loading(""))

        let spinner = try XCTUnwrap(collectSubviews(of: view, as: NSProgressIndicator.self).first)
        XCTAssertEqual(spinner.accessibilityLabel(), PanelStateView.loadingAccessibilityLabel)
    }
}
