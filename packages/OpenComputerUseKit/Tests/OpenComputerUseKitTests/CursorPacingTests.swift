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
        SoftwareCursorOverlay.frameObserverForTesting = { _, frame, _ in
            if stage.clickRingProgressForTesting != nil, points.contains(frame.tipPosition),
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
