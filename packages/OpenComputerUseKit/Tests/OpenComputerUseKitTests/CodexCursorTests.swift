import AppKit
import XCTest
@testable import OpenComputerUseKit

@MainActor
final class CodexCursorTests: XCTestCase {
    func testScootAndPathUseSeparateSpringsAndKeepContact() throws {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        defer { SoftwareCursorGlyphRenderer.style = saved }
        for distance: CGFloat in [20, 195, 196, 197, 360, 920] {
            let glide = visualCursorPlanGlide(from: .zero, to: CGPoint(x: distance, y: 0),
                velocity: .zero, poseAngle: 0, screenFrame: nil, dragging: false, changesDisplay: false,
                route: nil, at: 0, speed: 1, queuedBehind: 0, fadesIn: false)
            let motion = try XCTUnwrap(glide.codexMotion)
            XCTAssertEqual(motion.scoot, distance <= 196)
            if motion.scoot { XCTAssertEqual(glide.duration, 0.181, accuracy: 0.002) }
            var state = CodexCursorPose()
            var previous: CGFloat = 0
            var stretch: CGFloat = 0
            for i in 0...240 {
                let t = Double(i) / 120
                let p = glide.progress(at: t)
                XCTAssertGreaterThanOrEqual(p, previous)
                previous = p
                let travel = state.advance(glide: t < glide.endTime ? glide : nil, at: t, dt: 1 / 120)
                stretch = max(stretch, travel.stretch)
                let point = glide.point(at: t)
                let mapped = point.applying(travel.transform(around: point))
                XCTAssertEqual(point.x, mapped.x, accuracy: 0.001)
                XCTAssertEqual(point.y, mapped.y, accuracy: 0.001)
            }
            XCTAssertEqual(glide.point(at: glide.endTime), glide.end)
            XCTAssertTrue(state.settled)
            if motion.scoot { XCTAssertGreaterThan(stretch, 0.24) }
        }
    }

    func testTravelHasNoSharpTurnsAndStaysOnTheDisplays() {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        defer { SoftwareCursorGlyphRenderer.style = saved }
        for scenario in CursorMotionFilmstripTests.scenarios {
            let frames = CursorMotionFilmstripTests.simulate(scenario)
            let m = CursorMotionFilmstripTests.metrics(scenario, frames)
            XCTAssertFalse(m.leftDisplays, scenario.name)
            XCTAssertLessThan(m.worstTurnDegrees, 20, scenario.name)
        }
    }

    func testPressReleasesAfterFiftyMillisecondsWithoutLosingMomentum() {
        XCTAssertEqual(CodexCursorMotion.press(at: 0), 0)
        XCTAssertEqual(1 - 0.30 * CodexCursorMotion.press(at: 0.05), 0.914, accuracy: 0.01)
        XCTAssertEqual(1 - 0.30 * CodexCursorMotion.press(at: 0.08), 0.88, accuracy: 0.01)
        XCTAssertLessThan(CodexCursorMotion.press(at: 0.3), 0.01)
        XCTAssertGreaterThan(CodexCursorMotion.press(at: 0.18, count: 2), CodexCursorMotion.press(at: 0.18))
    }

    func testRetinaSilhouetteAndDimmingField() throws {
        let saved = SoftwareCursorGlyphRenderer.style
        defer { SoftwareCursorGlyphRenderer.style = saved }
        var baseline: [Int] = []
        for style in [SoftwareCursorGlyphRenderer.Style.pure, .codex] {
            SoftwareCursorGlyphRenderer.style = style
            let w = 310, h = 234
            let c = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            defer { NSGraphicsContext.restoreGraphicsState() }
            c.scaleBy(x: 2, y: 2)
            let background = CursorGlass.gradient([(0, 0x59595D, 1), (1, 0x2D2C31, 1)])
            CursorGlass.paint(background, from: CGPoint(x: 32, y: 88), to: CGPoint(x: 120, y: 10), in: c)
            c.setFillColor(CursorGlass.color(0xFFFFFF, 0.24))
            for y in [28, 66] { c.fill(CGRect(x: 0, y: y, width: 155, height: 2)) }
            let label = NSAttributedString(string: "Disconnect", attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .medium), .foregroundColor: NSColor.white])
            label.draw(at: CGPoint(x: (155 - label.size().width) / 2, y: 47 - label.size().height / 2))
            let anchor = SoftwareCursorGlyphMetrics.tipAnchor
            let rect = CGRect(origin: CGPoint(x: 73.9 - anchor.x, y: 52.6 - anchor.y), size: SoftwareCursorGlyphMetrics.windowSize)
            SoftwareCursorGlyphRenderer.draw(in: rect, context: c,
                state: .init(rotation: 0, cursorBodyOffset: .zero, fogOffset: .zero, fogOpacity: 0, fogScale: 1, clickProgress: 0),
                presentation: .init(pointerScale: 1))
            if let path = ProcessInfo.processInfo.environment["GODSPEED_SCENES"] {
                let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(c.makeImage()))
                let url = URL(fileURLWithPath: path).appendingPathComponent("pointer-\(style.rawValue).png")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
            }
            let pixels = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
            func green(_ x: Int, _ y: Int) -> Int { Int(pixels[4 * (y * w + x) + 1]) }
            let samples = (125...162).flatMap { y in (144...181).map { x in green(x, y) } }
            if style == .pure { baseline = samples; continue }
            // Both modes have the same silhouette and highlights. Only the ambient field differs.
            // Isolate the arrow from the white text directly underneath it.
            let highlights = zip(samples, baseline).enumerated().filter { i, pair in
                let y = 125 + i / 38
                return (y < 130 || y > 151) && pair.1 > 190
            }.map { $0.element }
            XCTAssertGreaterThan(highlights.count, 8)
            XCTAssertTrue(highlights.allSatisfy { abs($0.0 - $0.1) <= 35 })
            XCTAssertTrue(zip(samples, baseline).contains { $0.1 - $0.0 > 15 })
            XCTAssertLessThan(green(148, 159), 90)
            XCTAssertFalse(SoftwareCursorGlyphRenderer.usesBackdrop(lensEnabled: true))
        }
    }
}
