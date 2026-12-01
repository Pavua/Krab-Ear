import XCTest
@testable import KrabEarAgent

final class ErrorActionOutcomeTests: XCTestCase {
    func test_executed_with_side_effect() {
        XCTAssertEqual(
            ErrorActionOutcome.parse(["result": ["executed": true, "side_effect": "swift_focus_hf_token"]]),
            .executed(sideEffect: "swift_focus_hf_token")
        )
    }

    func test_executed_without_side_effect() {
        XCTAssertEqual(ErrorActionOutcome.parse(["result": ["executed": true]]), .executed(sideEffect: nil))
    }

    func test_refused_with_reason() {
        XCTAssertEqual(
            ErrorActionOutcome.parse(["result": ["executed": false, "reason": "Модель занята"]]),
            .refused(reason: "Модель занята")
        )
    }

    func test_refused_without_string_reason() {
        let results: [[String: Any]] = [
            ["executed": false], ["executed": false, "reason": NSNull()], ["executed": false, "reason": 42],
        ]
        for result in results {
            XCTAssertEqual(ErrorActionOutcome.parse(["result": result]), .refused(reason: nil))
        }
    }

    func test_malformed_responses() {
        let responses: [[String: Any]] = [
            [:], ["result": "ok"], ["result": NSNull()], ["result": [String: Any]()],
            ["result": ["executed": 1]], ["result": ["executed": 0]],
            ["result": ["executed": "true"]], ["result": ["executed": NSNull()]],
        ]
        for response in responses {
            XCTAssertEqual(ErrorActionOutcome.parse(response), .malformed)
        }
    }

    func test_json_booleans_are_distinct_from_numbers() throws {
        let cases: [(String, ErrorActionOutcome)] = [
            ("true", .executed(sideEffect: nil)), ("false", .refused(reason: nil)),
            ("1", .malformed), ("0", .malformed),
        ]
        for (literal, expected) in cases {
            let data = Data("{\"result\":{\"executed\":\(literal)}}".utf8)
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(ErrorActionOutcome.parse(response), expected)
        }
    }
}
