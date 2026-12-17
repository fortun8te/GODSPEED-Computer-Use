import Foundation
import XCTest
@testable import OpenComputerUseKit

/// How a handoff ending is classified: from a thrown error, from a nested result, and from the loop.
final class HandoffCategoryTests: XCTestCase {
    func testErrorCategories() {
        let groups: [(HandoffCategory, [Error])] = [
            (.malformedRequest, [ComputerUseError.invalidArguments("x"), ComputerUseError.unsupportedTool("x")]),
            (.guardRefusal, [ComputerUseError.backgroundUnsupported("x"), ComputerUseError.approvalRequired("x"),
                             ComputerUseError.actionDenied("x"), ComputerUseError.permissionDenied("x"),
                             ComputerUseError.notSent("x")]),
            (.staleObservation, [ComputerUseError.staleRef, ComputerUseError.windowChanged(1),
                                 ComputerUseError.staleTarget("x"), ComputerUseError.elementGone("x")]),
            (.budgetExceeded, [ComputerUseError.timedOut("x", delivery: .notSent)]),
            (.cancelled, [RequestCancellation.Cancelled(), CancellationError()]),
            (.executionError, [ComputerUseError.message("x"), ComputerUseError.stateUnavailable("x"),
                               ComputerUseError.appNotFound("x"),
                               WriteVerificationFailure(tool: "set_value", report: TextWriteReport(
                                   mode: .replace, delivered: true, verified: false, relation: .different,
                                   prior: nil, expected: nil, observed: nil))]),
        ]
        for (category, errors) in groups {
            for error in errors { XCTAssertEqual(HandoffCategory(error: error), category, "\(error)") }
        }
    }

    func testClosedSetAndRefusals() {
        let all: [HandoffCategory] = [.verified, .alreadySatisfied, .needsHost, .guardRefusal, .malformedRequest,
                                      .staleObservation, .budgetExceeded, .helperBusy, .executionError, .cancelled]
        XCTAssertEqual(all.map(\.rawValue), [
            "verified", "already_satisfied", "needs_host", "guard_refusal", "malformed_request",
            "stale_observation", "budget_exceeded", "helper_busy", "execution_error", "cancelled",
        ])
        XCTAssertEqual(all.filter(\.isRefusal), [.guardRefusal, .malformedRequest])
    }

    func testResultCategories() {
        func coded(_ code: TrajectoryLog.FailureCode) -> ToolCallResult {
            ToolCallResult(content: [], isError: true, failureCode: code)
        }
        func metrics(_ values: [String: Int]) -> ToolCallResult {
            ToolCallResult(content: [], isError: false, handoffMetrics: values)
        }
        for code in [TrajectoryLog.FailureCode.backgroundUnsupported, .approvalRequired, .actionDenied] {
            XCTAssertEqual(HandoffCategory(result: coded(code)), .guardRefusal, code.rawValue)
        }
        for code in [TrajectoryLog.FailureCode.staleState, .staleRef, .windowChanged] {
            XCTAssertEqual(HandoffCategory(result: coded(code)), .staleObservation, code.rawValue)
        }
        XCTAssertEqual(HandoffCategory(result: coded(.timeout)), .budgetExceeded)
        XCTAssertEqual(HandoffCategory(result: metrics(["verified": 1])), .verified)
        XCTAssertEqual(HandoffCategory(result: metrics(["already_satisfied": 1])), .alreadySatisfied)
        XCTAssertEqual(HandoffCategory(result: .text("boom", isError: true)), .executionError)
        XCTAssertEqual(HandoffCategory(result: .text("options")), .needsHost)
    }

    // MARK: Loop outcomes

    private final class FakeApp {
        var name = ""
        var saved = false
        var clock: TimeInterval = 0

        var state: String {
            """
            App=x
            Window: "w"
            \t1 text field Name = \(name) (w:str)
            \t3 button Save
            \t6 button Next
            \(saved ? "\t9 static text Saved" : "")
            """
        }

        /// Typing sets Name, Save shows "Saved".
        func deps(choose: @escaping ([(id: String, text: String)]) -> [String: Double]?) -> HandoffTool.Dependencies {
            HandoffTool.Dependencies(
                readState: { self.state },
                act: { candidate, _ in
                    if let value = candidate.arguments["value"] as? String { self.name = value }
                    if candidate.text == "click \"Save\"" { self.saved = true }
                    return HandoffTool.ActResult(ok: true, message: "")
                },
                choose: { _, _, _, _, options in choose(options) },
                check: { DoneCheck.check([.text("Saved")], evidence: DoneCheck.Evidence(screenText: $0, pageURL: { nil })) },
                replay: { _ in nil },
                now: { self.clock }
            )
        }
    }

    private func request(budget: TimeInterval = 60) -> HandoffTool.Request {
        HandoffTool.Request(app: "x", goal: "Save a contact named Ann", doneWhen: [.text("Saved")],
                            values: [("Name", "Ann")], maxSteps: 15, timeBudget: budget)
    }

    private func pick(_ needles: [String]) -> ([(id: String, text: String)]) -> [String: Double]? {
        { options in
            var probs = ["none": 0.02]
            for option in options { probs[option.id] = 0.03 }
            if let hit = needles.compactMap({ needle in options.first { $0.text.contains(needle) } }).first { probs[hit.id] = 0.9 }
            return probs
        }
    }

