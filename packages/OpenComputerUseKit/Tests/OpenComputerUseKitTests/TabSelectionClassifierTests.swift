import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

final class TabSelectionClassifierTests: XCTestCase {
    private let selected = ["control": "Display", "state": "selected"]

    private func parse(_ goal: String, mode: String, extra: [String: Any] = [:]) throws -> HandoffTool.Request {
        try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_INTENT_MODE": mode,
                                                    "OPEN_COMPUTER_USE_MODEL_HELPERS": "0"]) {
            var args: [String: Any] = ["app": "Example", "goal": goal, "done_when": selected]
            args.merge(extra) { _, new in new }
            return try HandoffTool.parse(args)
        }
    }

    func testNewPhrasingWorksWithoutModelHelpersAndWithPinnedCommand() throws {
        for phrase in ["Could you please hop to the Display tab?", "Head to tab Display.",
                     "Would you take me to the ‘Display’ tab?", "Kun je even naar tabblad Display springen?",
                     "Wil je me naar tabblad Display brengen?"] {
            let request = try parse(phrase, mode: "enabled", extra: ["inference": "rules"])
            XCTAssertEqual(request.selectedTab, "Display", phrase)
            let pinned = try parse(phrase, mode: "enabled", extra: ["inference": "command", "window_id": 12])
            XCTAssertEqual(pinned.selectedTab, "Display", phrase)
            XCTAssertEqual(pinned.inference, .rules)
            XCTAssertEqual(pinned.maxSteps, 1)
        }
    }

    func testExactRulesAndModeRollback() throws {
        for mode in ["off", "shadow", "enabled"] {
            XCTAssertEqual(try parse("Switch to the Display tab", mode: mode).selectedTab, "Display")
            let original = try parse("Switch to the Display tab", mode: mode, extra: ["done_when": ["text": "Panel ready"]])
            XCTAssertNil(original.selectedTab)
            XCTAssertEqual(HandoffTool.tabIntent(original.goal), "Display")
        }
        for mode in ["off", "shadow"] {
            XCTAssertThrowsError(try parse("Hop to the Display tab", mode: mode))
        }
    }

    func testInspectionsContradictionsAndUnsafeTargetsCannotFallBack() {
        for goal in ["Show me where Display tab is", "Is the Display tab selected?", "Could you check the Display tab?",
                     "Hop to Display tab or Network tab", "Hop to Display tab then Send", "Do not hop to Display tab",
                     "Hop to the Displayed tab", "Hop to Display tab Display", "Hop\nto Display tab"] {
            XCTAssertThrowsError(try parse(goal, mode: "enabled"), goal)
        }
        XCTAssertThrowsError(try parse("Hop to Display tab", mode: "enabled", extra: ["inference": "command"]))
        XCTAssertThrowsError(try parse("Switch to Network tab", mode: "enabled"))
        XCTAssertThrowsError(try parse("Hop to Display tab", mode: "enabled", extra: ["values": ["Name": "Example"]]))
        XCTAssertThrowsError(try parse("Hop to Display tab", mode: "enabled", extra: ["done_when": ["control": "Display", "state": "unselected"]]))
        XCTAssertThrowsError(try parse("Hop to Send tab", mode: "enabled", extra: ["done_when": ["control": "Send", "state": "selected"]]))
    }

    func testBilingualRoutingMatrix() throws {
        // Other targets and different wrappers from the original examples.
        // Count decisions separately from successful actions on a real app.
        let names = ["Canvas", "Recent Items", "Lagen", "Werkruimte", "Details", "Updates"]
        let valid = ["Please jump to the @ tab", "Can you bring up the @ tab?",
                     "Could you navigate to tab @?", "Would you take me to the @ tab?",
                     "Graag naar tabblad @ springen", "Kun je me naar tabblad @ brengen?",
                     "Kan je even tabblad @ laten zien?", "Wil je naar tabblad @ springen?"]
        let refuse = ["Don't take me to the @ tab", "Show me where the @ tab is",
                      "What is in the @ tab?", "Is the @ tab selected?", "Jump to the @ tab then export",
                      "Jump to @ tab only if saved", "Ga niet naar tabblad @", "Waar staat tabblad @?",
                      "Is tabblad @ geselecteerd?", "Kijk of tabblad @ zichtbaar is",
                      "Jump to @ or another tab", "Bring up the @ tab @"]
        var accepted = 0, rejected = 0
        for name in names {
            let check = ["control": name, "state": "selected"]
            for phrase in valid + refuse {
                let goal = phrase.replacingOccurrences(of: "@", with: name)
                let decision = try? parse(goal, mode: "enabled",
                    extra: ["inference": "rules", "done_when": check])
                if refuse.contains(phrase) {
                    XCTAssertNil(decision, goal)
                    if decision == nil { rejected += 1 }
                } else if let decision {
                    XCTAssertEqual(decision.selectedTab, name)
                    accepted += 1
                }
            }
        }
        // Unrecognized Dutch constructions may abstain. Never relax the
        // acceptance threshold to recover a missing phrase in this sample.
        XCTAssertGreaterThanOrEqual(accepted, 6 * names.count)
        print("TAB_ROUTING accepted=\(accepted)/\(valid.count*names.count) abstained_on_negatives=\(rejected)/\(refuse.count*names.count)")
    }

    func testReadbackUsesOneAttemptAndAlreadySelectedSendsNothing() throws {
        var selected = true
        var presses = 0
        func assign() throws -> DeliveryState {
            try ToggleAssignment.apply("on", role: "AXTab", read: { selected }, press: {
                presses += 1
                selected = true
                return .success
            }, now: { 0 }, pause: { _ in XCTFail("readback should be immediate") })
        }
        XCTAssertEqual(try assign(), .notSent)
        XCTAssertEqual(presses, 0)
        selected = false
        XCTAssertEqual(try assign(), .verified)
        XCTAssertEqual(presses, 1)
    }
}
