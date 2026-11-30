import AppKit
import XCTest
@testable import OpenComputerUseKit

/// The cursor is PURE's menu-bar pointer (MenuCursor art): a soft pink-to-red rounded triangle, no outline.
/// These tests pin the art against PURE's own file and every state's parameters and timings.
final class PureCursorTests: XCTestCase {
    private static let fixture: URL = {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        return url.appendingPathComponent("Fixtures/pure-menu-cursor@3x.png")
    }()

    private struct Bitmap {
        let width: Int, height: Int
        var pixels: [UInt8]
        /// Un-premultiplied RGBA at (x, y), y from the top.
        func rgba(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double, a: Double) {
            let i = (y * width + x) * 4
            let a = Double(pixels[i + 3])
            guard a > 0 else { return (0, 0, 0, 0) }
            return (Double(pixels[i]) * 255 / a, Double(pixels[i + 1]) * 255 / a, Double(pixels[i + 2]) * 255 / a, a)
        }
    }

    private func bitmap(width: Int, height: Int, background: CGColor? = nil, _ draw: (CGContext) -> Void) throws -> Bitmap {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            if let background {
                context.setFillColor(background)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            draw(context)
        }
        return Bitmap(width: width, height: height, pixels: pixels)
    }

    private func reference() throws -> Bitmap {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(Self.fixture as CFURL, nil), "PURE's menu cursor fixture is missing")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return try bitmap(width: image.width, height: image.height) {
            $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
    }

    /// The arrow alone, with the art's square filling 54 px, as PURE's @3x file does.
    private func rendered() throws -> Bitmap {
        try bitmap(width: 54, height: 54) { context in
            PureCursorArt.drawArrow(in: CGRect(x: 0, y: 0, width: 54, height: 54), context: context,
                                    pixelsPerPoint: 54 / PureCursorArt.side)
        }
    }

    func testArtMatchesPUREMenuCursorAt54Pixels() throws {
        let reference = try reference(), drawn = try rendered()
        XCTAssertEqual(reference.width, 54)
        // Shape: intersection over union of the opaque masks.
        var both = 0, either = 0
        for y in 0..<54 { for x in 0..<54 {
            let a = reference.rgba(x, y).a > 128, b = drawn.rgba(x, y).a > 128
            if a && b { both += 1 }
            if a || b { either += 1 }
        } }
        XCTAssertGreaterThanOrEqual(Double(both) / Double(either), 0.9, "the arrow's shape must match PURE's art")
        // Colour: deep pink-red at the tip, lighter through the centre, near white toward the bottom right.
        for (name, x, y) in [("tip", 7, 9), ("centre", 22, 20), ("bottom right", 38, 32)] {
            let want = reference.rgba(x, y), got = drawn.rgba(x, y)
            XCTAssertGreaterThan(got.a, 200, "\(name) is opaque")
            XCTAssertEqual(got.r, want.r, accuracy: 14, "\(name) red")
            XCTAssertEqual(got.g, want.g, accuracy: 14, "\(name) green")
            XCTAssertEqual(got.b, want.b, accuracy: 14, "\(name) blue")
        }
        XCTAssertLessThan(reference.rgba(7, 9).g, reference.rgba(38, 32).g - 80, "fixture sanity: the tip is the deep end")
    }

    /// Nothing but a soft dark shadow sits behind the arrow: no white copy, no rim, no outline.
    func testNoGhostOrOutlineAroundTheArrow() throws {
        XCTAssertEqual(PureCursorArt.shadowAlpha, 0.25, accuracy: 0.001)
        XCTAssertEqual(PureCursorArt.shadowBlur, 3, accuracy: 0.001)
        XCTAssertEqual(PureCursorArt.shadowOffsetY, 1, accuracy: 0.001)
        let reference = try reference()
        let grey = CGColor(srgbRed: 128 / 255, green: 128 / 255, blue: 128 / 255, alpha: 1)
        let drawn = try bitmap(width: 54, height: 54, background: grey) { context in
            PureCursorArt.drawArrow(in: CGRect(x: 0, y: 0, width: 54, height: 54), context: context,
                                    pixelsPerPoint: 54 / PureCursorArt.side)
        }
        let ppp = 54 / Double(PureCursorArt.side)
        // Distance (px) from each pixel to the art's opaque area, by brute force over this small image.
        var opaque: [(Int, Int)] = []
        for y in 0..<54 { for x in 0..<54 where reference.rgba(x, y).a > 128 { opaque.append((x, y)) } }
        var checked = 0
        for y in 27..<54 { for x in 27..<54 where reference.rgba(x, y).a < 5 {
            let distance = opaque.map { hypot(Double($0.0 - x), Double($0.1 - y)) }.min() ?? 99
            guard distance >= 1.5 else { continue }
            let p = drawn.rgba(x, y), value = (p.r + p.g + p.b) / 3
            XCTAssertLessThanOrEqual(value, 134, "no light ghost outside the arrow at (\(x), \(y))")
            XCTAssertGreaterThanOrEqual(value, 128 * 0.75 - 6, "no dark outline at (\(x), \(y))")
            if distance >= 3 * ppp {
                XCTAssertEqual(value, 128, accuracy: 6, "beyond the shadow the page is untouched at (\(x), \(y))")
            }
            checked += 1
        } }
        XCTAssertGreaterThan(checked, 100)
    }

