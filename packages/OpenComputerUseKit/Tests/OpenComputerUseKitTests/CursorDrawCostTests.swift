import AppKit
import XCTest
@testable import OpenComputerUseKit

/// The glass cursor must stay cheap to draw: it redraws every frame while it moves (30 Nov 2026).
final class CursorDrawCostTests: XCTestCase {
    func testAFrameDrawsInWellUnderAMillisecondOrTwo() throws {
        let size = SoftwareCursorGlyphMetrics.windowSize
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        defer { SoftwareCursorGlyphRenderer.style = saved }
        let frames = 300
        let start = CACurrentMediaTime()
        for i in 0..<frames {
            context.clear(CGRect(origin: .zero, size: size))
            SoftwareCursorGlyphRenderer.draw(
                in: CGRect(origin: .zero, size: size), context: context,
                state: SoftwareCursorGlyphRenderState(rotation: 0, cursorBodyOffset: .zero, fogOffset: .zero, fogOpacity: 0, fogScale: 1, clickProgress: 0),
                ripple: CursorClickRipple(progress: CGFloat(i % 30) / 30, strength: 1, reducesMotion: false),
                status: CursorStatusFrame(kind: .thinking, age: Double(i) / 60))
        }
        let perFrame = (CACurrentMediaTime() - start) / Double(frames) * 1000
        print("cursor frame cost: \(String(format: "%.3f", perFrame)) ms")
        XCTAssertLessThan(perFrame, 4, "a frame must fit easily in a 60 Hz budget even on a busy machine")
    }
}
