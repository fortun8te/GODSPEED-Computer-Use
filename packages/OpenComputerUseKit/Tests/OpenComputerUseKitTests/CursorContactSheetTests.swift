import AppKit
import XCTest
@testable import OpenComputerUseKit

/// Writes every cursor state, on a light and a dark page, to `CURSOR_SHEET` (a PNG path) for a visual check.
@MainActor
final class CursorContactSheetTests: XCTestCase {
    func testContactSheet() throws {
        guard let out = ProcessInfo.processInfo.environment["CURSOR_SHEET"] else {
            throw XCTSkip("set CURSOR_SHEET to a PNG path to write the contact sheet")
        }
        let states: [(String, CursorStatusFrame?, CursorClickRipple?, CursorInteractionIndicator?, CGFloat, Int?)] = [
            ("moving", nil, nil, nil, 0, nil),
            ("hovering", CursorStatusFrame(kind: .hovering, age: 1), nil, nil, 0, nil),
            ("clicking", nil, CursorClickRipple(progress: 0.35, strength: 1, reducesMotion: false), nil, 0.8, nil),
            ("typing", nil, nil, CursorInteractionIndicator(feedback: .typing), 0, nil),
            ("waiting", CursorStatusFrame(kind: .thinking, age: 0.3), nil, nil, 0, nil),
            ("done", CursorStatusFrame(kind: .done, age: 0.3), nil, nil, 0, nil),
            ("failed", CursorStatusFrame(kind: .failed, age: 0.3), nil, nil, 0, nil),
            ("second agent", nil, nil, nil, 0, 2),
        ]
        let cell = SoftwareCursorPanelMetrics.size
        let crop = CGRect(x: SoftwareCursorPanelMetrics.tipAnchor.x - 30, y: SoftwareCursorPanelMetrics.tipAnchor.y - 42,
                          width: 70, height: 60)
        let scale: CGFloat = 4
        let width = Int(crop.width * scale) * 2, height = Int(crop.height * scale) * states.count
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (row, state) in states.enumerated() {
            for column in 0..<2 {
                let origin = CGPoint(x: CGFloat(column) * crop.width * scale, y: CGFloat(states.count - 1 - row) * crop.height * scale)
                context.setFillColor(column == 0 ? CGColor(gray: 0.97, alpha: 1) : CGColor(gray: 0.13, alpha: 1))
                context.fill(CGRect(origin: origin, size: CGSize(width: crop.width * scale, height: crop.height * scale)))
                let rep = try XCTUnwrap(SoftwareCursorOverlay.snapshotForTesting(
                    name: "Claude", status: state.1, ripple: state.2, indicator: state.3, press: state.4,
                    agentNumber: state.5, scale: scale))
                let image = try XCTUnwrap(rep.cgImage)
                context.saveGState()
                context.translateBy(x: origin.x - crop.minX * scale, y: origin.y - crop.minY * scale)
                context.draw(image, in: CGRect(x: 0, y: 0, width: cell.width * scale, height: cell.height * scale))
                context.restoreGState()
                if column == 0 {
                    let label = NSAttributedString(string: state.0, attributes: [
                        .font: NSFont.systemFont(ofSize: 22, weight: .medium), .foregroundColor: NSColor.gray])
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    label.draw(at: CGPoint(x: origin.x + 10, y: origin.y + 8))
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
    }
}
