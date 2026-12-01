/*
 PanelOrdering — единая граница команд, меняющих видимость служебных NSPanel.

 Рабочая реализация передаёт команды AppKit без изменений. Unit-тесты подменяют
 её записывающим no-op, поэтому могут проверять layout и логику HUD-панелей,
 не выводя окна поверх рабочего стола пользователя.
*/

import AppKit

protocol PanelOrdering: Sendable {
    @MainActor func orderFront(_ panel: NSPanel)
    @MainActor func orderFrontRegardless(_ panel: NSPanel)
    @MainActor func orderOut(_ panel: NSPanel)
    @MainActor func isVisible(_ panel: NSPanel) -> Bool
}

/// Единственная production-реализация: сохраняет исходные вызовы AppKit 1-в-1.
struct AppKitPanelOrdering: PanelOrdering {
    @MainActor func orderFront(_ panel: NSPanel) {
        panel.orderFront(nil)
    }

    @MainActor func orderFrontRegardless(_ panel: NSPanel) {
        panel.orderFrontRegardless()
    }

    @MainActor func orderOut(_ panel: NSPanel) {
        panel.orderOut(nil)
    }

    @MainActor func isVisible(_ panel: NSPanel) -> Bool {
        panel.isVisible
    }
}

/// Изолированный runtime сохраняет логику HUD, но не передаёт команды AppKit.
struct NoOpPanelOrdering: PanelOrdering {
    @MainActor func orderFront(_ panel: NSPanel) {}
    @MainActor func orderFrontRegardless(_ panel: NSPanel) {}
    @MainActor func orderOut(_ panel: NSPanel) {}
    @MainActor func isVisible(_ panel: NSPanel) -> Bool { false }
}

/// Вариант для неизолированных вызывателей (CallObserverHUD и его координатор
/// живут в Swift 5 без `@MainActor`): те же команды AppKit, что звались напрямую,
/// без runtime-проверки изоляции — прод-поведение не меняется.
protocol HUDPanelOrdering {
    func orderFrontRegardless(_ panel: NSPanel)
    func orderOut(_ panel: NSPanel)
    func isVisible(_ panel: NSPanel) -> Bool
}

struct AppKitHUDPanelOrdering: HUDPanelOrdering {
    func orderFrontRegardless(_ panel: NSPanel) { panel.orderFrontRegardless() }
    func orderOut(_ panel: NSPanel) { panel.orderOut(nil) }
    func isVisible(_ panel: NSPanel) -> Bool { panel.isVisible }
}

/// Та же граница для обычных окон (`NSWindowController`): показ с key-фокусом
/// и проверка видимости. Тесты подменяют её шпионом, и окно не выходит на экран.
protocol WindowOrdering: Sendable {
    @MainActor func showAndMakeKey(_ controller: NSWindowController)
    @MainActor func isVisible(_ window: NSWindow) -> Bool
}

/// Production-реализация: те же вызовы AppKit, что были в контроллерах.
struct AppKitWindowOrdering: WindowOrdering {
    @MainActor func showAndMakeKey(_ controller: NSWindowController) {
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    @MainActor func isVisible(_ window: NSWindow) -> Bool {
        window.isVisible
    }
}
