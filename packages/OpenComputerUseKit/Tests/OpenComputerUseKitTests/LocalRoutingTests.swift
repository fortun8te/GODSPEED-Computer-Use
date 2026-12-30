import Foundation
import XCTest
@testable import OpenComputerUseKit

final class LocalRoutingTests: XCTestCase {
    let header = "App=Example (pid 111)\nWindow: Settings\nWindow ID: 12\n"
    let goal = "Switch to the Display tab"

    private func navigate(_ instruction: String, _ tree: String, final: String? = "Panel ready",
                          expectedActions: Int, role: String = "tab") -> HandoffTool.Outcome {
        let request = HandoffTool.Request(app: "Example", goal: instruction, doneWhen: [.text("Panel ready")],
                                          values: [], maxSteps: 3, timeBudget: 5)
        var actions = 0
        var state = header + tree
        let deps = HandoffTool.Dependencies(
            readState: { state },
            act: { choice, _ in
                actions += 1
                XCTAssertEqual(choice.arguments["element_index"] as? String, "8")
                XCTAssertEqual(choice.targetRole, role)
                if let final { state += "\n10 static text " + final }
                return .init(ok: true, message: "", delivery: .acknowledged, observedState: state)
            },
            choose: { _, _, _, _, _ in XCTFail("Unexpected chooser"); return nil },
            check: { HandoffTool.check(request.doneWhen, screen: $0) },
            replay: { _ in XCTFail("Unexpected saved recipe"); return nil },
            now: { 0 }, settleState: { $0 })
        let result = HandoffTool.run(request, deps)
        XCTAssertEqual(actions, expectedActions)
        XCTAssertEqual(result.chooserCalls, 0)
        XCTAssertEqual(result.modelActions, 0)
        XCTAssertEqual(result.ruleActions, expectedActions)
        return result
    }

    func testNamedTabInEnglishAndDutch() {
        for phrase in [goal, "Go to Display tab", "Open the Display tab",
                       "Switch to tab Display", "Ga naar tabblad Display", "Open het tabblad Display"] {
            let result = navigate(phrase, "8 tab (w:bool) Display = off\n9 button Display", expectedActions: 1)
            XCTAssertEqual(result.kind, .done)
            XCTAssertEqual(result.deliveryState, .verified)
        }
    }

    func testNoGuessingOrBlindRetry() {
        for tree in ["8 tab Display = on", "8 tab Display", "8 tab (disabled) Display = off",
                     "8 button Display", "8 tab Displays = off", "8 tab Display = off\n9 tab Display = off",
                     "8 tab Display = off\n[Accessibility tree truncated: controls omitted]"] {
            XCTAssertEqual(navigate(goal, tree, expectedActions: 0).kind, .escalate)
        }
        XCTAssertEqual(navigate("Open the Delete tab", "8 tab Delete = off", expectedActions: 0).kind, .escalate)
        XCTAssertEqual(navigate(goal, "8 tab Display = off", final: nil, expectedActions: 1).kind, .escalate)
        XCTAssertNil(HandoffTool.tabIntent("Don't open the Display tab"))
        XCTAssertNil(HandoffTool.tabIntent("Show me all displays"))
    }

    func testOtherControlRolesUseExactLabelsAndFreshEvidence() {
        for (verb, role, label) in [
            ("Click", "button", "Show Sidebar"),
            ("Press", "menu item", "Zoom In"),
            ("Select", "radio button", "Compact"),
            ("Click", "disclosure triangle", "Advanced"),
            ("Tap", "link", "Documentation")
        ] {
            let goal = verb + " " + label
            let tree = "7 button Other\n8 " + role + " " + label
            let result = navigate(goal, tree, expectedActions: 1, role: role)
            XCTAssertEqual(result.kind, .done, goal)
            XCTAssertEqual(result.deliveryState, .verified, goal)
            for unsafe in [tree + "\n9 button " + label, "8 " + role + " (disabled) " + label,
                           "8 " + role + " " + label + " Preview"] {
                XCTAssertEqual(navigate(goal, unsafe, expectedActions: 0, role: role).kind, .escalate, goal)
            }
        }
    }

