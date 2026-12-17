import XCTest
@testable import OpenComputerUseKit

final class SwitchClassifierTests: XCTestCase {
    func testUnseenCombinationsAndReversedChecks() throws {
        try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_INTENT_MODE":"enabled","OPEN_COMPUTER_USE_MODEL_HELPERS":"1"]) {
            for (on, phrases) in [(true, ["Please turn Focus Grid on!", "Could you activate Focus Grid?", "Switch Focus Grid on please",
                                          "Vink Focus Grid aan graag", "Kun je Focus Grid aanzetten?", "Maak Focus Grid actief graag"]),
                                  (false, ["Turn Focus Grid off please", "Could you deactivate Focus Grid?", "Please uncheck Focus Grid",
                                           "Graag Focus Grid uitschakelen", "Vink Focus Grid uit graag", "Maak Focus Grid inactief graag"])] {
                for phrase in phrases {
                    var args: [String:Any] = ["app":"Example","goal":phrase,
                        "done_when":["control":"Focus Grid","state":on ? "checked" : "unchecked"]]
                    XCTAssertEqual(try HandoffTool.parse(args).toggle?.enabled,on,phrase)
                    args["done_when"] = ["control":"Focus Grid","state":on ? "unchecked" : "checked"]
                    XCTAssertThrowsError(try HandoffTool.parse(args),phrase)
                }
            }
        }
    }

    func testAbstainAndPolicy() throws {
        for goal in ["Turn Grid on and off", "Please check Grid", "Please do not activate Grid", "Turn Grid on unless busy",
                     "Is Grid enabled?", "Could you turn Grid off and send?", "Grid Grid off", "Turn Grids on",
                     "Grid active", "Vink Grid niet aan", "Please turn Grid on\nnow", "Turn Grid off/on"] {
            XCTAssertNil(SwitchClassifier.propose(goal,checks:[.control(label:"Grid",state:.checked)]),goal)
        }
        let args: [String:Any] = ["app":"Example","goal":"Could you activate Grid?",
                                 "done_when":["control":"Grid","state":"checked"]]
        for mode in ["off","shadow","enabled"] {
            try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_INTENT_MODE":mode,"OPEN_COMPUTER_USE_MODEL_HELPERS":"1"]) {
                XCTAssertThrowsError(try HandoffTool.parse(args.merging(["inference":"rules"]) { _,b in b }))
                if mode != "enabled" { XCTAssertThrowsError(try HandoffTool.parse(args)) }
                else { XCTAssertEqual(try HandoffTool.parse(args).toggle?.enabled,true) }
            }
        }
    }
}
