import Foundation
import XCTest
@testable import OpenComputerUseKit

final class WorkflowAdmissionTests: XCTestCase {
    let absent = "org.example.GodspeedNeverRunningTest"
    private func inspect(_ plan: [String: Any]) -> ToolCallResult {
        ComputerUseToolDispatcher().callToolAsResult(name: "batch", arguments: ["inspect_plan": plan])
    }

    func testInspectUsesTheRealPlannerButCannotDispatchOrEchoValues() throws {
        let marker = "do not echo this synthetic text"
        let plan: [String: Any] = [
            "app": absent, "pin_window": true, "strict_background": true, "compact": true,
            "steps": [["tool": "set_value", "label": "Draft", "value": marker],
                      ["tool": "wait_for", "label": "Confirm", "condition": "enabled"],
                      ["tool": "click", "label": "Confirm"]],
            "done_when": [["control": "Week", "state": "checked"]]
        ]
        let result = inspect(plan)
        XCTAssertFalse(result.isError, result.textContent)
        XCTAssertTrue(result.textContent.contains("3 steps"))
        XCTAssertFalse(result.textContent.contains(marker))
        XCTAssertEqual(result.deliveryState, .notSent)
        XCTAssertNil(result.batchReceipt)
        let meta = try XCTUnwrap(result.asDictionary["_meta"] as? [String: Any])
        let description = try XCTUnwrap(meta["godspeed/plan"] as? [String: Any])
        XCTAssertEqual(description["total_steps"] as? Int, 3)
        XCTAssertEqual(description["write_steps"] as? [Int], [1, 3])
        XCTAssertEqual(description["checks"] as? Int, 1)
    }

    func testBadLastStepStopsBeforeEvenTryingToResolveOrLaunchTheFirstApp() {
        let steps: [[String: Any]] = [
            ["tool": "click", "label": "Prepare"],
            ["tool": "scroll", "label": "Records", "direction": "sideways"]
        ]
        for result in [inspect(["app": absent, "steps": steps]), ComputerUseToolDispatcher().callToolAsResult(
            name: "batch", arguments: ["app": absent, "steps": steps, "pin_window": true, "strict_background": true])] {
            XCTAssertTrue(result.isError)
            XCTAssertTrue(result.textContent.lowercased().contains("step 2"), result.textContent)
            XCTAssertFalse(result.textContent.contains("appNotFound"))
            XCTAssertEqual(result.deliveryState, .notSent)
        }
    }

    func testInvalidMixedModesNeverDispatch() {
        for extra in [["steps": [["tool": "list_apps"]]] as [String: Any], ["resume": "token"], ["inspect_resume": "token"]] {
            var args = extra
            args["inspect_plan"] = ["steps": [["tool": "list_apps"]]]
            let result = ComputerUseToolDispatcher().callToolAsResult(name: "batch", arguments: args)
            XCTAssertTrue(result.isError)
            XCTAssertEqual(result.deliveryState, .notSent)
        }
    }

    func testPinChecksRejectMissingAndMalformedInputs() {
        let malformed: [[String: Any]] = [
            ["tool": "click", "label": "OK", "click_count": 0],
            ["tool": "wait_for", "label": "OK", "condition": "value_equals"],
            ["tool": "scroll", "direction": "down", "label": "Items", "unit": "pages", "step_size": 0],
            ["tool": "set_value", "label": "A"]
        ]
        for step in malformed {
            let result = inspect(["app": absent, "steps": [step], "pin_window": true])
            XCTAssertTrue(result.isError)
            XCTAssertEqual(result.deliveryState, .notSent)
        }
    }
}

extension WorkflowAdmissionTests {
    private func assertInvalidSecondStep(_ step: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        let first = ["tool": "set_value", "label": "Draft", "value": "private-first-value"]
        let result = inspect(["app": absent, "steps": [first, step]])
        XCTAssertTrue(result.isError, result.textContent, file: file, line: line)
        XCTAssertEqual(result.deliveryState, .notSent, file: file, line: line)
        XCTAssertTrue(result.textContent.lowercased().contains("step 2"), result.textContent, file: file, line: line)
        XCTAssertFalse(result.textContent.contains("private-"), result.textContent, file: file, line: line)
        XCTAssertNil(result.inspectedPlan, file: file, line: line)
    }