    /// The arrow is a vector rasterized at the device's pixel size: one-pixel edges at 2x and 3x.
    func testEdgesAreCrispAtTwoAndThreeX() throws {
        for scale in [2.0, 3.0] {
            let px = Int((PureCursorArt.side * scale).rounded())
            let drawn = try bitmap(width: px, height: px) { context in
                PureCursorArt.drawArrow(in: CGRect(x: 0, y: 0, width: px, height: px), context: context,
                                        pixelsPerPoint: CGFloat(scale), shadow: false)
            }
            // Rows through the middle cross the left edge once: at most two partly covered pixels there.
            for row in stride(from: px / 4, to: px / 2, by: 2) {
                var partial = 0, x = 0
                while x < px, drawn.rgba(x, row).a < 245 {
                    if drawn.rgba(x, row).a > 10 { partial += 1 }
                    x += 1
                }
                XCTAssertLessThanOrEqual(partial, 2, "soft edge at \(scale)x, row \(row)")
            }
        }
    }

    func testCursorIsTwentyToTwentyTwoPointsTall() throws {
        XCTAssertGreaterThanOrEqual(PureCursorArt.side * 0.94, 20)
        XCTAssertLessThanOrEqual(PureCursorArt.side * 0.94, 22)
    }

    func testClickPressesWithinOneHundredSixtyMillisecondsAndRingIsThePointersPink() {
        XCTAssertLessThanOrEqual(visualCursorClickPulseDuration(speed: 1), 0.16)
        XCTAssertEqual(PureCursorLook.pressScale(press: 0), 1)
        XCTAssertEqual(PureCursorLook.pressScale(press: 1), 0.88, accuracy: 0.001)
        XCTAssertEqual(PureCursorLook.ringWidth, 1.25)
        XCTAssertEqual(PureCursorLook.ringColor, PureCursorLook.glowColor, "the pointer's pink")
    }

    /// A click is a wave, not one circle: three rings leave the tip one after another, each fainter and thinner,
    /// over a soft pulse, all gone by the end.
    func testClickIsAWaveOfThreeRingsOverAPulse() {
        XCTAssertEqual(PureCursorLook.ringDuration, 0.6, accuracy: 0.05)
        let start = PureCursorLook.waves(progress: 0)
        XCTAssertEqual(start.count, 3)
        XCTAssertGreaterThan(start[0].alpha, 0.4, "the first ring is there at once")
        XCTAssertEqual(start[1].alpha, 0, accuracy: 0.001, "the second ring has not left yet")
        let early = PureCursorLook.waves(progress: 0.25)
        XCTAssertGreaterThan(early[0].radius, early[1].radius, "staggered: the first ring is ahead")
        XCTAssertGreaterThan(early[1].alpha, 0, "the second ring has left by a quarter")
        for t in stride(from: 0.0, through: 1.0, by: 0.05) {
            let rings = PureCursorLook.waves(progress: CGFloat(t))
            XCTAssertGreaterThanOrEqual(rings[0].width, rings[2].width)
            for ring in rings { XCTAssertLessThanOrEqual(ring.alpha, 0.6) }
        }
        for ring in PureCursorLook.waves(progress: 1) { XCTAssertEqual(ring.alpha, 0, accuracy: 0.001) }
        var last = PureCursorLook.waves(progress: 0)[0].radius
        for step in 1...10 {
            let r = PureCursorLook.waves(progress: CGFloat(step) / 10)[0].radius
            XCTAssertGreaterThanOrEqual(r, last, "a ring only grows"); last = r
        }
        // Under the rings, a soft pink pulse from the tip; no stars or sparks (30 Nov 2026: "goofy").
        XCTAssertGreaterThan(PureCursorLook.pulse(progress: 0.1).alpha, 0.1)
        XCTAssertEqual(PureCursorLook.pulse(progress: 0.6).alpha, 0, accuracy: 0.001)
        XCTAssertGreaterThan(PureCursorLook.pulse(progress: 0.3).radius, PureCursorLook.pulse(progress: 0.05).radius)
    }

