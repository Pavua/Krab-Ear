import XCTest

/// Гейт тихих тестов: прогон не должен выводить окна перед владельцем.
/// Сканирует исходники `Tests/KrabEarAgentTests` без комментариев и строковых
/// литералов (тесты-контракты законно ищут эти имена в строках).
final class QuietTestUIGateTests: XCTestCase {

    /// Где разрешён прямой показ окна: хелпер и окно за экраном (-10000) без key/активации.
    private static let windowCallAllowlist: Set<String> = [
        "QuietTestUI.swift",
        "GlobalStatusBarLifecycleWiringTests.swift",
    ]

    private static let windowCallPattern =
        #"\.(makeKeyAndOrderFront|showWindow|orderFront|orderFrontRegardless)\(|\bNSApp\.activate\b|NSApplication\.shared\.activate\b|\.activate\(ignoringOtherApps"#

    private func testSources() throws -> [(name: String, code: String)] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        XCTAssertGreaterThan(names.count, 50, "гейт не нашёл тестов — пустой список читается как успех")
        return try names.map { name in
            let raw = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            return (name, Self.stripCommentsAndStrings(raw))
        }
    }

    func test_noDirectWindowShowing_outsideQuietHelper() throws {
        let regex = try NSRegularExpression(pattern: Self.windowCallPattern)
        var offenders: [String] = []
        for (name, code) in try testSources() where !Self.windowCallAllowlist.contains(name) {
            let range = NSRange(code.startIndex..., in: code)
            for match in regex.matches(in: code, range: range) {
                let line = code[..<code.index(code.startIndex, offsetBy: match.range.location)]
                    .reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                offenders.append("\(name):\(line) \((code as NSString).substring(with: match.range))")
            }
        }
        XCTAssertEqual(offenders, [], "окно показывается мимо QuietTestUI: \(offenders)")
    }

    func test_panelControllerTests_installQuietSheetPresenter() throws {
        var offenders: [String] = []
        for (name, code) in try testSources()
        where code.contains("HistoryPanelController(") && !code.contains("QuietTestUI.install(in: self)") {
            offenders.append(name)
        }
        XCTAssertEqual(offenders, [], "тест строит панель без QuietTestUI.install(in: self) в setUp: \(offenders)")
    }

    func test_stripper_dropsCommentsAndStrings_keepsCode() {
        let src = """
        a.orderFront(nil) // window.makeKeyAndOrderFront(nil)
        /* NSApp.activate( */ let s = "x.showWindow(nil)"
        let r = #"y.orderFrontRegardless()"#
        let m = \"\"\"
        z.makeKeyAndOrderFront(nil)
        \"\"\"
        b()
        """
        let out = Self.stripCommentsAndStrings(src)
        XCTAssertTrue(out.contains("a.orderFront(nil)"))
        XCTAssertTrue(out.contains("b()"))
        for gone in ["makeKeyAndOrderFront", "NSApp.activate", "showWindow", "orderFrontRegardless"] {
            XCTAssertFalse(out.contains(gone), gone)
        }
        XCTAssertEqual(out.filter { $0 == "\n" }.count, src.filter { $0 == "\n" }.count, "номера строк сохраняются")
    }

    /// Убирает комментарии и строковые литералы (обычные, многострочные, raw `#"…"#`),
    /// сохраняя переводы строк для номеров. Интерполяцию внутри строк не разбирает —
    /// вызов показа окна внутри `\(…)` гейт не увидит (и там его не бывает).
    static func stripCommentsAndStrings(_ src: String) -> String {
        let c = Array(src)
        var out = ""
        var i = 0
        func at(_ k: Int) -> Character? { k < c.count ? c[k] : nil }
        while i < c.count {
            if c[i] == "/", at(i + 1) == "/" {
                while i < c.count, c[i] != "\n" { i += 1 }
            } else if c[i] == "/", at(i + 1) == "*" {
                i += 2
                while i < c.count, !(c[i] == "*" && at(i + 1) == "/") { if c[i] == "\n" { out.append("\n") }; i += 1 }
                i += 2
            } else if c[i] == "#" || c[i] == "\"" {
                var hashes = 0
                var j = i
                while at(j) == "#" { hashes += 1; j += 1 }
                guard at(j) == "\"" else { out.append(c[i]); i += 1; continue }
                let triple = at(j + 1) == "\"" && at(j + 2) == "\""
                let quotes = triple ? 3 : 1
                j += quotes
                out.append("\"\"")
                while j < c.count {
                    if hashes == 0, c[j] == "\\" { j += 2; continue }
                    if c[j] == "\"", (0..<quotes).allSatisfy({ at(j + $0) == "\"" }),
                       (0..<hashes).allSatisfy({ at(j + quotes + $0) == "#" }) {
                        j += quotes + hashes
                        break
                    }
                    if c[j] == "\n" { out.append("\n") }
                    j += 1
                }
                i = j
            } else {
                out.append(c[i])
                i += 1
            }
        }
        return out
    }
}
