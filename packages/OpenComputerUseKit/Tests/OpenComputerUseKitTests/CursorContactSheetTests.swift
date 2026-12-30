import AppKit
import XCTest
@testable import OpenComputerUseKit

/// Writes every cursor state at 2x on a light page, a dark page and a busy web page, with PURE's menu-bar art
/// beside it, to `CURSOR_SHEET` (a PNG path). Offscreen only: nothing is drawn on the desktop.
@MainActor
final class CursorContactSheetTests: XCTestCase {
    private typealias Row = (name: String, press: CGFloat, ripple: CursorClickRipple?, indicator: CursorInteractionIndicator?,
                             status: CursorStatusFrame?, agent: Int?)

    /// PURE's original MenuCursor art, for the comparison column.
    private static let pureArt: CGImage? = {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        guard let source = CGImageSourceCreateWithURL(url.appendingPathComponent("Fixtures/pure-menu-cursor@3x.png") as CFURL, nil)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }()

    func testContactSheet() throws {
        guard let out = ProcessInfo.processInfo.environment["CURSOR_SHEET"] else {
            throw XCTSkip("set CURSOR_SHEET to a PNG path to write the contact sheet")
        }
        let shortcut = PureCursorLook.keyLabel("cmd+c")
        let rows: [Row] = [
            ("moving", 0, nil, nil, nil, nil),
            ("hover", 0, nil, nil, CursorStatusFrame(kind: .hovering, age: 1), nil),
            ("click, press", 1, CursorClickRipple(progress: 0.1, strength: 1, reducesMotion: false), nil, nil, nil),
            ("click, wave", 0.5, CursorClickRipple(progress: 0.32, strength: 1, reducesMotion: false), nil, nil, nil),
            ("click, wave out", 0, CursorClickRipple(progress: 0.6, strength: 1, reducesMotion: false), nil, nil, nil),
            ("typing (I-beam)", 0, nil, CursorInteractionIndicator(feedback: .typing), nil, nil),
            ("waiting, easing in", 0, nil, nil, CursorStatusFrame(kind: .thinking, age: 0.12), nil),
            ("waiting, dots", 0, nil, nil, CursorStatusFrame(kind: .thinking, age: 0.8), nil),
            ("done, popping in", 0, nil, nil, CursorStatusFrame(kind: .done, age: 0.1), nil),
            ("done, tick drawing", 0, nil, nil, CursorStatusFrame(kind: .done, age: 0.22), nil),
            ("done, tick", 0, nil, nil, CursorStatusFrame(kind: .done, age: 0.45), nil),
            ("done, fading", 0, nil, nil, CursorStatusFrame(kind: .done, age: 0.85), nil),
            ("failed, shake", 0, nil, nil, CursorStatusFrame(kind: .failed, age: 0.03), nil),
            ("failed", 0, nil, nil, CursorStatusFrame(kind: .failed, age: 0.6), nil),
            ("dragging (lifted)", 0, nil, CursorInteractionIndicator(feedback: .drag), nil, nil),
            ("scrolling", 0, nil, CursorInteractionIndicator(feedback: .scroll(CGVector(dx: 0, dy: 40))), nil, nil),
            ("key press ⌘C", 0, nil, nil, CursorStatusFrame(kind: .pressing, age: 0.16), nil),
            ("sent", 0, nil, nil, CursorStatusFrame(kind: .delivered, age: 0.26), nil),
            ("uncertain", 0, nil, nil, CursorStatusFrame(kind: .uncertain, age: 0.5), nil),
            ("second agent", 0, nil, nil, nil, 2),
        ]
        let scale: CGFloat = 2, cellW: CGFloat = 92, cellH: CGFloat = 52, labelW: CGFloat = 118
        let columns = 4  // light, dark, busy page, PURE's art
        let width = Int((labelW + cellW * CGFloat(columns)) * scale), height = Int(cellH * CGFloat(rows.count + 1) * scale)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        let sheetH = cellH * CGFloat(rows.count + 1)
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: sheetH))
        func label(_ text: String, at point: CGPoint, size: CGFloat = 11) {
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium),
                                                          .foregroundColor: NSColor.white]).draw(at: point)
        }
        for (i, title) in ["light page", "dark page", "busy page", "PURE menu art"].enumerated() {
            label(title, at: CGPoint(x: labelW + CGFloat(i) * cellW + 8, y: sheetH - cellH + 18))
        }
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        SoftwareCursorGlyphRenderer.caretClock = { 0.25 }  // the caret's "on" half
        defer {
            SoftwareCursorGlyphRenderer.style = saved
            SoftwareCursorGlyphRenderer.caretClock = { CACurrentMediaTime() }
        }
        for (r, row) in rows.enumerated() {
            let y = sheetH - cellH * CGFloat(r + 2)
            label(row.name, at: CGPoint(x: 8, y: y + 18))
            for column in 0..<columns {
                let cell = CGRect(x: labelW + CGFloat(column) * cellW, y: y, width: cellW, height: cellH)
                context.saveGState()
                context.clip(to: cell.insetBy(dx: 1, dy: 1))
                switch column {
                case 0: context.setFillColor(CGColor(gray: 0.98, alpha: 1)); context.fill(cell)
                case 1: context.setFillColor(CGColor(gray: 0.11, alpha: 1)); context.fill(cell)
                case 2: drawBusyPage(in: cell, context: context, seed: r)
                default: context.setFillColor(CGColor(gray: 0.11, alpha: 1)); context.fill(cell)
                }
                if column == 3 {
                    // PURE's own art at the same size, idle, for comparison.
                    if r == 0, let art = Self.pureArt {
                        let tip = CGPoint(x: cell.midX - 4, y: cell.midY + 10)
                        context.interpolationQuality = .high
                        context.draw(art, in: PureCursorArt.rect(tip: tip, unit: 1))
                    }
                } else {
                    let tip = CGPoint(x: cell.midX - 4, y: cell.midY + 10)
                    let glyph = CGRect(x: tip.x - SoftwareCursorGlyphMetrics.tipAnchor.x, y: tip.y - SoftwareCursorGlyphMetrics.tipAnchor.y,
                                       width: SoftwareCursorGlyphMetrics.windowSize.width, height: SoftwareCursorGlyphMetrics.windowSize.height)
                    SoftwareCursorGlyphRenderer.draw(
                        in: glyph, context: context,
                        state: SoftwareCursorGlyphRenderState(rotation: 0, cursorBodyOffset: .zero, fogOffset: .zero,
                                                              fogOpacity: 0, fogScale: 1, clickProgress: row.press),
                        ripple: row.ripple, indicator: row.indicator,
                        typingBlend: row.indicator?.feedback == .typing ? 1 : 0, status: row.status, agentNumber: row.agent, pillLabel: shortcut)
                }
                context.restoreGState()
            }
        }
        let image = try XCTUnwrap(context.makeImage())
        let rep = NSBitmapImageRep(cgImage: image)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
    }

    /// Every transition as ten frames in time, on a light and a dark page (CURSOR_STRIPS=path.png), to check that each
    /// morph is smooth: no frame where something pops, smears or vanishes.
    func testMotionStrips() throws {
        guard let out = ProcessInfo.processInfo.environment["CURSOR_STRIPS"] else {
            throw XCTSkip("set CURSOR_STRIPS to a PNG path to write the motion strips")
        }
        let shortcut = PureCursorLook.keyLabel("cmd+c")
        typealias Frame = (press: CGFloat, ripple: CursorClickRipple?, status: CursorStatusFrame?, typing: CGFloat)
        let steps = 10
        let strips: [(String, (CGFloat) -> Frame)] = [
            ("click", { t in (t < 0.25 ? t / 0.25 : max(0, 1 - (t - 0.25) / 0.2), CursorClickRipple(progress: t, strength: 1, reducesMotion: false), nil, 0) }),
            ("right click", { t in (t < 0.25 ? t / 0.25 : max(0, 1 - (t - 0.25) / 0.2), CursorClickRipple(progress: t, strength: 1, reducesMotion: false, isSecondary: true), nil, 0) }),
            ("typing in", { t in (0, nil, nil, t) }),
            ("hover", { t in (0, nil, CursorStatusFrame(kind: .hovering, age: Double(t) * 0.3), 0) }),
            ("waiting", { t in (0, nil, CursorStatusFrame(kind: .thinking, age: Double(t) * 1.2), 0) }),
            ("done", { t in (0, nil, CursorStatusFrame(kind: .done, age: Double(t) * PureCursorLook.doneDuration), 0) }),
            ("key ⌘C", { t in (0, nil, CursorStatusFrame(kind: .pressing, age: Double(t) * PureCursorLook.keyDuration), 0) }),
            ("failed", { t in (0, nil, CursorStatusFrame(kind: .failed, age: Double(t) * 0.6), 0) }),
        ]
        let scale: CGFloat = 2, cellW: CGFloat = 76, cellH: CGFloat = 48, labelW: CGFloat = 80
        let rows = strips.count * 2
        let width = Int((labelW + cellW * CGFloat(steps)) * scale), height = Int(cellH * CGFloat(rows) * scale)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        SoftwareCursorGlyphRenderer.caretClock = { 0.25 }
        defer { SoftwareCursorGlyphRenderer.style = saved; SoftwareCursorGlyphRenderer.caretClock = { CACurrentMediaTime() } }
        let total = cellH * CGFloat(rows)
        for (index, strip) in strips.enumerated() {
            for (k, light) in [true, false].enumerated() {
                let y = total - cellH * CGFloat(index * 2 + k + 1)
                NSAttributedString(string: strip.0 + (light ? "" : " (dark)"), attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium),
                                                                                           .foregroundColor: NSColor.white]).draw(at: CGPoint(x: 6, y: y + 18))
                for step in 0..<steps {
                    let t = CGFloat(step) / CGFloat(steps - 1)
                    let cell = CGRect(x: labelW + CGFloat(step) * cellW, y: y, width: cellW, height: cellH)
                    context.saveGState()
                    context.clip(to: cell.insetBy(dx: 0.5, dy: 0.5))
                    context.setFillColor(CGColor(gray: light ? 0.98 : 0.11, alpha: 1)); context.fill(cell)
                    let f = strip.1(t)
                    let tip = CGPoint(x: cell.minX + 22, y: cell.midY + 12)
                    let glyph = CGRect(x: tip.x - SoftwareCursorGlyphMetrics.tipAnchor.x, y: tip.y - SoftwareCursorGlyphMetrics.tipAnchor.y,
                                       width: SoftwareCursorGlyphMetrics.windowSize.width, height: SoftwareCursorGlyphMetrics.windowSize.height)
                    SoftwareCursorGlyphRenderer.draw(
                        in: glyph, context: context,
                        state: SoftwareCursorGlyphRenderState(rotation: 0, cursorBodyOffset: .zero, fogOffset: .zero,
                                                              fogOpacity: 0, fogScale: 1, clickProgress: f.press),
                        ripple: f.ripple, indicator: f.typing > 0 ? CursorInteractionIndicator(feedback: .typing) : nil,
                        typingBlend: f.typing, status: f.status, agentNumber: nil, pillLabel: shortcut)
                    context.restoreGState()
                }
            }
        }
        let image = try XCTUnwrap(context.makeImage())
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
    }

    /// A made-up web page: header, text lines, a link, a photo-like block and a button.
    private func drawBusyPage(in cell: CGRect, context: CGContext, seed: Int) {
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(cell)
        context.setFillColor(CGColor(srgbRed: 0.13, green: 0.15, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: cell.minX, y: cell.maxY - 9, width: cell.width, height: 9))
        var line = cell.maxY - 15
        var widths: [CGFloat] = [70, 52, 80, 61, 74, 45]
        widths.rotate(by: seed)
        for (i, w) in widths.enumerated() where line > cell.minY {
            context.setFillColor(i == 2 ? CGColor(srgbRed: 0.1, green: 0.35, blue: 0.9, alpha: 1) : CGColor(gray: 0.35, alpha: 1))
            context.fill(CGRect(x: cell.minX + 4, y: line, width: min(w, cell.width - 8), height: 2.5))
            line -= 6
        }
        let photo = CGRect(x: cell.midX - 2, y: cell.minY + 4, width: 40, height: 26)
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
            CGColor(srgbRed: 0.95, green: 0.55, blue: 0.2, alpha: 1), CGColor(srgbRed: 0.1, green: 0.55, blue: 0.6, alpha: 1),
        ] as CFArray, locations: [0, 1]) {
            context.saveGState(); context.clip(to: photo)
            context.drawLinearGradient(gradient, start: CGPoint(x: photo.minX, y: photo.maxY), end: CGPoint(x: photo.maxX, y: photo.minY), options: [])
            context.restoreGState()
        }
        context.setFillColor(CGColor(srgbRed: 0.85, green: 0.2, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: cell.minX + 6, y: cell.minY + 6, width: 24, height: 9))
    }
}

private extension Array {
    mutating func rotate(by amount: Int) {
        guard !isEmpty else { return }
        let k = ((amount % count) + count) % count
        self = Array(self[k...] + self[..<k])
    }
}