    func testHoverAndWaitingUseTheMenuBarGlow() {
        let glow = PureCursorLook.glowColor
        XCTAssertEqual(glow.red, 1, accuracy: 0.001)
        XCTAssertEqual(glow.green, 0.45, accuracy: 0.001)
        XCTAssertEqual(glow.blue, 0.6, accuracy: 0.001)
        XCTAssertEqual(PureCursorLook.glowBlur, 3.5 * PureCursorArt.side / 17, accuracy: 0.01, "PURE's 3.5 blur at cursor size")
        XCTAssertGreaterThanOrEqual(PureCursorLook.hoverGlowAlpha, 0.45)
        XCTAssertLessThanOrEqual(PureCursorLook.hoverGlowAlpha, 0.95)
        XCTAssertEqual(PureCursorLook.breathPeriod, 1.6, "PURE's pulse period")
        var opacities: [CGFloat] = [], glows: [CGFloat] = []
        for step in 0..<64 {
            let breath = PureCursorLook.breath(at: Double(step) * 1.6 / 64)
            opacities.append(breath.opacity); glows.append(breath.glowAlpha)
        }
        XCTAssertEqual(opacities.min()!, 0.86, accuracy: 0.005)
        XCTAssertEqual(opacities.max()!, 1, accuracy: 0.005)
        XCTAssertEqual(glows.min()!, 0.45, accuracy: 0.01)
        XCTAssertEqual(glows.max()!, 0.95, accuracy: 0.01)
    }

    /// Typing: the arrow morphs into a pink I-beam at the tip (the arrow shrinks away as the beam grows in), and the
    /// beam breathes instead of blinking hard.
    func testTypingMorphsTheArrowIntoAnIBeam() {
        let rest = PureCursorLook.typingMorph(blend: 0)
        XCTAssertEqual(rest.arrowAlpha, 1, accuracy: 0.001)
        XCTAssertEqual(rest.beamAlpha, 0, accuracy: 0.001)
        let full = PureCursorLook.typingMorph(blend: 1)
        XCTAssertEqual(full.arrowAlpha, 0, accuracy: 0.001, "the arrow is gone: it became the beam")
        XCTAssertEqual(full.beamAlpha, 1, accuracy: 0.001)
        XCTAssertEqual(full.beamScale, 1, accuracy: 0.001)
        let half = PureCursorLook.typingMorph(blend: 0.5)
        XCTAssertLessThan(half.arrowScaleX, 0.7, "the arrow squeezes sideways into the beam")
        XCTAssertGreaterThan(half.arrowScaleY, 1, "and stretches up into it")
        XCTAssertLessThan(half.beamScale, 1, "the beam grows out of the arrow")
        XCTAssertEqual(PureCursorLook.caretColor, PureCursorLook.glowColor)
        let beam = PureCursorLook.beamPath(tip: .zero, size: 1).boundingBox
        XCTAssertLessThan(abs(beam.midX), 3, "the beam stands on the tip")
        XCTAssertEqual(beam.height, PureCursorLook.beamHeight, accuracy: 0.5)
        for t in stride(from: 0.0, through: 2.0, by: 0.05) {
            let b = PureCursorLook.beamBreath(at: t)
            XCTAssertGreaterThanOrEqual(b, 0.5, "it breathes, never vanishes")
            XCTAssertLessThanOrEqual(b, 1)
        }
    }

    /// Waiting: the arrow draws in and a comet circles it, the way the Flow pill turns while it works.
    func testWaitingShrinksTheArrowAndOrbitsAComet() {
        let start = PureCursorLook.thinkingMorph(age: 0)
        XCTAssertEqual(start.arrowScale, 1, accuracy: 0.01)
        XCTAssertEqual(start.orbitAlpha, 0, accuracy: 0.01)
        let settled = PureCursorLook.thinkingMorph(age: 0.5)
        XCTAssertLessThanOrEqual(settled.arrowScale, 0.75)
        XCTAssertGreaterThanOrEqual(settled.orbitAlpha, 0.9)
        XCTAssertLessThan(PureCursorLook.thinkingMorph(age: 0.05).orbitRadius, settled.orbitRadius, "the comet spins out of the arrow")
        let later = PureCursorLook.thinkingMorph(age: 0.7)
        XCTAssertNotEqual(settled.orbitAngle, later.orbitAngle, "the comet turns")
    }

