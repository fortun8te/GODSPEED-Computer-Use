import XCTest
@testable import OpenComputerUseKit

final class LocalCommandTests: XCTestCase {
    private func parse(_ goal: String, _ mode: String = "enabled", extra: [String:Any] = [:]) throws -> HandoffTool.Request {
        try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_INTENT_MODE":mode]) {
            var args: [String:Any] = ["app":"Example", "goal":goal, "done_when":["text":"Panel ready"]]
            args.merge(extra) { _, value in value }
            return try HandoffTool.parse(args)
        }
    }

    func testSpokenCommandsRequireHostChecks() throws {
        for goal in ["Could you please select the Display tab?", "Kun je tabblad Display tonen?", "Toon tabblad Display!"] {
            let request = try parse(goal)
            XCTAssertEqual(HandoffTool.tabIntent(request.goal), "Display")
        }
        let check = ["done_when":["control":"Grid","state":"checked"]]
        for goal in ["Enable Grid", "Please turn on Grid.", "Kun je Grid aan zetten?", "Wil je Grid aanzetten?"] {
            XCTAssertEqual(try parse(goal, extra:check).toggle, .init(label:"Grid", enabled:true))
        }
        XCTAssertThrowsError(try parse("Disable Grid", extra:check))
        XCTAssertThrowsError(try parse("Enable VPN", extra:["done_when":["control":"VPN","state":"checked"]]))
        for bad in ["scroll down then click Send", "Scroll up or down", "Scroll niet omlaag", "stop!", "Annuleer",
                    "Please select the Display and Billing tab"] {
            XCTAssertThrowsError(try parse(bad), bad)
        }
        XCTAssertThrowsError(try parse("scroll down", extra:["values":["Name":"Hi"]]))
        for mode in ["off", "shadow"] {
            XCTAssertNil(try parse("Scroll down", mode).scrollDirection)
        }
    }

    func testScrollRequiresOneAreaAndObservableOutcome() throws {
        for (phrase, direction) in [("Can you scroll up?", "up"), ("Scroll naar beneden", "down"),
                                    ("Scroll een pagina omhoog", "up"), ("Kun je naar boven scrollen?", "up"), ("Scroll down one page", "down")] {
            let request = try parse(phrase)
            XCTAssertEqual(request.scrollDirection, direction)
            for (tree, count, verified) in [("8 scroll area Main",1,true), ("8 scroll area Main",1,false),
                                           ("8 scroll area Main\n9 scroll area Sidebar",0,false),
                                           ("8 scroll area (disabled) Main",0,false), ("8 button Main",0,false),
                                           ("8 scroll area Main\n[Accessibility tree truncated: controls omitted]",0,false)] {
                var state = "App=Example (pid 111)\nWindow: Settings\nWindow ID: 12\n" + tree
                var actions = 0
                let deps = HandoffTool.Dependencies(readState:{ state }, act:{ choice, _ in
                    actions += 1
                    XCTAssertEqual(choice.tool, "scroll")
                    XCTAssertEqual(choice.arguments["direction"] as? String, direction)
                    XCTAssertEqual(choice.arguments["pages"] as? Int, 1)
                    if verified { state += "\n10 static text Panel ready" }
                    return .init(ok:true, message:"", delivery:.acknowledged, observedState:state)
                }, choose:{ _,_,_,_,_ in XCTFail("chooser"); return nil },
                   check:{ HandoffTool.check(request.doneWhen, screen:$0) },
                   replay:{ _ in XCTFail("recipe"); return nil }, now:{ 0 }, settleState:{ $0 })
                let result = HandoffTool.run(request, deps)
                XCTAssertEqual(actions, count, tree)
                XCTAssertEqual(result.deliveryState == .verified, verified)
                XCTAssertEqual(result.chooserCalls, 0)
            }
        }
    }

    func testInstantKeyChordsRunWithoutChooser() throws {
        for (phrase, chord) in [("Next tab", "cmd+shift+]"), ("Switch to previous tab", "cmd+shift+["),
                                ("Zoom in", "cmd++"), ("Zoom out", "cmd+-"), ("Reset zoom", "cmd+0"),
                                ("Volgend tabblad", "cmd+shift+]"), ("Kun je inzoomen?", "cmd++")] {
            let request = try parse(phrase)
            XCTAssertEqual(request.keyChord, chord, phrase)
            var state = "App=Example (pid 111)\nWindow: Settings\nWindow ID: 12\n8 button Main"
            var actions = 0
            let deps = HandoffTool.Dependencies(readState: { state }, act: { choice, _ in
                actions += 1
                XCTAssertEqual(choice.tool, "press_key")
                XCTAssertEqual(choice.arguments["key"] as? String, chord)
                state += "\n10 static text Panel ready"
                return .init(ok: true, message: "", delivery: .acknowledged, observedState: state)
            }, choose: { _, _, _, _, _ in XCTFail("chooser"); return nil },
               check: { HandoffTool.check(request.doneWhen, screen: $0) },
               replay: { _ in XCTFail("recipe"); return nil }, now: { 0 }, settleState: { $0 })
            let result = HandoffTool.run(request, deps)
            XCTAssertEqual(actions, 1, phrase)
            XCTAssertEqual(result.deliveryState == .verified, true, phrase)
            XCTAssertEqual(result.chooserCalls, 0, phrase)
        }
        for mode in ["off", "shadow"] {
            XCTAssertNil(try parse("Next tab", mode).keyChord)
        }
        XCTAssertThrowsError(try parse("Next tab", extra: ["values": ["Name": "Hi"]]))
    }

    func testCommandOnlyShortcutsAreBoundToStateAndAbstain() throws {
        let strict: [String:Any] = ["inference":"command","window_id":12]
        for (phrase, label) in [("Klik op de knop Details", "Details"), ("Please click on Details.", "Details"),
                                ("Pause", "Pause"), ("Pauzeer", "Pauzeren"), ("Speel af", "Afspelen")] {
            let request = try parse(phrase, extra: strict)
            XCTAssertEqual(request.namedButton, label)
            XCTAssertEqual(request.inference, .rules)
            XCTAssertEqual(request.maxSteps, 1)
            for (tree, sent) in [("8 button \(label)",1), ("8 button \(label)\n9 button \(label)",0),
                ("8 button (disabled) \(label)",0), ("8 link \(label)",0), ("9 button Another",0),
                ("8 button \(label)\n[Accessibility tree truncated: controls omitted]",0)] {
                var state = "App=Example (pid 111)\nWindow: Settings\nWindow ID: 12\n" + tree
                var actions = 0
                let deps = HandoffTool.Dependencies(readState:{ state }, act:{ choice, _ in
                    actions += 1
                    XCTAssertEqual(choice.tool, "click")
                    XCTAssertEqual(choice.arguments["element_index"] as? String, "8")
                    state += "\n10 static text Panel ready"
                    return .init(ok:true, message:"", delivery:.acknowledged, observedState:state)
                }, choose:{ _,_,_,_,_ in XCTFail("chooser"); return nil },
                   check:{ HandoffTool.check(request.doneWhen, screen:$0) },
                   replay:{ _ in XCTFail("recipe"); return nil }, now:{ 0 }, settleState:{ $0 })
                let result = HandoffTool.run(request, deps)
                XCTAssertEqual(actions, sent, tree)
                XCTAssertEqual(result.deliveryState == .verified, sent == 1)
                XCTAssertEqual(result.chooserCalls, 0)
            }
        }
        for phrase in ["Scroll down half a page", "Scroll een halve pagina omlaag"] {
            let request = try parse(phrase, extra: strict)
            let match = HandoffTool.exactAction(request:request,
                controls:HandoffTool.parseControls("8 scroll area Main"), tried:[])
            XCTAssertEqual(match?.arguments["pages"] as? Double, 0.5)
        }
        for bad in ["Click on Send", "Click on Arbitrary", "Klik op Betaal", "Klik niet op Details", "Click on Details then pay",
                    "Klik op Toestaan", "Click on password", "Click on Details\nand write", "Do other things",
                    "Zoom out", "Play and share", "Stop!", "Klik op de knop Verwijderen"] {
            XCTAssertThrowsError(try parse(bad, extra:strict), bad)
        }
        for mode in ["off", "shadow"] { XCTAssertThrowsError(try parse("Play", mode, extra: strict)) }
        XCTAssertThrowsError(try parse("Pause", extra: ["inference":"command"]))
        XCTAssertThrowsError(try parse("Play", extra: ["inference":"yes","window_id":12]))
    }

    func testInferenceCannotExpandSavedPolicy() throws {
        XCTAssertThrowsError(try parse("Do something", extra:["inference":true]))
        XCTAssertEqual(try HandoffInference.resolve("auto", saved:"text"), .text)
        XCTAssertEqual(try HandoffInference.resolve("text", saved:"rules"), .rules)
        XCTAssertEqual(try HandoffInference.resolve("auto", saved:"invalid"), .rules)
        XCTAssertEqual(try HandoffInference.resolve(nil, saved:nil), .auto)
        XCTAssertEqual(GodspeedSettings.mappedVariables(from:["handoff_inference":"text"])["OPEN_COMPUTER_USE_HANDOFF_INFERENCE"], "text")
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_MODEL_HELPERS":"1",
                                               "OPEN_COMPUTER_USE_VISION_URL":"http://127.0.0.1:8765"]) {
            ModelHelperPolicy.$inference.withValue(.rules) {
                XCTAssertNil(Referee.handoffURL)
                XCTAssertFalse(ModelHelperPolicy.isEnabled)
            }
            ModelHelperPolicy.$inference.withValue(.text) {
                XCTAssertNil(VisionFallback.baseURL)
                XCTAssertNil(Referee.picture(url:Referee.handoffURL, state:"", remaining:10) { XCTFail("capture"); return nil })
            }
            XCTAssertEqual(ModelHelperPolicy.inference, .auto)
        }
    }
}
