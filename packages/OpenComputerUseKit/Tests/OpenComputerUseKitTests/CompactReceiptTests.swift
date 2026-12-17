import XCTest
@testable import OpenComputerUseKit

/// The receipt is what lets a host end its turn without asking the model again. `terminal` must be
/// true only for a verified or already satisfied result. scripts/godspeed-receipt.py checks the same
/// contract on the host side.
final class CompactReceiptTests: XCTestCase {
    private func receipt(_ result: ToolCallResult) -> [String: Any]? {
        (result.asDictionary["_meta"] as? [String: Any])?["godspeed/receipt"] as? [String: Any]
    }

    private func handoff(_ metrics: [String: Int], isError: Bool = false, delivery: DeliveryState) -> ToolCallResult {
        ToolCallResult(content: [.text("MARKER-9Q typed value")], isError: isError, deliveryState: delivery, handoffMetrics: metrics)
    }

    func testIncompleteBatchAndContradictoryHandoffCannotEndATurn() throws {
        var batch = TrajectoryLog.BatchReceipt(totalSteps: 2)
        batch.doneCheck = .verified
        batch.steps = [.init(failureCode: nil, observation: nil, deliveryState: .acknowledged)]
        func terminal() throws -> Bool {
            let result = ToolCallResult(content: [], isError: false, batchReceipt: batch, deliveryState: .verified)
            return try XCTUnwrap(receipt(result)?["terminal"] as? Bool)
        }
        XCTAssertFalse(try terminal())
        batch.steps.append(.init(failureCode: nil, observation: nil, deliveryState: .acknowledged))
        XCTAssertTrue(try terminal())
        let contradictory = ["already_satisfied": 1, "verified": 1, "rules": 1]
        for delivery in [DeliveryState.notSent, .verified] {
            let result = handoff(contradictory, delivery: delivery)
            XCTAssertEqual(receipt(result)?["terminal"] as? Bool, false)
        }
    }

    func testVerifiedHandoffIsTerminal() throws {
        let value = try XCTUnwrap(receipt(handoff(["rules": 2, "model": 1, "chooser": 1, "recipe": 0, "verified": 1], delivery: .verified)))
        XCTAssertEqual(Set(value.keys), ["v", "tool", "status", "terminal", "delivered", "steps", "check", "next", "summary"])
        XCTAssertEqual(value["v"] as? Int, 1)
        XCTAssertEqual(value["tool"] as? String, "handoff")
        XCTAssertEqual(value["status"] as? String, "verified")
        XCTAssertEqual(value["terminal"] as? Bool, true)
        XCTAssertEqual(value["delivered"] as? Bool, true)
        XCTAssertEqual(value["check"] as? String, "verified")
        XCTAssertEqual(value["next"] as? String, "none")
        XCTAssertEqual(value["steps"] as? [String: Int], ["total": 3, "completed": 3, "verified": 3])
    }

    func testAlreadySatisfiedSendsNothingAndIsTerminal() throws {
        let value = try XCTUnwrap(receipt(handoff(["rules": 0, "model": 0, "chooser": 0, "recipe": 0, "verified": 0, "already_satisfied": 1], delivery: .notSent)))
        XCTAssertEqual(value["status"] as? String, "already_satisfied")
        XCTAssertEqual(value["terminal"] as? Bool, true)
        XCTAssertEqual(value["delivered"] as? Bool, false)
        XCTAssertEqual(value["steps"] as? [String: Int], ["total": 0, "completed": 0, "verified": 0])
    }

    func testUnverifiedFailedAndUncertainResultsAreNeverTerminal() throws {
        let metrics = ["rules": 1, "model": 0, "chooser": 0, "recipe": 0, "verified": 0]
        let handedBack = try XCTUnwrap(receipt(handoff(metrics, delivery: .acknowledged)))
        XCTAssertEqual(handedBack["status"] as? String, "unverified")
        XCTAssertEqual(handedBack["terminal"] as? Bool, false)
        XCTAssertEqual(handedBack["next"] as? String, "decide")

        let failed = try XCTUnwrap(receipt(handoff(metrics, isError: true, delivery: .outcomeUnknown)))
        XCTAssertEqual(failed["status"] as? String, "failed")
        XCTAssertEqual(failed["terminal"] as? Bool, false)
        XCTAssertEqual(failed["next"] as? String, "inspect")

        // A verified count on an error, or without a verified delivery, proves nothing.
        let claimed = ["rules": 1, "model": 0, "chooser": 0, "recipe": 0, "verified": 1]
        XCTAssertEqual(try XCTUnwrap(receipt(handoff(claimed, isError: true, delivery: .verified)))["terminal"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(receipt(handoff(claimed, delivery: .acknowledged)))["terminal"] as? Bool, false)
    }

    func testSingleActionsCarryNoReceipt() {
        XCTAssertNil(receipt(ToolCallResult.text("ok", deliveryState: .verified)))
    }

    func testSummaryCarriesNoTaskText() throws {
        let value = try XCTUnwrap(receipt(handoff(["rules": 1, "model": 0, "chooser": 0, "recipe": 0, "verified": 1], delivery: .verified)))
        let summary = try XCTUnwrap(value["summary"] as? String)
        XCTAssertLessThanOrEqual(summary.count, 200)
        XCTAssertFalse(summary.contains("MARKER-9Q"), "the reply text must not leak into the receipt")
    }
}