    private func handoff(_ deps: HandoffTool.Dependencies, budget: TimeInterval = 60) -> HandoffTool.Outcome {
        HandoffTool.run(request(budget: budget), deps, learning: LearningLog(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            enabled: false, imagesEnabled: false))
    }

    func testAlreadyTrueAtStartIsAlreadySatisfied() {
        var deps = FakeApp().deps(choose: { _ in nil })
        deps.check = { _ in .verified(met: ["Saved"]) }
        deps.act = { _, _ in XCTFail("nothing may be sent"); return .init(ok: false, message: "") }
        let outcome = handoff(deps)
        XCTAssertEqual(outcome.kind, .done)
        XCTAssertEqual(outcome.category, .alreadySatisfied)
    }

    func testRuleActionThatMakesTheCheckTrueIsVerified() {
        let initial = "App=x\nWindow: Export\nWindow ID: 12\n1 button Export PDF"
        let request = HandoffTool.Request(app: "x", goal: "Click Export PDF", doneWhen: [.text("Exported")],
                                          values: [], maxSteps: 2, timeBudget: 5)
        var acts = 0
        let deps = HandoffTool.Dependencies(
            readState: { initial },
            act: { _, _ in
                acts += 1
                return .init(ok: true, message: "", observedState: initial + "\n2 static text Exported")
            },
            choose: { _, _, _, _, _ in XCTFail("exact action called chooser"); return nil },
            check: { HandoffTool.check(request.doneWhen, screen: $0) },
            replay: { _ in nil }, now: { 0 }
        )
        let outcome = HandoffTool.run(request, deps, learning: LearningLog(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            enabled: false, imagesEnabled: false))
        XCTAssertEqual(acts, 1)
        XCTAssertEqual(outcome.kind, .done)
        XCTAssertEqual(outcome.category, .verified)
    }

    func testSpentBudgetIsBudgetExceeded() {
        let app = FakeApp()
        var deps = app.deps(choose: pick(["fill"]))
        deps.act = { _, _ in app.clock += 10; return .init(ok: true, message: "") }
        let outcome = handoff(deps, budget: 5)
        XCTAssertEqual(outcome.kind, .budget)
        XCTAssertEqual(outcome.category, .budgetExceeded)
    }

    func testCancelledRequestIsCancelled() {
        let cancellation = RequestCancellation()
        cancellation.cancel()
        let outcome = RequestCancellation.$current.withValue(cancellation) {
            handoff(FakeApp().deps(choose: { _ in nil }))
        }
        XCTAssertEqual(outcome.kind, .cancelled)
        XCTAssertEqual(outcome.category, .cancelled)
    }

    func testFailedRevalidationIsStaleObservation() {
        var deps = FakeApp().deps(choose: pick(["fill"]))
        deps.revalidateRanking = { _ in false }
        deps.act = { _, _ in XCTFail("a stale ranking must not act"); return .init(ok: false, message: "") }
        let outcome = handoff(deps)
        XCTAssertEqual(outcome.kind, .escalate)
        XCTAssertEqual(outcome.category, .staleObservation)
    }

    func testRefusedActionsSplitGuardFromStale() {
        for (stale, expected) in [(false, HandoffCategory.guardRefusal), (true, .staleObservation)] {
            var deps = FakeApp().deps(choose: pick(["fill"]))
            deps.act = { _, _ in .init(ok: false, message: "no", delivery: .notSent, refused: true, stale: stale) }
            let outcome = handoff(deps)
            XCTAssertEqual(outcome.kind, .failed)
            XCTAssertEqual(outcome.category, expected)
        }
    }

    func testTwoFailedActionsAreExecutionError() {
        var deps = FakeApp().deps(choose: pick(["fill", "Save"]))
        deps.act = { _, _ in .init(ok: false, message: "never went out", delivery: .notSent) }
        let outcome = handoff(deps)
        XCTAssertEqual(outcome.kind, .stuck)
        XCTAssertEqual(outcome.category, .executionError)
    }

    func testNoScoresWithoutTelemetryNeedsHost() {
        XCTAssertNil(ToolTelemetry.current)
        let outcome = handoff(FakeApp().deps(choose: { _ in nil }))
        XCTAssertEqual(outcome.kind, .escalate)
        XCTAssertEqual(outcome.category, .needsHost)
    }

    func testBusyAndSilentHelperAreToldApart() {
        for (counter, expected) in [("helper_busy_responses", HandoffCategory.helperBusy),
                                    ("helper_no_response", .budgetExceeded)] {
            let telemetry = ToolTelemetry()
            // A count left from an earlier step must not decide this one.
            telemetry.add(counter == "helper_busy_responses" ? "helper_no_response" : "helper_busy_responses")
            let outcome = ToolTelemetry.$current.withValue(telemetry) {
                handoff(FakeApp().deps(choose: { _ in
                    telemetry.add(counter)
                    return nil
                }))
            }
            XCTAssertEqual(outcome.kind, .escalate, counter)
            XCTAssertEqual(outcome.category, expected, counter)
        }
    }
}
