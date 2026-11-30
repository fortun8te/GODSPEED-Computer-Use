import AppKit
import XCTest
@testable import OpenComputerUseKit

/// Plays a tour with the real overlay on the main display (display link, panel, frame clock) and records every
/// frame it actually draws. Opt-in because it shows a cursor on screen: `GODSPEED_CURSOR_LIVE=<dir>` writes
/// `live-frames.json` and `live-metrics.json` there. Posts no input events and touches no app.
final class CursorLiveMotionTests: XCTestCase {
    struct Sample: Codable { let t: Double; let x: Double; let y: Double; let rotation: Double; let press: Double }

    struct Report: Codable {
        var frames: Int
        var medianFrameMs: Double
        var p99FrameMs: Double
        /// Frames that took more than 1.5x the median while the cursor was moving.
        var hitches: Int
        var worstSpeedJump: Double
        var worstTurnDegrees: Double
        var maxLeanDegrees: Double
        var landingErrorPoints: Double
        /// Main-thread cost per frame-clock tick and per cursor redraw.
        var p50TickMs: Double = 0
        var p99TickMs: Double = 0
        var draws: Int = 0
        var p50DrawMs: Double = 0
        var p99DrawMs: Double = 0
        /// Moving frames whose gap exceeded 1.5 refresh periods of the cursor's display.
        var droppedFrames: Int = 0
        var refreshHz: Double = 0
        /// Unevenness of motion: median over glides of the per-glide p95 |step - smooth step| / smooth step.
        var stepJitter: Double = 0
    }

    @MainActor
    func testLiveTourOnTheRealOverlay() throws {
        guard let dir = ProcessInfo.processInfo.environment["GODSPEED_CURSOR_LIVE"] else { throw XCTSkip("live demo only") }
        guard let screen = NSScreen.main?.frame, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            throw XCTSkip("needs a display with Reduce Motion off")
        }
        _ = NSApplication.shared
        setenv("OPEN_COMPUTER_USE_VISUAL_CURSOR", "1", 1)
        setenv("OPEN_COMPUTER_USE_CURSOR_FLOAT", "1", 1)
        defer {
            SoftwareCursorOverlay.frameObserverForTesting = nil
            SoftwareCursorOverlay.reset()
            unsetenv("OPEN_COMPUTER_USE_CURSOR_FLOAT")
        }
        var samples: [Sample] = []
        var tickCosts: [Double] = [], drawCosts: [Double] = []
        SoftwareCursorOverlay.tickCostObserverForTesting = { tickCosts.append($0 * 1000) }
        SoftwareCursorOverlay.drawCostObserverForTesting = { drawCosts.append($0 * 1000) }
        defer {
            SoftwareCursorOverlay.tickCostObserverForTesting = nil
            SoftwareCursorOverlay.drawCostObserverForTesting = nil
        }
        SoftwareCursorOverlay.frameObserverForTesting = { time, state, press in
            samples.append(Sample(t: time, x: state.tipPosition.x, y: state.tipPosition.y, rotation: state.rotation, press: press))
        }
        func at(_ fx: CGFloat, _ fy: CGFloat) -> CGPoint {
            CGPoint(x: screen.minX + screen.width * fx, y: screen.minY + screen.height * fy)
        }
        let stops = [at(0.30, 0.55), at(0.78, 0.78), at(0.50, 0.40), at(0.53, 0.37), at(0.08, 0.985), at(0.86, 0.17), at(0.25, 0.60)]
        SoftwareCursorOverlay.settle(at: at(0.5, 0.5), in: nil)
        SoftwareCursorOverlay.waitUntilIdleForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        for stop in stops {
            SoftwareCursorOverlay.moveCursor(to: stop, in: nil)
            SoftwareCursorOverlay.pulseClick(at: stop, clickCount: 1, mouseButton: .left, in: nil)
            SoftwareCursorOverlay.waitUntilIdleForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        }
        let last = try XCTUnwrap(samples.last)
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(samples).write(to: folder.appendingPathComponent("live-frames.json"))

        let intervals = zip(samples, samples.dropFirst()).map { ($1.t - $0.t) * 1000 }.filter { $0 > 0 }.sorted()
        let median = intervals[intervals.count / 2]
        var hitches = 0, jump = 0.0, turn = 0.0, peak = 1.0
        var speeds: [Double] = []
        for (a, b) in zip(samples, samples.dropFirst()) where b.t > a.t {
            speeds.append(hypot(b.x - a.x, b.y - a.y) / (b.t - a.t))
            if hypot(b.x - a.x, b.y - a.y) > 1, (b.t - a.t) * 1000 > median * 1.5 { hitches += 1 }
        }
        peak = max(speeds.max() ?? 1, 1)
        for (a, b) in zip(speeds, speeds.dropFirst()) { jump = max(jump, abs(b - a) / peak) }
        for i in 2..<samples.count {
            let ax = samples[i - 1].x - samples[i - 2].x, ay = samples[i - 1].y - samples[i - 2].y
            let bx = samples[i].x - samples[i - 1].x, by = samples[i].y - samples[i - 1].y
            guard hypot(ax, ay) > 2, hypot(bx, by) > 2 else { continue }
            turn = max(turn, abs(Double(CursorPoseDynamics.normalize(CGFloat(atan2(by, bx) - atan2(ay, ax))))) * 180 / .pi)
        }
        let report0 = Report(
            frames: samples.count, medianFrameMs: median, p99FrameMs: intervals[Int(Double(intervals.count - 1) * 0.99)],
            hitches: hitches, worstSpeedJump: jump, worstTurnDegrees: turn,
            maxLeanDegrees: samples.map { abs($0.rotation) }.max()! * 180 / .pi,
            landingErrorPoints: hypot(last.x - stops.last!.x, last.y - stops.last!.y)
        )
        func pct(_ values: [Double], _ q: Double) -> Double {
            let sorted = values.sorted()
            return sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * q)]
        }
        var report = report0
        let hz = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        report.refreshHz = hz
        report.p50TickMs = pct(tickCosts, 0.5)
        report.p99TickMs = pct(tickCosts, 0.99)
        report.draws = drawCosts.count
        report.p50DrawMs = pct(drawCosts, 0.5)
        report.p99DrawMs = pct(drawCosts, 0.99)
        report.droppedFrames = zip(samples, samples.dropFirst()).filter { a, b in
            hypot(b.x - a.x, b.y - a.y) > 0.5 && (b.t - a.t) > 1.5 / hz
        }.count
        // Per frame step length versus the average of its neighbours: a smooth ease changes slowly, a
        // stutter (late frame then a catch-up jump) shows as a large relative difference.
        var jitters: [Double] = []
        if samples.count > 3 {
            for i in 1..<(samples.count - 1) {
                let a = samples[i - 1], b = samples[i], c = samples[i + 1]
                let s1 = hypot(b.x - a.x, b.y - a.y), s2 = hypot(c.x - b.x, c.y - b.y)
                guard s1 > 2, s2 > 2 else { continue }
                jitters.append(abs(s2 - s1) / ((s1 + s2) / 2))
            }
        }
        report.stepJitter = pct(jitters, 0.95)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: folder.appendingPathComponent("live-metrics.json"))
        XCTAssertLessThan(report.landingErrorPoints, 0.5)
        XCTAssertLessThan(report.worstTurnDegrees, 25)
    }
}
