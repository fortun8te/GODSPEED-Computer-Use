import AppKit
import XCTest
@testable import OpenComputerUseKit

/// The states the cursor shows besides moving and clicking: waiting while a call runs with nothing to play,
/// a done check and a failed cross after the call's own cursor work, and a ring after a hover.
@MainActor
final class CursorStatusTests: XCTestCase {
    private let point = CGPoint(x: 300, y: 340)

    override func setUp() {
        super.setUp()
        SoftwareCursorOverlay.reset()
    }

    override func tearDown() {
        SoftwareCursorOverlay.reset()
        super.tearDown()
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func showCursor() {
        SoftwareCursorOverlay.moveCursor(to: point, in: nil)
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        XCTAssertEqual(SoftwareCursorOverlay.overlayPanelForTesting?.isVisible, true)
    }

    /// 1 Dec 2026: two agents pressing keys at the same moment each show their own key, not the last one pressed.
    func testParallelAgentsKeepTheirOwnKeyLabels() {
        let a = SoftwareCursorOverlay.stage(for: "agent-a"), b = SoftwareCursorOverlay.stage(for: "agent-b")
        a.moveCursor(to: point, in: nil)
        b.moveCursor(to: CGPoint(x: point.x + 200, y: point.y), in: nil)
        a.waitUntilIdleForTesting(); b.waitUntilIdleForTesting()
        a.showKey("cmd+c")
        b.showKey("return")
        XCTAssertEqual(a.pillLabelForTesting, "⌘C")
        XCTAssertEqual(b.pillLabelForTesting, "↩")
        XCTAssertEqual(a.statusForTesting, .pressing)
        XCTAssertEqual(b.statusForTesting, .pressing)
    }

    func testWaitingShowsWhileACallRunsIdleAndKeepsTheCursorUp() {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting, "a short call shows nothing")
        spin(0.45)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .thinking)
        // The idle hide waits while the agent is still working.
        SoftwareCursorOverlay.scheduleHide(after: 0.01)
        spin(0.1)
        XCTAssertEqual(SoftwareCursorOverlay.overlayPanelForTesting?.isVisible, true)
        XCTAssertEqual(SoftwareCursorOverlay.overlayAlphaForTesting, 1)
        SoftwareCursorOverlay.callEnded(outcome: nil)
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting)
    }

    func testAMoveReplacesWaitingAndWaitingReturnsWhileTheCallContinues() {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        spin(0.45)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .thinking)
        SoftwareCursorOverlay.moveCursor(to: CGPoint(x: point.x + 120, y: point.y), in: nil)
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting, "motion takes over at once")
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        spin(0.5)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .thinking)
        SoftwareCursorOverlay.callEnded(outcome: nil)
    }

    func testDoneShowsAfterTheClickPlaysThenExpires() {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        SoftwareCursorOverlay.pulseClick(at: point, clickCount: 1, mouseButton: .left, in: nil)
        SoftwareCursorOverlay.callEnded(outcome: .done)
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting, "the check waits for the click's ripple")
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .done)
        spin(1.1)
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting, "a done check is brief")
        XCTAssertEqual(SoftwareCursorOverlay.overlayPanelForTesting?.isVisible, true, "the cursor itself stays until idle")
    }

    func testFailureWithoutAVisibleCursorShowsNothing() {
        SoftwareCursorOverlay.callStarted()
        SoftwareCursorOverlay.callEnded(outcome: .failed)
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting)
        XCTAssertNotEqual(SoftwareCursorOverlay.overlayPanelForTesting?.isVisible, true)
    }

    func testFailureShowsOnAVisibleCursor() {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        SoftwareCursorOverlay.callEnded(outcome: .failed)
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .failed)
    }

    func testHoverRingStaysUntilTheNextMove() {
        showCursor()
        SoftwareCursorOverlay.showHover()
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .hovering)
        spin(0.3)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .hovering)
        SoftwareCursorOverlay.moveCursor(to: CGPoint(x: point.x, y: point.y + 80), in: nil)
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting)
    }

    func testClickRingOutlivesThePressAndEndsAfterAbout350Milliseconds() {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .pure
        defer { SoftwareCursorGlyphRenderer.style = saved }
        showCursor()
        SoftwareCursorOverlay.pulseClick(at: point, clickCount: 1, mouseButton: .left, in: nil)
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        let started = Date()
        XCTAssertNotNil(SoftwareCursorOverlay.clickRingProgressForTesting, "the ring is still growing after the press")
        while SoftwareCursorOverlay.clickRingProgressForTesting != nil, Date().timeIntervalSince(started) < 1 { spin(0.01) }
        XCTAssertNil(SoftwareCursorOverlay.clickRingProgressForTesting)
        XCTAssertLessThan(Date().timeIntervalSince(started), PureCursorLook.ringDuration + 0.1)
    }

    /// A hover tool call dwells on the control: its own wait must not replace the hover glow, and the call's end
    /// must not clear it.
    func testHoverSurvivesTheCallsOwnDwell() {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        SoftwareCursorOverlay.showHover()
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        spin(0.6)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .hovering)
        SoftwareCursorOverlay.callEnded(outcome: nil)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .hovering)
    }

    func testIdleTimerCannotRetireAnActiveHover() throws {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        SoftwareCursorOverlay.showHover()
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        let prior = try XCTUnwrap(SoftwareCursorOverlay.hideTimer)
        prior.fire()
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .hovering)
        SoftwareCursorOverlay.callEnded(outcome: nil)
        let released = try XCTUnwrap(SoftwareCursorOverlay.hideTimer)
        XCTAssertFalse(prior === released)
        XCTAssertEqual(released.fireDate.timeIntervalSinceNow, VisualCursorSupport.settings.idleHideDelay, accuracy: 0.1)
    }

    func testReceiptClassificationFollowsEvidence() {
        typealias Batch = TrajectoryLog.BatchReceipt
        func outcome(_ check: Batch.DoneCheck, _ step: Batch.Step, count: Int = 1) -> CursorStatus? {
            let receipt = Batch(totalSteps: count, steps: [step], doneCheck: check)
            return CursorCallSignal.outcome(tool: "batch", result: ToolCallResult(
                content: [], isError: false, batchReceipt: receipt, deliveryState: receipt.deliveryState))
        }
        XCTAssertEqual(outcome(.notRequested, .init()), .delivered)
        XCTAssertEqual(outcome(.verified, .init()), .done)
        XCTAssertEqual(outcome(.unmet, .init()), .failed)
        XCTAssertEqual(outcome(.weakEvidence, .init()), .uncertain)
        XCTAssertEqual(outcome(.skipped, .init()), .uncertain)
        XCTAssertEqual(outcome(.notRequested, .init(verification: .noEffectSeen)), .uncertain)
        XCTAssertEqual(outcome(.verified, .init(verification: .noEffectSeen)), .done)
        XCTAssertEqual(outcome(.verified, .init(), count: 2), .uncertain)
        XCTAssertNil(outcome(.verified, .init(deliveryState: .notSent)))
    }

    func testWaitingReturnsWhenAnEarlierReceiptFades() {
        showCursor()
        SoftwareCursorOverlay.callStarted()
        SoftwareCursorOverlay.callEnded(outcome: .delivered)
        SoftwareCursorOverlay.callStarted()
        spin(0.35)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .delivered)
        spin(0.65)
        XCTAssertEqual(SoftwareCursorOverlay.statusForTesting, .thinking)
        SoftwareCursorOverlay.callEnded(outcome: nil)
        XCTAssertNil(SoftwareCursorOverlay.statusForTesting)
    }

    func testCallOutcomes() {
        func mark(_ tool: String, _ state: DeliveryState, failure: Bool = false) -> CursorStatus? {
            CursorCallSignal.outcome(tool: tool, result: .text("", isError: failure, deliveryState: state))
        }
        XCTAssertEqual(mark("click", .acknowledged), .delivered)
        XCTAssertEqual(mark("click", .verified), .done)
        XCTAssertEqual(mark("batch", .verified), .done)
        XCTAssertNil(mark("batch", .notSent))
        XCTAssertNil(mark("get_app_state", .verified), "reads never claim done")
        XCTAssertNil(mark("query", .notSent, failure: true), "a missed read is not a failed step")
        XCTAssertEqual(mark("type_text", .notSent, failure: true), .failed)
        XCTAssertEqual(mark("click", .outcomeUnknown, failure: true), .uncertain)
        let read = TrajectoryLog.BatchReceipt(totalSteps: 1, steps: [.init(deliveryState: .notSent)], doneCheck: .verified)
        let result = ToolCallResult(content: [], isError: false, batchReceipt: read, deliveryState: read.deliveryState)
        XCTAssertNil(CursorCallSignal.outcome(tool: "batch", result: result), "No check after a read-only batch")
        XCTAssertTrue(CursorCallSignal.quietTools.contains("browser"))
    }

    func testStatusFrameFadesAndAlertFollowsFailureOnly() {
        XCTAssertEqual(CursorStatusFrame(kind: .thinking, age: 30).fade, 1)
        XCTAssertEqual(CursorStatusFrame(kind: .done, age: 0.1).fade, 1)
        XCTAssertEqual(CursorStatusFrame(kind: .done, age: PureCursorLook.doneDuration).fade, 0)  // the tick morph lasts 1 s
        XCTAssertGreaterThan(CursorStatusFrame(kind: .failed, age: 0.3).alert, 0.9)
        XCTAssertEqual(CursorStatusFrame(kind: .done, age: 0.3).alert, 0)
        XCTAssertEqual(CursorStatusFrame(kind: .failed, age: 1.6).alert, 0)
    }
}
