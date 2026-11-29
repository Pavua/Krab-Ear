/*
 Экран для тостов и оверлеев.

 `NSScreen.main` — экран с ключевым окном, а не тот, на который смотрит владелец: при двух
 мониторах тост ошибки или статус разговора появлялись на соседнем экране, пока взгляд и курсор
 были на другом. Единое правило: экран под курсором → главный → первый.
*/

import AppKit

enum OverlayScreen {
    /// Индекс рамки, содержащей курсор. Чистая функция: граница между экранами принадлежит
    /// правому/верхнему (как у `NSRect.contains`), экраны не пересекаются.
    static func index(containing cursor: NSPoint, in frames: [NSRect]) -> Int? {
        frames.firstIndex { $0.contains(cursor) }
    }

    /// Экран, на котором показывать тост или оверлей сейчас.
    @MainActor
    static func current(
        cursor: NSPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens,
        main: NSScreen? = NSScreen.main
    ) -> NSScreen? {
        if let index = index(containing: cursor, in: screens.map(\.frame)) { return screens[index] }
        return main ?? screens.first
    }
}