    func testNaturalRequestsWithoutAGroundedRouteDoNotGuess() {
        for (instruction, tree) in [
            ("Show the sidebar", "8 button Show Sidebar"),
            ("Expand Advanced", "8 disclosure triangle Advanced"),
            ("Turn on sound", "8 checkbox Sound = off"),
            ("Turn off sound", "8 checkbox Sound = off"),
            ("Zoom in", "8 menu item Zoom In"),
            ("Scroll down", "8 scroll area Results"),
            ("Open documentation", "8 link Documentation")
        ] {
            let request = HandoffTool.Request(app: "Example", goal: instruction,
                doneWhen: [.text("Panel ready")], values: [], maxSteps: 3, timeBudget: 5)
            let state = header + tree
            let deps = HandoffTool.Dependencies(
                readState: { state },
                act: { _, _ in XCTFail("Unverified input: " + instruction); return .init(ok: false, message: "") },
                choose: { _, _, _, _, _ in XCTFail("Unexpected chooser"); return nil },
                check: { HandoffTool.check(request.doneWhen, screen: $0) },
                replay: { _ in nil }, now: { 0 }, allowsModelChoices: false)
            let outcome = HandoffTool.run(request, deps)
            XCTAssertEqual(outcome.kind, .escalate, instruction)
            XCTAssertEqual(outcome.deliveryState, .notSent)
            XCTAssertEqual(outcome.chooserCalls, 0)
        }
    }

    func testLocalReadDelta() {
        let rows = (1...80).map { "\($0) button Item \($0)" }.joined(separator: "\n")
        let first = header + rows
        let next = first.replacingOccurrences(of: "80 button Item 80", with: "80 button Changed")
        let args: [String:Any] = ["compact": true, "window_id": 12]
        func read(_ state: String, _ previous: String?, _ a: [String:Any]) -> String {
            StdioMCPServer.readDelta(.text(state), arguments: a, previous: previous).textContent
        }
        let note = SnapshotObservationOptions.screenshotOmittedNote
        let actual = ToolCallResult(content: [.text(first), .text(note)], isError: false)
        let short = StdioMCPServer.readDelta(actual, arguments: args, previous: first)
        XCTAssertTrue(short.textContent.contains(AXStateDiff.noChangesMessage))
        XCTAssertTrue(short.textContent.contains(note))
        XCTAssertEqual(short.content.count,2)
        XCTAssertEqual(read(first,nil,args),first)
        XCTAssertTrue(read(first,first,args).contains(AXStateDiff.noChangesMessage))
        let changed = read(next,first,["diff":true])
        XCTAssertTrue(changed.contains("80 button Changed"))
        XCTAssertFalse(changed.contains("1 button Item 1"))
        XCTAssertLessThan(changed.count,first.count/3)
        for override in [["diff":false],["include_refs":true],["include_menu_bar":true],["include_ax":false]] {
            XCTAssertEqual(read(next,first,args.merging(override) { _,r in r }),next)
        }
        XCTAssertEqual(read(next,first,["compact":false]),next)
        // A repeat of a read that was cut to fit is short, and says what was not compared.
        let cutRead = first + "\n[Accessibility tree truncated: too long]"
        let repeated = read(cutRead, cutRead, args)
        XCTAssertLessThan(repeated.count, cutRead.count / 3)
        XCTAssertTrue(repeated.contains("not compared"))
        XCTAssertEqual(read(cutRead, cutRead, ["diff": false]), cutRead)
        for unsafe in [first.replacingOccurrences(of:"pid 111",with:"pid 222"),
                       first.replacingOccurrences(of:"ID: 12",with:"ID: 13"),
                       first + "\n[Accessibility tree truncated: too long]",
                       first.replacingOccurrences(of:"\n2 button",with:"\n\t2 button")] {
            XCTAssertEqual(read(unsafe,first,args),unsafe)
        }
    }
}
