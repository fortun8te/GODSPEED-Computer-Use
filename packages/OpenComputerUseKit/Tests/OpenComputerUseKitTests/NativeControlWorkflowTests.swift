import Foundation
import XCTest
@testable import OpenComputerUseKit

final class NativeControlWorkflowTests: XCTestCase {
    func testPinnedWorkflowAcceptsNamedStateWaitAndVerifiedScroll() throws {
        let steps = try BatchTool.parseSteps([
            ["tool": "click", "label": "Prepare"],
            ["tool": "wait_for", "label": "Confirm", "condition": "enabled", "timeout": 1],
            ["tool": "click", "label": "Confirm"],
            ["tool": "scroll", "label": "Records", "direction": "down", "unit": "pages", "until_visible": "Row 20"]
        ] as [[String: Any]], defaultApp: "Fixture")
        XCTAssertEqual(steps.map(\.tool), ["click", "wait_for", "click", "scroll"])
        XCTAssertNoThrow(try BatchTool.validateAutomaticPin(steps, app: "Fixture", background: true))
    }

    func testUnambiguousNumericValueWaitHasLiteralTextSemantics() throws {
        let target = try XCTUnwrap(ControlWait(["label": "Note", "condition": "value_equals", "equals": "001", "timeout": 1]))
        var now = 0.0, count = 0
        _ = try target.run(now: { now }, pause: { now += $0 }) { () -> ControlWait.Sample<Int> in
            count += 1
            return .value(2, count == 1 ? "1" : "001")
        }
        XCTAssertEqual(count, 2)
        XCTAssertThrowsError(try ControlWait(["label": "Note", "condition": "appears", "equals": "text"]))
        XCTAssertThrowsError(try ControlWait(["label": "Note", "condition": "value_equals"]))
    }

    func testAStateCheckSurvivesSerializationAndCannotBeSatisfiedByItsText() throws {
        for state in ["checked", "unchecked", "selected", "unselected", "enabled", "disabled"] {
            let item = try XCTUnwrap(DoneCheck.parse(["control": "Week", "state": state]).first)
            XCTAssertEqual(try DoneCheck.parse(item.arguments), [item])
            let evidence = DoneCheck.Evidence(screenText: "23 button Week (\(state))", pageURL: { nil })
            XCTAssertEqual(DoneCheck.check([item], evidence: evidence), .missing(unmet: [item.summary]))
        }
        XCTAssertThrowsError(try DoneCheck.parse(["control": "Week"]))
        XCTAssertThrowsError(try DoneCheck.parse(["control": "Week", "state": "maybe"]))
    }
    func testUnaffectedCheckboxNeverCountsAsFreshProofOrMatchesAnUnrelatedLabel() throws {
        let condition = try XCTUnwrap(DoneCheck.parse(["control":"Week","state":"checked"]).first)
        let target = BatchCompletion.Target.native(pid: 8, launch: Date(timeIntervalSince1970: 12), window: 4)
        func observation(_ checked: Bool?, id: String = "row", copies: Int = 1) -> BatchCompletion.Observation {
            let item = NativeControlState(label: "Week", role: "AXCheckBox", identifier: id,
                                          enabled: true, selected: nil, checked: checked)
            return .init(target: target, screen: nil, canProveAbsence: true, controls: Array(repeating: item, count: copies))
        }
        let history = BatchCompletion(conditions: [condition], startedAt: Date(), before: observation(false))
        let evidence = DoneCheck.Evidence(screenText: nil, pageURL: { nil })
        XCTAssertEqual(DoneCheck.check([condition], evidence: evidence, baseline: history, after: observation(true)),
                       .verified(met:[condition.summary]))
        XCTAssertEqual(DoneCheck.check([condition], evidence: evidence, baseline: history, after: observation(true,id:"other")),
                       .weak(met:[condition.summary]))
        for value in [observation(nil), observation(true, copies: 2), observation(false)] {
            XCTAssertEqual(DoneCheck.check([condition], evidence: evidence, baseline: history, after: value),
                           .missing(unmet:[condition.summary]))
        }
    }

    func testOnlyVerifiedAssignmentsCanOmitTheImplicitObservation() {
        let plan = [BatchTool.Step(tool: "set_value", arguments: ["label": "Name", "value": "A"])]
        var receipt = TrajectoryLog.BatchReceipt(totalSteps: 1)
        receipt.steps = [.init(deliveryState: .verified)]
        XCTAssertTrue(BatchTool.verifiedWritesOnly(plan, receipt: receipt))
        for state in [DeliveryState.notSent, .acknowledged, .outcomeUnknown] {
            receipt.steps = [.init(deliveryState: state)]
            XCTAssertFalse(BatchTool.verifiedWritesOnly(plan, receipt: receipt))
        }
        receipt.steps = [.init(deliveryState:.verified)]
        XCTAssertFalse(BatchTool.verifiedWritesOnly([.init(tool:"click",arguments:[:])], receipt:receipt))
        receipt.stop = .cancelled
        XCTAssertFalse(BatchTool.verifiedWritesOnly(plan, receipt: receipt))
    }
    func testMissingIdentifiersAreNotEvidenceThatTwoControlsAreTheSame() throws {
        let condition = try XCTUnwrap(DoneCheck.parse(["control":"Week","state":"checked"]).first)
        let target = BatchCompletion.Target.native(pid: 8, launch: Date(timeIntervalSince1970: 12), window: 4)
        func observation(_ checked: Bool) -> BatchCompletion.Observation {
            .init(target: target, screen: nil, canProveAbsence: true, controls:[
                .init(label:"Week",role:"AXCheckBox",identifier:nil,enabled:true,selected:nil,checked:checked)])
        }
        let history = BatchCompletion(conditions:[condition], startedAt:Date(), before:observation(false))
        XCTAssertFalse(history.confirmsTransition(condition, after: observation(true)))
    }
}
