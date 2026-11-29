/*
 Гейт по исходникам: экран для оверлеев и панелей выбирает только OverlayScreen.current
 (экран под курсором → главный → первый). `NSScreen.main` вне OverlayScreen.swift — регресс:
 при двух мониторах окно уходит на экран с ключевым окном, а не туда, где курсор.
 Без окон: только чтение файлов.
*/

import Foundation
import XCTest

final class OverlayScreenAllSitesSourceContractTests: XCTestCase {
    private static var sourcesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    private static func stripComments(_ code: String) -> String {
        let block = code.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        return block.replacingOccurrences(of: #"//[^\n]*"#, with: "", options: .regularExpression)
    }

    func test_nsScreenMain_onlyInsideOverlayScreen() throws {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: Self.sourcesDir, includingPropertiesForKeys: nil))
        var files: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" { files.append(url) }
        // fail-closed: пустой список читается как успех
        XCTAssertGreaterThan(files.count, 50, "не найдены исходники в \(Self.sourcesDir.path)")
        let offenders = try files.filter { url in
            guard url.lastPathComponent != "OverlayScreen.swift" else { return false }
            return Self.stripComments(try String(contentsOf: url, encoding: .utf8)).contains("NSScreen.main")
        }.map(\.lastPathComponent).sorted()
        XCTAssertEqual(offenders, [], "NSScreen.main мимо OverlayScreen.current")
    }

    func test_quickEdit_clampsToCursorScreen() throws {
        let url = Self.sourcesDir.appendingPathComponent("KrabEarAgent/QuickEditOverlay.swift")
        let code = Self.stripComments(try String(contentsOf: url, encoding: .utf8))
        XCTAssertTrue(code.contains("OverlayScreen.current(cursor: mouseLocation)"),
                      "QuickEdit обязан зажимать позицию рамкой экрана под курсором")
    }
}