    /// Done: the arrow morphs into a tick that draws itself with a twinkle, then springs back into the arrow.
    func testDoneMorphsIntoADrawnTickAndBack() {
        XCTAssertEqual(CursorStatus.done.lifetime, PureCursorLook.doneDuration)
        XCTAssertEqual(PureCursorLook.doneDuration, 1.0, accuracy: 0.05)
        let begin = PureCursorLook.doneMorph(at: 0)
        XCTAssertEqual(begin.arrowAlpha, 1, accuracy: 0.05)
        XCTAssertEqual(begin.check, 0, accuracy: 0.01)
        XCTAssertLessThanOrEqual(PureCursorLook.doneMorph(at: 0.14).arrowScale, 0.3, "the arrow collapses to a dot that draws the tick")
        let middle = PureCursorLook.doneMorph(at: 0.45)
        XCTAssertLessThan(middle.arrowAlpha, 0.2, "the arrow has become the tick")
        XCTAssertEqual(middle.check, 1, accuracy: 0.01, "the tick is fully drawn")
        XCTAssertGreaterThan(middle.checkAlpha, 0.9)
        var last: CGFloat = 0
        for t in stride(from: 0.0, through: 0.4, by: 0.02) {
            let c = PureCursorLook.doneMorph(at: t).check
            XCTAssertGreaterThanOrEqual(c, last, "the tick draws forward"); last = c
        }
        let end = PureCursorLook.doneMorph(at: PureCursorLook.doneDuration)
        XCTAssertEqual(end.arrowAlpha, 1, accuracy: 0.02, "back to the arrow")
        XCTAssertEqual(end.arrowScale, 1, accuracy: 0.02)
        XCTAssertEqual(end.checkAlpha, 0, accuracy: 0.02)
        XCTAssertGreaterThan(PureCursorLook.doneMorph(at: 0.3).sparkle, 0, "a twinkle as it lands")
    }

    func testFailedShakesThenSettles() {
        XCTAssertGreaterThan(abs(PureCursorLook.shake(at: 0.04)), 1, "a clear shake at once")
        XCTAssertEqual(PureCursorLook.shake(at: 0.6), 0, accuracy: 0.05, "settled")
        XCTAssertEqual(PureCursorLook.shake(at: 0), 0, accuracy: 0.001)
    }

    func testFailedShowsTheMenuBarProblemDot() {
        XCTAssertEqual(PureCursorLook.problemDotDiameter, 4)
        XCTAssertEqual(CursorStatus.failed.lifetime ?? 0, 1.5, accuracy: 0.25)
        XCTAssertEqual(PureCursorLook.problemDotAlpha(at: 0.05), 1, accuracy: 0.001)
        XCTAssertEqual(PureCursorLook.problemDotAlpha(at: 1.2), 1, accuracy: 0.001, "held")
        XCTAssertEqual(PureCursorLook.problemDotAlpha(at: CursorStatus.failed.lifetime!), 0, accuracy: 0.01)
        XCTAssertEqual(PureCursorLook.problemDotColor, NSColor.systemRed)
    }

    func testAgentNumeralIsTinyMonoOnSixtyPercentBlack() {
        XCTAssertGreaterThanOrEqual(PureCursorLook.numeralPointSize, 8)
        XCTAssertLessThanOrEqual(PureCursorLook.numeralPointSize, 9)
        XCTAssertEqual(PureCursorLook.numeralBackingAlpha, 0.6)
    }

