import Foundation
import XCTest
@testable import OpenComputerUseKit

final class LocalReuseTests: XCTestCase {
    let settingName = "Show grid"
    let goal = "View the details"
    let steps = [BatchTool.Step(tool: "click", arguments: ["app": "Example", "label": "Details"])]
    let screen = "App=Example (pid 11)\nWindow: \"Panel\", App: Example.\nWindow ID: 7\n1 button Details"
    let checks: [DoneCheck.Condition] = [.text("Details visible")]

    func testSwitchRequiresMatchingTypedEvidence() throws {
        for (request, value) in [("Turn on Show grid", true), ("Turn off Show grid", false),
                                 ("Zet Show grid aan", true), ("Zet Show grid uit", false)] {
            let args: [String:Any] = ["app":"Example", "goal":request,
                "done_when":["control":settingName,"state":value ? "checked" : "unchecked"]]
            let parsed = try HandoffTool.parse(args)
            let intent = try XCTUnwrap(HandoffTool.ToggleIntent.parse(goal: parsed.goal, checks: parsed.doneWhen))
            XCTAssertEqual(intent.label, settingName)
            XCTAssertEqual(intent.enabled, value)
            let control = NativeControlState(label: settingName, role: "AXCheckBox", enabled: true, checked: !value)
            XCTAssertEqual(try intent.resolve([(12,control)]).index,12)
            XCTAssertThrowsError(try intent.resolve([(1,control),(2,control)]))
            for bad in [NativeControlState(label:settingName, role:"AXButton", enabled:true, checked:true),
                        NativeControlState(label:settingName, role:"AXCheckBox", enabled:false, checked:false),
                        NativeControlState(label:settingName, role:"AXSwitch", enabled:true, checked:nil)] {
                XCTAssertThrowsError(try intent.resolve([(1,bad)]))
            }
        }
    }

    func testNoToggleFromAnAmbiguousOrRiskyInstruction() {
        for label in ["VPN","Microphone","Camera","Permissions","Grid and Snap","Delete","Password"] {
            XCTAssertThrowsError(try HandoffTool.ToggleIntent.parse(goal: "Turn on " + label,
                                 checks: [.control(label:label,state:.checked)]))
        }
        for conditions: [DoneCheck.Condition] in [[], [.text(settingName)], [.control(label:"Other", state:.checked)],
                  [.control(label:settingName,state:.unchecked)], [.control(label:settingName,state:.enabled)]] {
            XCTAssertThrowsError(try HandoffTool.ToggleIntent.parse(goal: "Turn on Show grid", checks: conditions))
        }
    }

    func testPinPolicyExcludesStaleAndSensitiveArguments() {
        func eligible(_ tool: String, _ args: [String:Any]) -> Bool {
            BatchRecipes.canRememberPinned(app:"Example",goal:goal,steps:[.init(tool:tool, arguments:args)],checks:checks)
        }
        XCTAssertTrue(BatchRecipes.canRememberPinned(app:"Example",goal:goal,steps:steps,checks:checks))
        for args: [String:Any] in [["label":"Details","window_id":7],["x":1,"y":2],["label":"Details","ref":"a"],
                ["label":"Delete"],["label":"Password"],["label":"Share"],["label":"Details","app":"Other"]] {
            XCTAssertFalse(eligible("click",args))
        }
        XCTAssertFalse(eligible("set_value",["label":"Name","value":"Example"]))
        XCTAssertFalse(eligible("press_key",["key":"Return"]))
    }

    func testNoPinnedMemoryForWeakOrIncompleteRuns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("recipes.json")
        let done = screen + "\n2 text Details visible"
        for (start, end, verified) in [
            (done, done, true), (screen, done, false),
            (screen, done.replacingOccurrences(of:"ID: 7",with:"ID: 9"), true),
            (screen + "\n2 button Details", done, true),
            (screen + "\n2 secure text field Password", done, true),
            (screen, done + "\n[Accessibility tree truncated: too long]", true)
        ] {
            let run = BatchRecipes.Run(goal:goal,values:nil,app:"Example") { _ in start }
            run.store = BatchRecipes(fileURL:url)
            run.doneWhen = checks
            run.recordedPin = 7
            _ = run.prepared(steps[0],number:1,before:start)
            _ = run.finish(app:"Example",steps:steps,lines:[],failed:false,stopped:false,
                           remember:true,verifiedDone:verified,finalState:end)
            XCTAssertFalse(FileManager.default.fileExists(atPath:url.path))
        }
    }

    func testPinnedRecipeSurvivesReloadAndRechecksCompletionAndIdentity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("recipes.json")
        var live = screen
        func run() -> BatchRecipes.Run {
            let r = BatchRecipes.Run(goal:goal,values:nil,app:"Example") { _ in live }
            r.store = BatchRecipes(fileURL:url)
            r.doneWhen = checks
            return r
        }
        let completed = screen + "\n2 text Details visible"
        let save = run()
        save.recordedPin = 7
        let bound = try BatchTool.binding(steps,to:7,app:"Example")
        _ = save.prepared(bound[0],number:1,before:screen)
        let message = save.finish(app:"Example",steps:steps,lines:[],failed:false,stopped:false,
                                  remember:true,verifiedDone:true,finalState:completed)
        XCTAssertTrue(message.joined().contains("verified recipe"),message.joined())
        let replay = run()
        guard case .match(let recipe) = replay.lookup(app:"Example") else { return XCTFail("No replay") }
        XCTAssertNil(replay.alreadySatisfied())
        let saved = try XCTUnwrap(try replay.replaySteps(recipe).first as? [String:Any])
        XCTAssertNil(saved["window_id"])
        live = screen.replacingOccurrences(of:"1 button",with:"28 button")
        let current = try XCTUnwrap(replay.prepareReplay(steps[0],number:1))
        XCTAssertEqual(current.step.arguments["element_index"] as? String,"28")
        live = completed
        let again = run()
        guard case .match = again.lookup(app:"Example") else { return XCTFail("No recipe") }
        XCTAssertEqual(again.alreadySatisfied()?.deliveryState, .notSent)
        live = screen.replacingOccurrences(of:"ID: 7",with:"ID: 9")
        guard case .blocked = run().lookup(app:"Example") else { return XCTFail("Window changed") }
        XCTAssertNil(replay.prepareReplay(steps[0],number:1))
    }
}
