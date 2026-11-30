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

    func testNoOutlineOnlyAFaintRimAndSoftShadow() throws {
        XCTAssertLessThanOrEqual(PureCursorArt.rimWidth, 0.5)
        XCTAssertLessThanOrEqual(PureCursorArt.rimAlpha, 0.25)
        // On a white page the cursor never darkens anything by more than the faint rim and soft shadow
        // allow, compared with PURE's own art on the same page.
        let white = CGColor(gray: 1, alpha: 1)
        let drawn = try bitmap(width: 54, height: 54, background: white) { context in
            PureCursorArt.drawArrow(in: CGRect(x: 0, y: 0, width: 54, height: 54), context: context,
                                    pixelsPerPoint: 54 / PureCursorArt.side)
        }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(Self.fixture as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let original = try bitmap(width: 54, height: 54, background: white) {
            $0.draw(image, in: CGRect(x: 0, y: 0, width: 54, height: 54))
        }
        var worst = 1.0
        for y in 0..<54 { for x in 0..<54 {
            let a = drawn.rgba(x, y), b = original.rgba(x, y)
            worst = min(worst, (a.r + a.g + a.b) / max(1, b.r + b.g + b.b))
        } }
        XCTAssertGreaterThan(worst, 0.68, "a thick dark outline reads as a cartoon")
    }

    func testCursorIsTwentyToTwentyTwoPointsTall() throws {
        XCTAssertGreaterThanOrEqual(PureCursorArt.side * 0.94, 20)
        XCTAssertLessThanOrEqual(PureCursorArt.side * 0.94, 22)
    }

    func testClickPressesWithinOneHundredSixtyMillisecondsAndRingStaysFaint() {
        XCTAssertLessThanOrEqual(visualCursorClickPulseDuration(speed: 1), 0.16)
        XCTAssertEqual(PureCursorLook.pressScale(press: 0), 1)
        XCTAssertEqual(PureCursorLook.pressScale(press: 1), 0.88, accuracy: 0.001)
        var last: CGFloat = 0
        for step in 0...10 {
            let ring = PureCursorLook.ring(progress: CGFloat(step) / 10)
            XCTAssertGreaterThanOrEqual(ring.radius, last, "the ring only grows")
            XCTAssertLessThanOrEqual(ring.alpha, 0.4)
            last = ring.radius
        }
        XCTAssertEqual(PureCursorLook.ring(progress: 1).alpha, 0, accuracy: 0.001, "and fades out")
        XCTAssertEqual(PureCursorLook.ringWidth, 1)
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

    func testTypingCaretIsSlimAndBlinks() {
        XCTAssertEqual(PureCursorLook.caretWidth, 1.5)
        XCTAssertTrue(PureCursorLook.caretVisible(at: 0.1))
        XCTAssertFalse(PureCursorLook.caretVisible(at: PureCursorLook.blinkPeriod * 0.8))
        XCTAssertTrue(PureCursorLook.caretVisible(at: PureCursorLook.blinkPeriod + 0.1))
    }

    func testDoneBrightensOnceThenReturnsToNormal() {
        XCTAssertEqual(CursorStatus.done.lifetime, PureCursorLook.doneDuration)
        XCTAssertEqual(PureCursorLook.doneBrighten(at: 0), 0, accuracy: 0.01)
        let peak = stride(from: 0.0, to: PureCursorLook.doneDuration, by: 0.01).map(PureCursorLook.doneBrighten).max()!
        XCTAssertGreaterThan(peak, 0.15)
        XCTAssertLessThanOrEqual(peak, 0.35)
        XCTAssertEqual(PureCursorLook.doneBrighten(at: PureCursorLook.doneDuration), 0, accuracy: 0.01)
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
}
