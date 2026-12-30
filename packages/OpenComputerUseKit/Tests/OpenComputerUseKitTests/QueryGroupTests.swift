import Foundation
import XCTest
@testable import OpenComputerUseKit

final class QueryGroupTests: XCTestCase {
    func testValidateOneBoundedLookup() throws {
        let q = try NativeStepValidation.Query(["texts": ["Main", "Details"], "window_id": 2, "wait_ms": 800])
        XCTAssertTrue(q.compact)
        XCTAssertEqual(q.waitMs, 800)
        XCTAssertFalse(try NativeStepValidation.Query(["role":"button"]).compact)
        let bad: [[String: Any]] = [
            ["texts": []], ["texts": ["      "]], ["texts": ["one", "ONE"]], ["text": "x", "texts": ["y"]],
            ["texts": ["x", 1]], ["texts": (1...9).map(String.init)], ["texts": [String(repeating: "a", count: 257)]],
            ["texts": "wrong"], ["text":"x", "wait_ms": true], ["text":"x", "wait_ms": 1],
            ["text":"x", "wait_ms": 10_001, "window_id": 7], ["text":"x", "compact":"true"]
        ]
        for args in bad { XCTAssertThrowsError(try NativeStepValidation.Query(args)) }
    }

    func testGroupedMatchRetainsEveryHitAndCompleteness() {
        let base = TargetedAX.Criteria(text: nil, exact: false, role: "button", limit: 10, maxNodes: 100)
        let filters = QueryGroup.criteria(base, terms: ["search", "panel", "result"])
        let hits = QueryGroup.hits(filters, role: "AXButton", title: "Search panel", description: nil, value: nil, identifier: nil)
        XCTAssertEqual(hits, [1,2])
        XCTAssertTrue(QueryGroup.hits(filters, role: "AXStaticText", title: "Search", description: nil,
                                      value: nil, identifier: nil).isEmpty)
        let input: [String: Any] = ["window_id": 9, "truncated": true, "stop_reason":"limit", "visited_nodes": 39,
            "matches":[["index": 8, "title":"Search panel", "bounds": ["x": 1], "actions": ["press"], "hits":hits]]]
        let short = QueryGroup.projected(input, compact: true)
        XCTAssertEqual(short["window_id"] as? Int, 9)
        XCTAssertEqual(short["truncated"] as? Bool, true)
        XCTAssertEqual(short["stop_reason"] as? String, "limit")
        let row = (short["matches"] as? [[String:Any]])?.first
        XCTAssertEqual(row?["index"] as? Int, 8)
        XCTAssertEqual(row?["hits"] as? [Int], [1,2])
        XCTAssertNil(row?["bounds"])
        XCTAssertNil(row?["actions"])
        XCTAssertFalse(QueryGroup.satisfied(short, count: 3))
    }

    func testLongTextOnlyInvalidatesARelevantLookup() {
        let fields = [String(repeating:"x", count:1001)]
        var filter = TargetedAX.Criteria(text:"Ready", exact:true, role:"button", limit:3, maxNodes:90)
        XCTAssertFalse(QueryGroup.incompleteText(role:"AXTextArea", filter:filter, matched:false, fields:fields))
        XCTAssertFalse(QueryGroup.incompleteText(role:"AXButton", filter:filter, matched:false, fields:fields))
        XCTAssertTrue(QueryGroup.incompleteText(role:"AXButton", filter:filter, matched:true, fields:fields))
        filter.exact = false
        XCTAssertTrue(QueryGroup.incompleteText(role:"AXButton", filter:filter, matched:false, fields:fields))
        XCTAssertFalse(QueryGroup.incompleteText(role:"AXTextArea", filter:filter, matched:false, fields:fields))
    }

    func testWaitDoesNotCombineObservationsOrAcceptLateEvidence() throws {
        var clock = 1.0
        var count = 0
        func result(_ hits: [Int], window: Int = 2, cut: Bool = false) -> [String: Any] {
            ["window_id": window, "truncated": cut, "matches": [["hits":hits]]]
        }
        func run(_ observe: () -> [String: Any]) throws -> [String: Any] {
            try QueryGroup.wait(for: 2, deadline: 2, window: 2, now: { clock }, cancelled: { false },
                                observe: observe, pause: { clock += $0 })
        }
        let final = try run {
            count += 1
            return result(count == 1 ? [1] : count == 2 ? [2] : [1,2])
        }
        XCTAssertEqual(count, 3)
        XCTAssertEqual(final["wait"] as? String, "matched")
        XCTAssertThrowsError(try run { result([1,2], window:3) })
        XCTAssertThrowsError(try run { result([1], cut:true) })
        XCTAssertThrowsError(try run { result([1,2], cut:true) })
        XCTAssertThrowsError(try run { clock = 2.5; return result([1,2]) })
        XCTAssertThrowsError(try QueryGroup.wait(for: nil, deadline: 3, window: 2, now: { 1 }, cancelled: { true },
            observe: { XCTFail("read after cancel"); return [:] }, pause: { _ in XCTFail("paused") }))
    }

    func testSensitiveEvidenceIsNotRankedOrReturned() throws {
        let secret = "fixture-canary-83"
        let decision: [String:Any] = ["role": "read", "state": ["form": [["access_token": secret]]],
            "question": ["type": "choice", "instructions": "Inspect.",
                         "criteria": ["view": "Read", "stop": "Pause"]]]
        let answer = try LocalDecisionTool.run(arguments:decision, baseURL:URL(string:"http://127.0.0.1:8765")) {
            _, _, _ in XCTFail("sent to scorer"); return nil
        }
        XCTAssertEqual(answer.deliveryState, .notSent)
        let row = PrivateEvidence.queryRow(["index": 5, "role": "AXTextField", "title": "API key", "value":secret])
        XCTAssertEqual(row["index"] as? Int, 5)
        XCTAssertEqual(row["redacted"] as? Bool, true)
        XCTAssertNil(row["value"])
        let raw = "+ 4 text field Access token = " + secret + "\n5 button Ready"
        let projected = PrivateEvidence.presented(.text(raw)).textContent
        XCTAssertFalse(projected.contains(secret))
        XCTAssertTrue(projected.contains("5 button Ready"))
        let wire = ToolCallResult.text(raw).asDictionary
        let encoded = try JSONSerialization.data(withJSONObject: wire)
        XCTAssertFalse(String(decoding:encoded, as:UTF8.self).contains(secret))
        XCTAssertFalse(PrivateEvidence.imageOnlyAllowed(Data([0,1,2])))
        XCTAssertTrue(PrivateEvidence.requiresMask("4111 1111 1111 1111"))
        XCTAssertFalse(PrivateEvidence.requiresMask("Invoice 1234, public notes"))
    }
}
