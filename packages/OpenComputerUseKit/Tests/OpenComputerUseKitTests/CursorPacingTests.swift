import AppKit
import XCTest
@testable import OpenComputerUseKit

@MainActor
final class CursorPacingTests: XCTestCase {
    /// Queue the same 12 contacts without posting any real input. A burst can accelerate
    /// but must never omit a target, paint a receipt first or leave a stale ring behind.
    func testBurstRetainsEveryContactBeforeTheFinalReceipt() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Requires animated pulses")
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let stage = CursorStage(client: UUID().uuidString)
        let points = (0..<12).map { i in
            CGPoint(x: screen.midX + CGFloat(i % 4) * 55 - 98, y: screen.midY + CGFloat(i / 4) * 64 - 72)
        }
        var contacts: [CGPoint] = []
        defer { SoftwareCursorOverlay.frameObserverForTesting = nil; stage.shutdown() }
        SoftwareCursorOverlay.frameObserverForTesting = { _, frame, press in
            if press > 0, points.contains(frame.tipPosition),
               contacts.last != frame.tipPosition { contacts.append(frame.tipPosition) }
        }
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_SPEED": "4",
                                              "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "1",
                                              "OPEN_COMPUTER_USE_CURSOR_NAME": "Studio"]) {
            stage.moveCursor(to: CGPoint(x: screen.midX, y: screen.midY), in: nil)
            stage.waitUntilIdleForTesting()
            let start = CACurrentMediaTime()
            for point in points {
                stage.moveCursor(to: point, in: nil)
                stage.pulseClick(at: point, clickCount: 1, mouseButton: .left, in: nil)
            }
            stage.callEnded(outcome: .done)
            stage.waitUntilIdleForTesting(timeout: 7)
            let elapsed = CACurrentMediaTime() - start
            print("Cursor presentation burst: \(contacts.count)/\(points.count), \(elapsed) s")
            XCTAssertEqual(contacts, points)
            XCTAssertFalse(stage.isBusy)
            XCTAssertEqual(stage.statusForTesting, .done)
            XCTAssertEqual(stage.drawnTipForTesting?.x ?? -1, points.last!.x, accuracy: 1)
            XCTAssertEqual(stage.drawnTipForTesting?.y ?? -1, points.last!.y, accuracy: 1)
        }
    }

    func testQueuedPressSurvivesItsFirstFrameArrivingAfterItsDeadline() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Requires animated pulses")
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        let stage = CursorStage(client: UUID().uuidString)
        let point = CGPoint(x: screen.midX, y: screen.midY)
        var depth: CGFloat = 0
        defer {
            SoftwareCursorOverlay.frameObserverForTesting = nil
            SoftwareCursorGlyphRenderer.style = saved
            stage.shutdown()
        }
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_SPEED": "4",
                                              "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "1"]) {
            stage.moveCursor(to: point, in: nil)
            stage.waitUntilIdleForTesting()
            SoftwareCursorOverlay.frameObserverForTesting = { _, frame, press in
                if frame.tipPosition == point { depth = max(depth, press) }
            }
            stage.pulseClick(at: point, clickCount: 1, mouseButton: .left, in: nil)
            stage.callEnded(outcome: .done)
            XCTAssertEqual(depth, 0)
            // Deliberately stall the main actor before either frame clock can deliver the first press.
            Thread.sleep(forTimeInterval: 0.28)
            stage.waitUntilIdleForTesting()
            XCTAssertGreaterThan(depth, 0.2)
            XCTAssertEqual(stage.statusForTesting, .done)
        }
    }

    func testCodexRetargetKeepsTheArrivalClockAndCarriesMomentum() throws {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        defer { SoftwareCursorGlyphRenderer.style = saved }
        let bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        let start = CGPoint(x: 240, y: 430)
        let end = CGPoint(x: 1150, y: 510)
        let original = visualCursorPlanGlide(from: start, to: end, velocity: .zero, poseAngle: 0,
            screenFrame: bounds, dragging: false, changesDisplay: false, route: nil,
            at: 1, speed: 1, queuedBehind: 0, fadesIn: false)
        let now = original.startTime + 0.27 * original.duration
        let moved = CGPoint(x: end.x - 42, y: end.y + 38)
        let redirected = visualCursorRetargetGlide(original, to: moved, at: now, poseAngle: 0, speed: 1, bounds: bounds)
        XCTAssertNotNil(redirected.codexMotion)
        XCTAssertEqual(redirected.start, original.point(at: now))
        XCTAssertEqual(redirected.endTime, original.endTime, accuracy: 0.001)
        XCTAssertEqual(redirected.point(at: redirected.endTime), moved)
        let before = original.velocity(at: now)
        let after = redirected.velocity(at: now)
        let speed = hypot(before.dx, before.dy)
        XCTAssertGreaterThan(speed, 30)
        XCTAssertGreaterThan((before.dx * after.dx + before.dy * after.dy) / (speed * hypot(after.dx, after.dy)), 0.98)
        XCTAssertEqual(hypot(after.dx, after.dy), speed, accuracy: 0.20 * speed)
        XCTAssertTrue(bounds.contains(redirected.point(at: redirected.endTime - 0.001)))
    }

    func testCodexLongGlidesSettleAcrossTheHalfTurnBoundary() {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        defer { SoftwareCursorGlyphRenderer.style = saved }
        for degrees: CGFloat in [-58, -51, -46, -41, -34] {
            let angle = degrees * .pi / 180
            let end = CGPoint(x: cos(angle) * 810, y: sin(angle) * 810)
            let glide = visualCursorPlanGlide(from: .zero, to: end, velocity: .zero, poseAngle: 0,
                screenFrame: nil, dragging: false, changesDisplay: false, route: nil,
                at: 0, speed: 1, queuedBehind: 0, fadesIn: false)
            var pose = CodexCursorPose()
            var previous: CGFloat = 0
            var bank: CGFloat = 0
            for frame in 0...180 {
                let time = Double(frame) / 120
                let travel = pose.advance(glide: time < glide.endTime ? glide : nil, at: time, dt: 1 / 120)
                if time > glide.duration * 0.52 {
                    let delta = CursorPoseDynamics.normalize(travel.tilt - previous)
                    XCTAssertLessThan(abs(delta), 0.45, "heading jumps near the landing for \(degrees)°")
                }
                bank = max(bank, abs(travel.tilt))
                previous = travel.tilt
            }
            XCTAssertGreaterThan(bank, 2, "the long path should bank through the turn")
            XCTAssertEqual(previous, 0, accuracy: 0.001)
            XCTAssertTrue(pose.settled)
        }
    }

    func testArrivalIncludesIntermediatePresentationFrames() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Requires animated motion")
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let point = CGPoint(x: screen.midX, y: screen.midY)
        let stage = CursorStage(client: UUID().uuidString)
        var samples: [CGPoint] = []
        let start = CACurrentMediaTime()
        defer { SoftwareCursorOverlay.frameObserverForTesting = nil; stage.shutdown() }
        SoftwareCursorOverlay.frameObserverForTesting = { _, frame, _ in samples.append(frame.tipPosition) }
        stage.moveCursor(to: point, in: nil)
        let submitted = CACurrentMediaTime()
        stage.waitUntilIdleForTesting()
        let elapsed = CACurrentMediaTime() - submitted
        print("First overlay setup \(submitted - start) s, glide \(elapsed) s, samples \(samples.count)")
        let first = try XCTUnwrap(samples.first)
        XCTAssertNotEqual(first, point)
        XCTAssertTrue(samples.contains { $0 != first && $0 != point })
        XCTAssertEqual(samples.last, point)
    }

    func testOneHostCoversAnEntireGlideEvenAtDisplayEdges() {
        let geometry = CursorWindowGeometry(windowSize: SoftwareCursorPanelMetrics.size,
                                            tipAnchor: SoftwareCursorPanelMetrics.tipAnchor)
        let display = CGRect(x: -1728, y: 120, width: 1728, height: 1117)
        let center = CGPoint(x: display.midX, y: display.midY)
        let targets = [CGPoint(x: center.x + 68, y: center.y - 68), CGPoint(x: -1727, y: 121),
                       CGPoint(x: -1727, y: 1236), CGPoint(x: -1, y: 1236), CGPoint(x: -1, y: 121)]
        for (index, target) in targets.enumerated() {
            let glide = visualCursorPlanGlide(from: center, to: target, velocity: .zero, poseAngle: 0,
                screenFrame: display, dragging: false, changesDisplay: false, route: nil, at: 1,
                speed: 1, queuedBehind: 0, fadesIn: false)
            let path = geometry.coverage(of: glide)
            let first = CGRect(origin: geometry.origin(forTipPosition: center), size: geometry.windowSize)
            let host = geometry.canvas(current: .zero, glyph: first, route: path, display: display, tracking: false)
            XCTAssertTrue(display.contains(host))
            if index == 0 {
                XCTAssertLessThan(host.width * host.height, display.width * display.height * 0.18)
            }
            for frame in 0...120 {
                let position = glide.point(at: 1 + glide.duration * Double(frame) / 120)
                let origin = geometry.origin(forTipPosition: position)
                let snapped = CGPoint(x: origin.x.rounded(), y: origin.y.rounded())
                let glyph = CGRect(origin: snapped, size: geometry.windowSize)
                XCTAssertTrue(host.contains(glyph.intersection(display)))
                XCTAssertEqual(geometry.canvas(current: host, glyph: glyph, route: path,
                                               display: display, tracking: false), host)
                XCTAssertEqual(geometry.canvas(current: host, glyph: glyph, route: nil,
                                               display: display, tracking: false), host)
            }
        }
    }

    func testHostRemainsStillBetweenTheFirstAndLastMovingFrames() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Requires animated motion")
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let stage = CursorStage(client: UUID().uuidString)
        defer { SoftwareCursorOverlay.frameObserverForTesting = nil; stage.shutdown() }
        let start = CGPoint(x: screen.minX + 80, y: screen.minY + 120)
        let end = CGPoint(x: screen.maxX - 40, y: screen.maxY - 100)
        stage.moveCursor(to: start, in: nil)
        stage.waitUntilIdleForTesting()
        stage.moveCursor(to: end, in: nil)
        let host = try XCTUnwrap(stage.overlayPanelForTesting?.frame)
        var frames: [CGRect] = []
        SoftwareCursorOverlay.frameObserverForTesting = { _, _, _ in
            if let frame = stage.overlayPanelForTesting?.frame { frames.append(frame) }
        }
        stage.waitUntilIdleForTesting()
        XCTAssertGreaterThan(frames.count, 1)
        XCTAssertTrue(frames.allSatisfy { $0 == host }, "A single glide should move only the view")
        let actual = try XCTUnwrap(stage.drawnTipForTesting)
        XCTAssertEqual(actual.x, end.x, accuracy: 1)
        XCTAssertEqual(actual.y, end.y, accuracy: 1)
    }
}