    func testInspectionChecksAllReadOptionsBeforeAnEarlierWrite() {
        let invalid: [[String: Any]] = [
            ["tool": "query", "q": "Match", "limit": 0],
            ["tool": "query", "role": "AXButton", "max_nodes": -1],
            ["tool": "query", "role": "AXButton", "exact": "private-invalid-flag"],
            ["tool": "query", "text": String(repeating: "x", count: 1001)],
            ["tool": "get_app_state", "settle_ms": -1],
            ["tool": "get_app_state", "text_limit": 0],
            ["tool": "get_app_state", "max_tree_depth": 0],
            ["tool": "get_app_state", "max_tree_nodes": false],
            ["tool": "get_app_state", "include_screenshot": false, "include_ax": false],
            ["tool": "get_app_state", "include_refs": true, "include_ax": false, "screenshot": true],
            ["tool": "get_app_state", "include_menu_bar": "private-invalid-flag"],
            ["tool": "get_app_state", "visual_region": [0.0, 0.0, 0.5, 0.5]],
            ["tool": "get_app_state", "visual_queries": ["private-description"], "window_id": 88],
            ["tool": "get_app_state", "window_placement": "private-placement"],
            ["tool": "get_app_state", "window_id": 88, "window_placement": "restore"],
        ]
        for step in invalid { assertInvalidSecondStep(step) }
    }

    func testInspectionPreservesNormalAliasesAndSupportedValues() {
        let steps: [[String: Any]] = [
            ["tool":"get_app_state", "ax":"yes", "screenshot":"no", "text_limit":"max", "settle_ms":"0"],
            ["tool":"query", "q":"Submit", "max_nodes":"120", "exact":"true"],
            ["tool":"click", "text":"Submit", "method":"accessibility", "clicks":"1"],
            ["tool":"scroll", "label":"List", "dir":"down", "amount":"1"],
        ]
        let result = inspect(["app": absent, "steps": steps])
        XCTAssertFalse(result.isError, result.textContent)
        XCTAssertEqual(result.inspectedPlan?.count, 4)
    }
}

extension WorkflowAdmissionTests {
    func testInspectionChecksClickRoutesAndSiblingOptionsWithoutEchoingThePayload() {
        let invalid: [[String: Any]] = [
            ["tool":"click", "label":"Save", "anchor":"left", "method":"accessibility"],
            ["tool":"click", "label":"Save", "anchor":"center", "mouse_button":"right", "count":2],
            ["tool":"click", "label":"Save", "modifiers":["private-modifier"]],
            ["tool":"click", "label":"Save", "modifiers":true],
            ["tool":"click", "label":"Save", "mouse_button":"private-button"],
            ["tool":"click", "label":"Save", "click_method":["private-route"]],
            ["tool":"click", "label":"Save", "click_method":"sky_click", "click_count":4],
            ["tool":"click", "x":true, "y":1],
            ["tool":"click", "x":"private-pixel", "y":1],
            ["tool":"click", "x":1, "y":1, "click_method":"accessibility"],
            ["tool":"click", "x":1, "y":1, "visual_snapshot":"private-token"],
            ["tool":"hover", "label":"Save", "dwell_ms":2001],
            ["tool":"press_key", "key":"Return", "hold_ms":-1],
            ["tool":"type_text", "text":"private-text", "key_method":"private-method"],
            ["tool":"select_text", "label":"Document", "text":"private-text", "selection":"private-mode"],
            ["tool":"drag", "from_x":0, "from_y":0, "to_x":2, "to_y":4, "modifiers":["private-modifier"]],
            ["tool":"drag", "from_x":"private-pixel", "from_y":0, "to_x":2, "to_y":4],
            ["tool":"set_value", "label":"Draft", "value":"private-write", "strict_background":"false"]
        ]
        for step in invalid { assertInvalidSecondStep(step) }
    }

    func testExecutionRejectsBadSecondReadBeforeFirstWriteAndPreservesItsNumber() throws {
        for step: [String: Any] in [
            ["tool":"query", "text":"Draft", "limit":0],
            ["tool":"get_app_state", "settle_ms":-1],
            ["tool":"click", "label":"Draft", "anchor":"center", "click_method":"accessibility"]
        ] {
            let first = ["tool":"set_value", "label":"Draft", "value":"private-data"]
            let plan: [String: Any] = ["app": absent, "steps": [first, step], "window_id": 41]
            let result = ComputerUseToolDispatcher().callToolAsResult(name: "batch", arguments: plan)
            XCTAssertTrue(result.isError)
            XCTAssertEqual(result.deliveryState, .notSent)
            let receipt = try XCTUnwrap(result.batchReceipt)
            XCTAssertEqual(receipt.number(at: 0), 2)
            XCTAssertEqual(receipt.steps.map(\.deliveryState), [.notSent])
            XCTAssertFalse(result.textContent.contains("private-data"))
        }
    }
}
