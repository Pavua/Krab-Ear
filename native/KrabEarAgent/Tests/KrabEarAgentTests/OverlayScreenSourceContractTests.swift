/*
 Контракт выбора экрана для тостов и оверлеев (PR 8): экран под курсором, а не NSScreen.main.
 Чистая функция на рамках: окна и экраны владельца не задействуются.
*/

import AppKit
import XCTest

@testable import KrabEarAgent

final class OverlayScreenSourceContractTests: XCTestCase {
    private let left = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private let right = NSRect(x: 1440, y: -90, width: 1920, height: 1080)

    func test_cursorOnSecondScreen_picksSecond() {
        XCTAssertEqual(OverlayScreen.index(containing: NSPoint(x: 2000, y: 300), in: [left, right]), 1)
    }

    func test_cursorOnFirstScreen_picksFirst() {
        XCTAssertEqual(OverlayScreen.index(containing: NSPoint(x: 100, y: 100), in: [left, right]), 0)
    }

    func test_sharedBorder_belongsToRightScreen() {
        XCTAssertEqual(OverlayScreen.index(containing: NSPoint(x: 1440, y: 300), in: [left, right]), 1)
    }

    func test_cursorOutsideAllScreens_isNil_soCallerFallsBack() {
        XCTAssertNil(OverlayScreen.index(containing: NSPoint(x: -500, y: 5000), in: [left, right]))
        XCTAssertNil(OverlayScreen.index(containing: NSPoint(x: 10, y: 10), in: []))
    }
}
