import Foundation
import XCTest
@testable import OpenComputerUseKit

final class CompletionContractTests: XCTestCase {
    func testNeverDropsABadPredicateFromAnOtherwiseValidCheck() {
        let invalid: [[String: Any]] = [
            ["text": "Ready", "appeared": ""], ["text": "Ready", "file_exists": 42],
            ["text": "Ready", "field": false, "equals": "x"], ["text": "Ready", "file_changed": "  "],
            ["text": "Ready", "equals": "yes"], ["text": "Ready", "appeard": "Filed"],
            ["text": "Ready", "field": "Name", "equals": ["bad"]], ["text": "Ready", "gone": NSNull()],
            ["text": "Ready", "contains": "Wrong"], ["text": "Ready", "field": "X", "is": 1, "equals": "2"]
        ]
        for item in invalid {
            XCTAssertThrowsError(try DoneCheck.parse([item])) { error in
                XCTAssertEqual(ToolCallResult.delivery(of: error), .notSent)
            }
        }
        XCTAssertThrowsError(try DoneCheck.parse(Array(repeating: ["text": "OK", "gone": "Busy"], count: 5)))
    }

    func testExactEmptyAndWhitespaceReplacementsAndEquivalentAliasesAreValid() throws {
        for value in ["", " ", "0", "é"] {
            XCTAssertEqual(try DoneCheck.parse(["field": "Notes", "equals": value]), [.field(label: "Notes", equals: value)])
        }
        XCTAssertEqual(try DoneCheck.parse(["text": "Ready", "contains": "Ready"]), [.text("Ready")])
    }

    func testFastReceiptKeepsVerifiedFieldTransitionsOnlyOnTheOriginalTarget() throws {
        let context = BatchCompletion.Target.native(pid: 8, launch: Date(timeIntervalSince1970: 42), window: 14)
        let other = BatchCompletion.Target.native(pid: 8, launch: Date(timeIntervalSince1970: 42), window: 15)
        let check = DoneCheck.Condition.field(label: "Note", equals: "After")
        func probe(_ old: String, _ target: BatchCompletion.Target) -> DoneCheck.Result? {
            let before = BatchCompletion.Observation(target: context, screen: nil, canProveAbsence: true,
                                                     observedFields: [.init(label: "Note", value: old)])
            let history = BatchCompletion(conditions: [check], startedAt: Date(), before: before)
            return DoneCheck.directCompletion([check], baseline: history, target: target, fieldValue: { _ in "After" })
        }
        XCTAssertEqual(probe("Before", context), .verified(met: [check.summary]))
        XCTAssertEqual(probe("After", context), .weak(met: [check.summary]))
        XCTAssertNil(probe("Before", other))
    }

    func testFastReceiptVerifiesChangedFileWithoutAWindowOrExtraAppRead() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let check = DoneCheck.Condition.fileExists(path.path)
        let baseline = BatchCompletion(conditions: [check], startedAt: Date())
        try Data("exported".utf8).write(to: path)
        XCTAssertEqual(DoneCheck.directCompletion([check], baseline: baseline, fieldValue: { _ in XCTFail(); return nil }),
                       .verified(met: [check.summary]))
    }
}
