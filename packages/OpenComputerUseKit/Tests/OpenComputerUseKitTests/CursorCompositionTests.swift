import AppKit
import XCTest
@testable import OpenComputerUseKit

@MainActor
final class CursorCompositionTests: XCTestCase {
    func testControlAndScreenEdgesNeverReceiveTheLabel() throws {
        for scale: CGFloat in [1, 1.5, 2, 4] {
            for x: CGFloat in [2, 160, 320, 638] {
                for y: CGFloat in [2, 120, 478] {
                    let tip = CGPoint(x: x, y: y)
                    let screen = CGRect(x: 2, y: 2, width: 636, height: 476)
                    let view = CGRect(origin: CGPoint(x: x - SoftwareCursorPanelMetrics.tipAnchor.x,
                                                       y: y - SoftwareCursorPanelMetrics.tipAnchor.y),
                                      size: SoftwareCursorPanelMetrics.size)
                    let available = view.intersection(screen)
                    let control = CGRect(x: x - 56, y: y - 10, width: 112, height: 20)
                    for width: CGFloat in [22, 65, 118] {
                        let p = try XCTUnwrap(CursorCaption.place(tip: tip, pointerSize: 16.15 * scale,
                                                                width: width, height: 20, viewport: available, target: control))
                        XCTAssertTrue(available.contains(p.frame), "\(p.frame) outside \(available)")
                        XCTAssertFalse(p.frame.intersects(control), "\(x),\(y) @ \(scale), \(p.frame)")
                    }
                }
            }
        }
        XCTAssertNil(CursorCaption.place(tip: .zero, pointerSize: 16, width: 115, height: 20, viewport: .null, target: nil))
    }

    func testScrollAndDragHaveDistinctFeedbackEvenWhenPostingIsInstant() {
        let drag = CursorInteractionIndicator(feedback: .drag)
        let scroll = CursorInteractionIndicator(feedback: .scroll(.init(dx: -10, dy: 0)), isCompleted: true)
        typealias Mark = CursorCaption.Mark
        XCTAssertEqual(Mark.resolve(status: .delivered, label: nil, indicator: scroll, awaitingDrop: false), .scroll(.init(dx: -1, dy: 0)))
        XCTAssertEqual(Mark.resolve(status: .failed, label: nil, indicator: scroll, awaitingDrop: false), .failed)
        XCTAssertEqual(Mark.resolve(status: nil, label: nil, indicator: drag, awaitingDrop: false), .drag)
        XCTAssertEqual(Mark.resolve(status: nil, label: nil, indicator: drag, awaitingDrop: true), .waiting)
        XCTAssertEqual(Mark.resolve(status: nil, label: nil, indicator: .init(feedback: .drag, isCompleted: true),
                                    awaitingDrop: true), .sent)
        XCTAssertEqual(Mark.resolve(status: .uncertain, label: nil, indicator: drag, awaitingDrop: true), .uncertain)
    }

    func testKeyKeepsItsOwnTextAndIsVisibleBeforeTheReceipt() throws {
        let stage = CursorStage(client: UUID().uuidString)
        defer { stage.shutdown() }
        let point = try XCTUnwrap(NSScreen.main).frame
        stage.moveCursor(to: CGPoint(x: point.midX, y: point.midY), in: nil)
        stage.waitUntilIdleForTesting()
        stage.showKey("cmd+c")
        stage.moveCursor(to: CGPoint(x: point.midX + 140, y: point.midY), in: nil)
        stage.showKey("shift+cmd+s")
        stage.callEnded(outcome: .done)
        XCTAssertNil(stage.pillLabelForTesting, "The new label belongs to the queued command, not the outgoing cursor")
        stage.waitUntilIdleForTesting()
        XCTAssertEqual(stage.statusForTesting, .pressing)
        XCTAssertEqual(stage.pillLabelForTesting, "⇧⌘S")
        // The key shows for 0.41 s, then the receipt replaces it. A busy machine draws that frame late, so wait for it.
        let deadline = Date().addingTimeInterval(5)
        while stage.statusForTesting != .done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(stage.statusForTesting, .done)
        XCTAssertNil(stage.pillLabelForTesting)
    }

