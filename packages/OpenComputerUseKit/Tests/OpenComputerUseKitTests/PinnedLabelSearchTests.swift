import XCTest
@testable import OpenComputerUseKit

/// 26 Dec 2026: the most common failed click with a window_id searched the view from before the last step.
final class PinnedLabelSearchTests: XCTestCase {
    private func search(_ states: [[String]], label: String) throws -> (hit: String?, reads: Int, pauses: Int) {
        var reads = 0
        var pauses = 0
        let outcome = try PinnedLabelSearch.run(
            observed: states[0],
            find: { state -> String? in state.first { $0 == label } },
            reread: {
                reads += 1
                return reads < states.count ? states[reads] : nil
            },
            changed: { $0 != $1 },
            pause: { _ in pauses += 1 })
        return (outcome.hit, reads, pauses)
    }

    func testAMissReadsTheSameWindowAgain() throws {
        let result = try search([["Home"], ["Dictations"]], label: "Dictations")
        XCTAssertEqual(result.hit, "Dictations")
        XCTAssertEqual(result.reads, 1)
        XCTAssertEqual(result.pauses, 0)
    }

    func testAViewThatIsStillChangingGetsOneMoreLook() throws {
        let result = try search([["Home"], ["Loading"], ["Dictations"]], label: "Dictations")
        XCTAssertEqual(result.hit, "Dictations")
        XCTAssertEqual(result.reads, 2)
        XCTAssertEqual(result.pauses, 1)
    }

    func testAHitCostsNoExtraRead() throws {
        XCTAssertEqual(try search([["Save"], ["Other"]], label: "Save").reads, 0)
    }

    func testAnUnchangedViewIsReadOnceAndStaysAMiss() throws {
        let result = try search([["Home"], ["Home"], ["Dictations"]], label: "Dictations")
        XCTAssertNil(result.hit)
        XCTAssertEqual(result.reads, 1)
    }

    func testAnUnreadableWindowKeepsTheFirstAnswer() throws {
        XCTAssertNil(try search([["Home"]], label: "Dictations").hit)
        XCTAssertThrowsError(try PinnedLabelSearch.run(
            observed: 1, find: { _ -> Int? in throw ComputerUseError.ambiguousTarget("two") },
            reread: { nil }, changed: { $0 != $1 }, pause: { _ in }))
    }

    func testAnAmbiguityInTheOldViewIsCheckedAgainstTheNewOne() throws {
        let outcome = try PinnedLabelSearch.run(
            observed: 1,
            find: { state -> Int? in
                if state == 1 { throw ComputerUseError.ambiguousTarget("two") }
                return state
            },
            reread: { 2 }, changed: { $0 != $1 }, pause: { _ in })
        XCTAssertEqual(outcome.hit, 2)
    }

    // MARK: - Batch waits

    func testATextWaitNamedWaitForIsTheNativeWait() throws {
        let steps = try BatchTool.parseSteps([
            ["tool": "set_value", "label": "Search", "value": "a"],
            ["tool": "wait_for", "text": "voice mode", "timeout_ms": 5000],
        ], defaultApp: "TextEdit")
        XCTAssertEqual(steps.map(\.tool), ["set_value", BatchTool.waitName])
        XCTAssertNoThrow(try ComputerUseToolDispatcher.preflightBatchTargets(
            BatchTool.binding(steps, to: 42, app: "TextEdit")))
    }

    func testABrowserTextWaitStaysInTheTab() throws {
        try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_BROWSER": "1", "OPEN_COMPUTER_USE_OBU_BIN": "/usr/bin/true"]) {
            func tool(_ step: [String: Any], _ app: String?) throws -> String? {
                try BatchTool.parseSteps([step], defaultApp: app).first?.tool
            }
            XCTAssertEqual(try tool(["tool": "wait_for", "text": "Done"], "Google Chrome"), "browser")
            XCTAssertEqual(try tool(["tool": "wait_for", "text": "Done"], nil), "browser")
            XCTAssertEqual(try tool(["tool": "wait_for", "web": true, "text": "Done"], "TextEdit"), "browser")
            // The app is named, so a tab is the wrong place to look.
            XCTAssertEqual(try tool(["tool": "wait_for", "text": "Done"], "TextEdit"), BatchTool.waitName)
        }
    }

    func testAPlainTimedPauseIsNotAFailureOnAnAnimatedScreen() throws {
        let pause = try BatchTool.parseSteps([["tool": "wait", "ms": 1500]], defaultApp: "TextEdit")
        XCTAssertTrue(try BatchEffects.Wait(arguments: pause[0].arguments).isPause)
        XCTAssertTrue(try BatchEffects.Wait(arguments: BatchTool.parseSteps(
            [["tool": "wait", "seconds": 1]], defaultApp: "TextEdit")[0].arguments).isPause)
        // Asking for a settled screen, or for something to appear, still means it.
        for strict in [["tool": "wait", "settle": true, "timeout_ms": 900], ["tool": "wait", "text": "Done", "ms": 900], ["tool": "wait"]] {
            XCTAssertFalse(try BatchEffects.Wait(arguments: BatchTool.parseSteps([strict], defaultApp: "TextEdit")[0].arguments).isPause)
        }
    }

    // MARK: - What a refused call says

    func testAMissingInputIsNamed() {
        XCTAssertThrowsError(try NativeStepValidation.validate("scroll", arguments: ["app": "A", "x": 7, "y": 4, "direction": "down"])) {
            let text = ($0 as? LocalizedError)?.errorDescription ?? ""
            XCTAssertTrue(text.contains("element_index") || text.contains("label"), text)
        }
    }

    func testAFailedReadNeverSaysItMayHaveActed() {
        let error = ComputerUseError.stateUnavailable("window_id 7 is not a current window of A.")
        for tool in ["get_app_state", "query", "list_apps"] {
            let reply = ToolCallResult.failureReply(error, tool: tool)
            XCTAssertEqual(reply.deliveryState, .notSent)
            XCTAssertFalse(reply.primaryText?.contains("may have acted") == true)
            XCTAssertEqual(reply.failureCode, ToolCallResult.failure(error).failureCode)
        }
        XCTAssertEqual(ToolCallResult.failureReply(error, tool: "click").deliveryState, .outcomeUnknown)
        // Moving a window onto the agent display is not a plain read.
        XCTAssertEqual(ToolCallResult.failureReply(error, tool: "get_app_state", movesWindow: true).deliveryState, .outcomeUnknown)
    }
}
