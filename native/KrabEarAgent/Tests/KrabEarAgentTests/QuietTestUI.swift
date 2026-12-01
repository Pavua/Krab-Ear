/*
 QuietTestUI — тихий UI для unit-тестов: прогон не открывает окна и алерты
 перед владельцем и не забирает фокус.

 - `install(in:)` ставит тихий показчик sheet (`QuietAlertSheetPresenter`) на время
   теста; в teardown — фоновый тихий (не AppKit: см. `background`). Без него контроллер панели на
   тестовом IPC (несуществующий сокет) показывает алерт словаря, а sheet на
   скрытом окне выводит окно на экран.
 - `orderOnScreenInvisibly(_:)` — для тестов, которым AppKit нужен «экранный»
   key-view loop и клики: окно прозрачно, не ловит мышь, без активации и key.

 Гейт `QuietTestUIGateTests` следит, чтобы новые тесты шли через этот файл.
*/

import AppKit
import XCTest
@testable import KrabEarAgent

/// Не показывает sheet, а только запоминает заголовки; отвечает `nil`, как ветка «нет окна».
@MainActor
final class QuietAlertSheetPresenter: AlertSheetPresenting {
    private(set) var alertTitles: [String] = []
    private(set) var panelTitles: [String] = []

    func presentAlert(_ alert: NSAlert, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        alertTitles.append(alert.messageText)
        completion(nil)
    }

    func presentPanel(_ panel: NSSavePanel, for window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        panelTitles.append(panel.title)
        completion(nil)
    }

    private(set) var windowSheetTitles: [String] = []

    func presentWindowSheet(_ sheet: NSWindow, for parent: NSWindow,
                            completion: @escaping (NSApplication.ModalResponse?) -> Void) {
        windowSheetTitles.append(sheet.title)
        completion(nil)
    }
}

enum QuietTestUI {
    /// Куда уходят sheet между тестами. Контроллеры прошлых тестов живут дольше теста,
    /// и их асинхронные алерты (ответ IPC пришёл после teardown) иначе попали бы в
    /// AppKit — настоящий sheet и окно на экране. Поэтому AppKit не возвращаем.
    @MainActor static let background = QuietAlertSheetPresenter()

    /// Ставит свежий тихий показчик на время теста, после — фоновый тихий.
    /// Звать из `setUp()` (главный поток XCTest).
    @discardableResult
    static func install(in testCase: XCTestCase) -> QuietAlertSheetPresenter {
        let quiet = MainActor.assumeIsolated {
            let quiet = QuietAlertSheetPresenter()
            AlertSheetPresentation.presenter = quiet
            return quiet
        }
        testCase.addTeardownBlock {
            MainActor.assumeIsolated { AlertSheetPresentation.presenter = background }
        }
        return quiet
    }

    /// Окно «на экране» для AppKit (клики, key-view loop), но невидимое владельцу:
    /// alpha 0, мышь насквозь, без `makeKeyAndOrderFront` и без активации приложения.
    @MainActor
    static func orderOnScreenInvisibly(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
    }
}