    func testUnrelatedCommandsAndWaitsDoNotAttachToTheLastVisibleCursor() {
        let stage = CursorStage(client: UUID().uuidString)
        defer { stage.shutdown() }
        stage.moveCursor(to: .init(x: 300, y: 300), in: nil)
        stage.waitUntilIdleForTesting()
        let other = CursorEventTarget(windowID: 456, pid: 987)
        stage.callStarted(target: other)
        RunLoop.main.run(until: Date().addingTimeInterval(0.42))
        XCTAssertNil(stage.statusForTesting)
        stage.showLabel("File › Save", target: other)
        stage.callEnded(outcome: .done, target: other)
        XCTAssertNil(stage.statusForTesting)
        XCTAssertNil(stage.pillLabelForTesting)
    }

    func testMenuRequiresOneUnambiguousDestination() {
        func window(_ id: Int, _ pid: Int, layer: Int = 0) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer]
        }
        let windows = [window(4, 101), window(5, 102), window(6, 102, layer: 3)]
        XCTAssertEqual(CursorEventTarget.menuWindow(pid: 102, windows: windows), 5)
        XCTAssertNil(CursorEventTarget.menuWindow(pid: 103, windows: windows))
        XCTAssertNil(CursorEventTarget.menuWindow(pid: 102, windows: windows + [window(7, 102)]))
    }

    func testParallelNameAndNumberFollowOnlyVisibleAgents() {
        SoftwareCursorOverlay.reset()
        defer { SoftwareCursorOverlay.reset() }
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_NAME": "Studio",
                                              "OPEN_COMPUTER_USE_CURSOR_LABEL": "1",
                                              "OPEN_COMPUTER_USE_CURSOR_SPEED": "instant"]) {
            let one = SoftwareCursorOverlay.stage(for: UUID().uuidString)
            let two = SoftwareCursorOverlay.stage(for: UUID().uuidString)
            one.moveCursor(to: CGPoint(x: 200, y: 200), in: nil)
            XCTAssertEqual(one.currentAgentName, "Studio")
            XCTAssertNil(one.numberForTesting)
            two.moveCursor(to: CGPoint(x: 250, y: 280), in: nil)
            XCTAssertEqual(one.numberForTesting, 1)
            XCTAssertEqual(two.currentAgentName, "Studio 2")
            one.reset()
            XCTAssertNil(two.numberForTesting)
            XCTAssertEqual(two.currentAgentName, "Studio")
        }
    }

    func testRetargetDuringArrivalKeepsOpacityAndDoesNotRestartEntry() {
        let path = visualCursorPlanGlide(from: .init(x: 10, y: 12), to: .init(x: 215, y: 172),
            velocity: .zero, poseAngle: 0, screenFrame: nil, dragging: false, changesDisplay: false, route: nil,
            at: 1, speed: 1, queuedBehind: 0, fadesIn: true)
        let t = 1 + 0.1 * path.duration
        let changed = visualCursorRetargetGlide(path, to: .init(x: 238, y: 213), at: t, poseAngle: 0, speed: 1)
        XCTAssertEqual(path.alpha(at: t), changed.alpha(at: t), accuracy: 1e-6)
        XCTAssertEqual(changed.alpha(at: path.endTime), 1, accuracy: 1e-6)
        XCTAssertEqual(path.point(at: t), changed.point(at: t))
    }

    func testAReadFinishesWaitingAndLetsTheCursorHide() {
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_IDLE_HIDE_SECONDS": "0.53",
                                              "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "1",
                                              "OPEN_COMPUTER_USE_CURSOR_MOTION": "reduced"]) {
            let stage = CursorStage(client: UUID().uuidString)
            defer { stage.shutdown() }
            stage.moveCursor(to: CGPoint(x: 280, y: 240), in: nil)
            stage.callStarted()
            RunLoop.main.run(until: Date().addingTimeInterval(0.41))
            XCTAssertEqual(stage.statusForTesting, .thinking)
            stage.callEnded(outcome: nil)
            XCTAssertNotNil(stage.hideTimer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.67))
            XCTAssertFalse(stage.isVisible)
        }
    }

    func testEarlyFeedbackCompletionCannotEraseAReceipt() {
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_IDLE_HIDE_SECONDS": "0.2",
                                              "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "1",
                                              "OPEN_COMPUTER_USE_CURSOR_MOTION": "reduced"]) {
            let stage = CursorStage(client: UUID().uuidString)
            defer { stage.shutdown() }
            let point = CGPoint(x: 300, y: 300)
            stage.moveCursor(to: point, in: nil)
            stage.beginFeedback(.typing, at: point, in: nil)
            stage.endFeedback(.typing, at: point, in: nil)
            stage.callEnded(outcome: .failed)
            RunLoop.main.run(until: Date().addingTimeInterval(0.63))
            XCTAssertTrue(stage.isVisible)
            XCTAssertEqual(stage.statusForTesting, .failed)
        }
    }

    func testInterruptedTypingReversesWithoutABlankFrame() {
        var typing = CursorTypingTransition()
        typing.update(typing: true, at: 0, duration: 0.2)
        typing.update(typing: true, at: 0.1, duration: 0.2)
        XCTAssertEqual(typing.value, 0.5, accuracy: 1e-6)
        typing.update(typing: false, at: 0.1, duration: 0.2)
        XCTAssertEqual(typing.value, 0.5, accuracy: 1e-6)
        typing.update(typing: false, at: 0.21, duration: 0.2)
        XCTAssertFalse(typing.isMoving)
        XCTAssertEqual(typing.value, 0)
        typing.update(typing: true, at: 0.3, duration: 0)
        XCTAssertEqual(typing.value, 1)
        XCTAssertFalse(typing.isMoving)
        for t in 0...100 {
            let frame = PureCursorLook.typingMorph(blend: CGFloat(t) / 100)
            XCTAssertGreaterThanOrEqual(max(frame.arrowAlpha, frame.beamAlpha), 0.65)
        }
    }

    func testRetirementNeverBrightensADimmedCursor() {
        let fade = CursorRetirement(start: 30, opacity: PureCursorLook.restAlpha)
        var previous = PureCursorLook.restAlpha
        for i in 0...25 {
            let alpha = fade.alpha(at: 30 + Double(i) / 120)
            XCTAssertLessThanOrEqual(alpha, previous)
            previous = alpha
        }
        XCTAssertEqual(previous, 0)
    }

    func testReducedMotionAndSolidMaterialUseStillLegiblePixels() throws {
        let appearance = CursorAppearance(reducedMotion: true, reducedTransparency: true, highContrast: true)
        for scale: CGFloat in [1, 2] {
            for kind: CursorStatus in [.thinking, .failed, .done, .delivered, .hovering, .pressing, .uncertain] {
                func rendered(_ age: Double) throws -> Data {
                    let rep = try XCTUnwrap(SoftwareCursorOverlay.snapshotForTesting(
                        name: "Studio", status: .init(kind: kind, age: age), scale: scale,
                        keyLabel: "⇧⌘S", appearance: appearance))
                    let image = try XCTUnwrap(rep.cgImage)
                    let data = try XCTUnwrap(image.dataProvider?.data)
                    return data as Data
                }
                let early = try rendered(0.04), late = try rendered(0.36)
                XCTAssertEqual(early, late, "Reduce Motion must remain still during \(kind)")
                XCTAssertGreaterThan(early.filter { $0 == 255 }.count, 80)
            }
        }
    }

    func testFreshTargetRetiresOldRipple() throws {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .pure
        defer { SoftwareCursorGlyphRenderer.style = saved }
        let stage = CursorStage(client: UUID().uuidString)
        defer { stage.shutdown() }
        let screen = try XCTUnwrap(NSScreen.main).frame
        let point = CGPoint(x: screen.midX, y: screen.midY)
        stage.moveCursor(to: point, in: nil)
        stage.waitUntilIdleForTesting()
        stage.pulseClick(at: point, clickCount: 1, mouseButton: .left, in: nil)
        stage.waitUntilIdleForTesting()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertNotNil(stage.clickRingProgressForTesting)
        }
        stage.moveCursor(to: CGPoint(x: point.x + 120, y: point.y), in: nil)
        stage.waitUntilIdleForTesting()
        XCTAssertNil(stage.rippleOffsetForTesting)
        XCTAssertNil(stage.clickRingProgressForTesting)
    }

    func testOrderingACostlyFirstPanelDoesNotConsumeTheArrival() {
        var glide = visualCursorPlanGlide(from: .init(x: 125, y: 58), to: .init(x: 52, y: 103),
            velocity: .zero, poseAngle: 0, screenFrame: nil, dragging: false, changesDisplay: false, route: nil,
            at: 4, speed: 1, queuedBehind: 0, fadesIn: true)
        glide.presented(at: 4.5)
        XCTAssertEqual(glide.alpha(at: 4.5), 0)
        XCTAssertEqual(glide.point(at: 4.5), glide.start)
        XCTAssertEqual(glide.point(at: glide.endTime), glide.end)
        XCTAssertEqual(glide.alpha(at: glide.endTime), 1)
    }

    func testTheTagVanishesBeforeTheArrowRetires() {
        let dim = CursorRest(start: 2)
        XCTAssertEqual(dim.frame(at: 2).caption, 1)
        XCTAssertEqual(dim.frame(at: 2.3).caption, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(dim.frame(at: 2.3).arrow, PureCursorLook.restAlpha)
        XCTAssertEqual(dim.frame(at: 2.4).arrow, PureCursorLook.restAlpha, accuracy: 1e-6)
    }

    func testWaitingToVerifiedKeepsOneSurfaceAndReversesSmoothly() {
        var motion = CursorCaption.Motion()
        motion.update(mark: .waiting, at: 0, reduced: false)
        XCTAssertEqual(motion.width, 0)
        motion.update(mark: .waiting, at: 0.3, reduced: false)
        XCTAssertEqual(motion.width, 24)
        motion.update(mark: nil, at: 0.31, reduced: false)
        motion.update(mark: .verified, at: 0.31, reduced: false)
        XCTAssertEqual(motion.width, 24, "No one-frame collapse between two action marks")
        motion.update(mark: .key("⇧⌘S"), at: 0.5, reduced: false)
        motion.update(mark: .key("⇧⌘S"), at: 0.6, reduced: false)
        XCTAssertGreaterThan(motion.width, 24)
        let prior = motion.width
        motion.update(mark: .verified, at: 0.6, reduced: false)
        XCTAssertEqual(motion.width, prior)
        motion.update(mark: nil, at: 0.7, reduced: true)
        XCTAssertFalse(motion.isMoving)
        XCTAssertEqual(motion.width, 0)
    }

    func testNearbyAgentsUseDifferentSidesAndReleaseTheirSpace() throws {
        SoftwareCursorOverlay.reset()
        defer { SoftwareCursorOverlay.reset() }
        let screen = try XCTUnwrap(NSScreen.main).frame
        let point = CGPoint(x: screen.midX, y: screen.midY)
        try RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_NAME": "Studio",
                                              "OPEN_COMPUTER_USE_CURSOR_LABEL": "1",
                                                 "OPEN_COMPUTER_USE_CURSOR_SPEED": "instant"]) {
            let first = SoftwareCursorOverlay.stage(for: UUID().uuidString)
            let second = SoftwareCursorOverlay.stage(for: UUID().uuidString)
            first.moveCursor(to: point, in: nil)
            second.moveCursor(to: point, in: nil)
            let tip = SoftwareCursorPanelMetrics.tipAnchor
            let viewport = CGRect(origin: .zero, size: SoftwareCursorPanelMetrics.size)
            let other = second.captionExclusionsForTesting
            XCTAssertFalse(other.isEmpty)
            let placement = try XCTUnwrap(CursorCaption.place(tip: tip, pointerSize: 16.15, width: 75, height: 18,
                                                            viewport: viewport, target: nil, reserved: other))
            XCTAssertTrue(placement.onLeft)
            XCTAssertTrue(other.allSatisfy { !placement.frame.intersects($0) })
            first.reset()
            XCTAssertTrue(second.captionExclusionsForTesting.isEmpty)
        }
    }

    func testEvictionReclaimsUnusedStagesWithoutOrphaningNewClients() {
        SoftwareCursorOverlay.reset()
        let id = UUID().uuidString
        let reserved = SoftwareCursorOverlay.stage(for: id)
        weak var unused: CursorStage?
        autoreleasepool {
            unused = SoftwareCursorOverlay.stage(for: UUID().uuidString)
        }
        for _ in 0..<18 { _ = SoftwareCursorOverlay.stage(for: UUID().uuidString) }
        XCTAssertNil(unused, "Unreferenced inactive clients should be recycled")
        XCTAssertTrue(SoftwareCursorOverlay.stage(for: id) === reserved, "Client must keep its original cursor")
    }
}
