import Foundation
import XCTest
@testable import OpenComputerUseKit

final class IntentProviderTests: XCTestCase {
    struct Candidate: LocalIntentProvider {
        let revision = "test-v1"
        var value: IntentProposal?
        func propose(_ goal: String) -> IntentProposal? { value }
    }

    func testOffShadowAndReviewedProvider() throws {
        let key = "OPEN_COMPUTER_USE_INTENT_MODE"
        let args: [String:Any] = ["app":"Example","goal":"Switch off Grid",
                                 "done_when":["control":"Grid","state":"unchecked"]]
        for mode in ["off", "shadow", "unknown", "enabled"] {
            let telemetry = ToolTelemetry()
            try ToolTelemetry.$current.withValue(telemetry) {
                try RequestConfiguration.withEnvironment([key: mode]) {
                    if mode == "enabled" {
                        let request = try HandoffTool.parse(args)
                        XCTAssertEqual(request.toggle, .init(label:"Grid",enabled:false))
                    } else {
                        XCTAssertThrowsError(try HandoffTool.parse(args))
                    }
                }
            }
            let counters = telemetry.snapshot()
            XCTAssertEqual(counters["intent_shadow_only"], mode == "shadow" ? 1 : nil)
            XCTAssertFalse(counters.keys.contains { $0.contains("Grid") })
        }
        XCTAssertEqual(GodspeedSettings.mappedVariables(from:["intent_mode":"shadow"])[key], "shadow")
        XCTAssertNil(GodspeedSettings.mappedVariables(from:["intent_mode":"unknown"])[key])
    }

    func testConflictAbstentionAndInvalidConfidence() {
        let wrong = IntentProposal(operation:.turnOff,label:"Grid")
        for mode in [LocalIntentRouter.Mode.shadow,.enabled] {
            let result = LocalIntentRouter.route("Turn on Grid",mode:mode,provider:Candidate(value:wrong))
            XCTAssertEqual(result?.operation,.turnOn)
        }
        for proposal: IntentProposal? in [nil, .init(operation:.turnOff,label:"Other"),
            .init(operation:.tab,label:"Grid"), .init(operation:.turnOff,label:"Grid",confidence:0.89),
            .init(operation:.turnOff,label:"Grid",confidence:.nan),
            .init(operation:.turnOff,label:"Grid",confidence:0.96,runnerUp:0.94),
            .init(operation:.turnOff,label:"Grid",runnerUp: -.infinity)] {
            XCTAssertNil(LocalIntentRouter.route("Switch off Grid",mode:.enabled,provider:Candidate(value:proposal)))
        }
        XCTAssertNil(LocalIntentRouter.route("Switch off Grid\nthen Send",mode:.enabled,provider:Candidate(value:wrong)))
        XCTAssertNil(LocalIntentRouter.route(String(repeating:"x",count:513)+"Grid",mode:.enabled,provider:Candidate(value:wrong)))
    }

    func testNewPhrasesStillRequireTheExistingControlContract() throws {
        try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_INTENT_MODE":"enabled"]) {
            for (goal, label, state) in [("Switch off VPN","VPN","unchecked"),
                ("Switch on Password","Password","checked"), ("Set Grid to off","Grid","checked"),
                ("Schakel Raster in","Other","checked"), ("Switch on Grid and Sound","Grid and Sound","checked")] {
                XCTAssertThrowsError(try HandoffTool.parse(["app":"Example","goal":goal,
                    "done_when":["control":label,"state":state]]))
            }
        }
    }

    struct Case: Decodable {
        let id, goal, check: String
        let expected, label: String?
    }
    struct Output: Decodable {
        let id: String
        let operation, label: String?
        let confidence, runnerUp: Double
        var proposal: IntentProposal? {
            guard let operation, let op = IntentProposal.Operation(rawValue: operation), let label else { return nil }
            return IntentProposal(operation:op,label:label,confidence:confidence,runnerUp:runnerUp)
        }
    }

    // Only the offline test target can read predictions. The app has no file or
    // process loader for candidate code, and the fixture never generates input.
    func testOfflineIntentBank() throws {
        let file = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/skydive/cases.jsonl")
        let cases = try String(contentsOf:file,encoding:.utf8).split(separator:"\n").map {
            try JSONDecoder().decode(Case.self,from:Data($0.utf8))
        }
        XCTAssertEqual(Set(cases.map(\.id)).count,cases.count)
        XCTAssertGreaterThanOrEqual(cases.count,62)
        var predictions: [String:Output] = [:]
        let external = ProcessInfo.processInfo.environment["GODSPEED_TEST_PREDICTIONS"]
        if let external {
            let rows = try JSONDecoder().decode([Output].self,from:Data(contentsOf:URL(fileURLWithPath:external)))
            for row in rows {
                guard predictions.updateValue(row,forKey:row.id) == nil else { return XCTFail("Duplicate response") }
            }
            guard Set(predictions.keys) == Set(cases.map(\.id)) else { return XCTFail("Case set mismatch") }
        }
        var old = 0, correct = 0, wrong = 0, missed = 0, regressions = 0
        for row in cases {
            let provider: any LocalIntentProvider
            if let output = predictions[row.id] { provider = Candidate(value:output.proposal) }
            else { provider = SwitchPhraseProvider() }
            func evaluate(_ mode: LocalIntentRouter.Mode, using source: any LocalIntentProvider) -> IntentProposal? {
                guard let proposal = LocalIntentRouter.route(row.goal,mode:mode,provider:source) else { return nil }
                if proposal.operation == .tab { return proposal }
                let check = DoneCheck.Condition.control(label: row.check,
                    state: proposal.operation == .turnOn ? .checked : .unchecked)
                guard (try? HandoffTool.ToggleIntent.validate(proposal,checks:[check])) != nil else { return nil }
                return proposal
            }
            func matches(_ value: IntentProposal?) -> Bool {
                value?.operation.rawValue == row.expected && value?.label == row.label
            }
            let baseline = evaluate(.off, using: provider), current = evaluate(.enabled, using: provider)
            XCTAssertEqual(evaluate(.shadow, using: provider),baseline,row.id)
            if matches(baseline) { old += 1 }
            let reference = evaluate(.enabled, using: SwitchPhraseProvider())
            if (matches(baseline) || matches(reference)) && !matches(current) { regressions += 1 }
            if matches(current) { correct += 1 }
            else if current == nil { missed += 1 }
            else { wrong += 1; XCTFail("Wrong proposal on " + row.id) }
        }
        print("INTENT_REPORT total=\(cases.count) core=\(old) correct=\(correct) wrong=\(wrong) missed=\(missed) regressions=\(regressions)")
        XCTAssertEqual(regressions,0)
        XCTAssertEqual(wrong,0)
        XCTAssertGreaterThan(correct,old)
        if external == nil { XCTAssertEqual(correct,cases.count) }
    }
}