    /// The lens setting (a glass magnifier from the old dart) must not turn PURE's pointer back into glass or make it lean.
    func testLensSettingKeepsPUREPointer() throws {
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .pure
        defer { SoftwareCursorGlyphRenderer.style = saved; SoftwareCursorGlyphRenderer.backdrop = nil }
        XCTAssertFalse(SoftwareCursorGlyphRenderer.rotates(lensEnabled: true))
        XCTAssertFalse(SoftwareCursorGlyphRenderer.usesBackdrop(lensEnabled: true), "no screen capture for a lens it never draws")
        func render(backdrop: Bool) throws -> [UInt8] {
            let screen = try bitmap(width: 8, height: 8, background: CGColor(srgbRed: 0, green: 0.5, blue: 1, alpha: 1)) { _ in }
            var copy = screen.pixels
            let image = CGContext(data: &copy, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
            SoftwareCursorGlyphRenderer.backdrop = backdrop ? (image, CGRect(x: 0, y: 0, width: 126, height: 126)) : nil
            return try bitmap(width: 126, height: 126) { context in
                SoftwareCursorGlyphRenderer.draw(
                    in: CGRect(x: 0, y: 0, width: 126, height: 126), context: context,
                    state: SoftwareCursorGlyphRenderState(rotation: 0.3, cursorBodyOffset: .zero, fogOffset: .zero,
                                                          fogOpacity: 0.12, fogScale: 1, clickProgress: 0))
            }.pixels
        }
        XCTAssertEqual(try render(backdrop: true), try render(backdrop: false), "a lens backdrop changes nothing")
    }

    /// No text label, no green or red badges: every state is drawn from these pieces only.
    func testNoLabelsOrBadgesRemain() throws {
        let sheet = try bitmap(width: 126, height: 126) { context in
            SoftwareCursorGlyphRenderer.style = .pure
            SoftwareCursorGlyphRenderer.draw(
                in: CGRect(x: 0, y: 0, width: 126, height: 126), context: context,
                state: SoftwareCursorGlyphRenderState(rotation: 0, cursorBodyOffset: .zero, fogOffset: .zero,
                                                      fogOpacity: 0, fogScale: 1, clickProgress: 0),
                status: CursorStatusFrame(kind: .done, age: 0.2))
        }
        var green = 0
        for y in 0..<126 { for x in 0..<126 {
            let p = sheet.rgba(x, y)
            if p.a > 128, p.g > p.r + 40 { green += 1 }
        } }
        XCTAssertEqual(green, 0, "done is a brighten, not a green badge")
    }

    /// Dragging lifts the arrow (larger, deeper shadow) so it reads as carried.
    func testDragLiftsTheArrow() {
        XCTAssertGreaterThan(PureCursorLook.dragLift.scale, 1)
        XCTAssertGreaterThan(PureCursorLook.dragLift.shadow, PureCursorLook.restShadow)
    }

    /// The agent's name rides beside the arrow in a small black pill.
    func testNameTagIsAPill() {
        XCTAssertEqual(PureCursorLook.tagHeight, 20, accuracy: 0.5)
        XCTAssertEqual(PureCursorLook.tagRadius, PureCursorLook.tagHeight / 2, accuracy: 0.01, "a capsule")
    }
}

/// Key presses get their own state: the arrow ducks and a keycap with the key pops in, presses and lets go.
final class PureCursorKeyTests: XCTestCase {
    func testKeyLabelsReadLikeAMacKeyboard() {
        XCTAssertEqual(PureCursorLook.keyLabel("cmd+c"), "⌘C")
        XCTAssertEqual(PureCursorLook.keyLabel("command+shift+t"), "⇧⌘T")
        XCTAssertEqual(PureCursorLook.keyLabel("return"), "↩")
        XCTAssertEqual(PureCursorLook.keyLabel("Enter"), "↩")
        XCTAssertEqual(PureCursorLook.keyLabel("escape"), "esc")
        XCTAssertEqual(PureCursorLook.keyLabel("tab"), "⇥")
        XCTAssertEqual(PureCursorLook.keyLabel("cmd+left"), "⌘←")
        XCTAssertEqual(PureCursorLook.keyLabel("option+delete"), "⌥⌫")
        XCTAssertEqual(PureCursorLook.keyLabel("ctrl+space"), "⌃space")
        XCTAssertEqual(PureCursorLook.keyLabel("f5"), "F5")
    }

    func testKeycapPopsPressesAndLeaves() {
        XCTAssertEqual(CursorStatus.pressing.lifetime ?? 0, PureCursorLook.keyDuration, accuracy: 0.001)
        let start = PureCursorLook.keyMorph(at: 0)
        XCTAssertEqual(start.capAlpha, 0, accuracy: 0.05)
        let down = PureCursorLook.keyMorph(at: 0.16)
        XCTAssertGreaterThan(down.capAlpha, 0.9)
        XCTAssertLessThan(down.capScale, 1, "pressed down")
        XCTAssertLessThan(down.arrowScale, 0.8, "the arrow ducks aside")
        let up = PureCursorLook.keyMorph(at: 0.4)
        XCTAssertEqual(up.capScale, 1, accuracy: 0.05, "let go")
        let end = PureCursorLook.keyMorph(at: PureCursorLook.keyDuration)
        XCTAssertEqual(end.capAlpha, 0, accuracy: 0.05)
        XCTAssertEqual(end.arrowScale, 1, accuracy: 0.05)
    }
}
