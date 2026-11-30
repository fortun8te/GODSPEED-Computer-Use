import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// PURE's pointer, exactly as PURE shows it in the menu bar (its MenuCursor art, 54 px at 3x): a soft
/// pink-to-red rounded triangle, deep at the tip and near white toward the bottom right, no outline.
enum PureCursorArt {
    /// The art's square in points. The arrow inside is about 94% of it: 20.7 pt tall.
    static let side: CGFloat = 22
    /// The tip, as a fraction of the square from its top left.
    static let tipFraction = CGPoint(x: 0.05, y: 0.07)
    /// A rim faint enough to stay invisible on dark pages and just hold the edge on white ones.
    static let rimWidth: CGFloat = 0.5
    static let rimAlpha: CGFloat = 0.22
    static let shadowAlpha: CGFloat = 0.2
    static let shadowBlur: CGFloat = 2.4

    static let image: CGImage? = {
        guard let data = Data(base64Encoded: artPNG),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }()

    /// PURE's pointer outline (UMenuBarOrb.pointer) in `rect`, y up: tip top left, softly rounded corners.
    static func outline(in rect: CGRect) -> CGPath {
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.maxY - y * rect.height) }
        let tip = at(0.04, 0.04), right = at(1.0, 0.36), bottom = at(0.40, 0.98)
        let radius = rect.width * 0.14
        let path = CGMutablePath()
        path.move(to: CGPoint(x: (tip.x + right.x) / 2, y: (tip.y + right.y) / 2))
        path.addArc(tangent1End: right, tangent2End: bottom, radius: radius)
        path.addArc(tangent1End: bottom, tangent2End: tip, radius: radius)
        path.addArc(tangent1End: tip, tangent2End: right, radius: radius * 0.3)
        path.closeSubpath()
        return path
    }

    /// The art's square for a tip at `tip` (y up), at `scale` times its size.
    static func rect(tip: CGPoint, unit: CGFloat, scale: CGFloat = 1) -> CGRect {
        let size = side * unit * scale
        return CGRect(x: tip.x - tipFraction.x * size, y: tip.y - (1 - tipFraction.y) * size, width: size, height: size)
    }

    /// Draws the arrow filling `rect` (the art's square). `pixelsPerPoint` is the context's units per point
    /// (rect.width / side). `glowAlpha` > 0 draws PURE's pink glow in place of the dark shadow; `brighten`
    /// lifts the arrow toward white (done).
    static func drawArrow(in rect: CGRect, context: CGContext, pixelsPerPoint: CGFloat, opacity: CGFloat = 1,
                          glowAlpha: CGFloat = 0, brighten: CGFloat = 0) {
        let unit = pixelsPerPoint
        context.saveGState()
        context.setAlpha(min(max(opacity, 0), 1))
        if glowAlpha > 0 {
            let glow = PureCursorLook.glowColor
            context.setShadow(offset: .zero, blur: PureCursorLook.glowBlur * unit,
                              color: CGColor(srgbRed: glow.red, green: glow.green, blue: glow.blue, alpha: min(glowAlpha, 1)))
        } else {
            context.setShadow(offset: CGSize(width: 0, height: -0.6 * unit), blur: shadowBlur * unit,
                              color: CGColor(gray: 0, alpha: shadowAlpha))
        }
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.interpolationQuality = .high
        if let image {
            context.draw(image, in: rect)
        } else {
            context.addPath(outline(in: rect))
            context.setFillColor(CGColor(srgbRed: 1, green: 0.45, blue: 0.55, alpha: 1))
            context.fillPath()
        }
        if brighten > 0 {
            context.saveGState()
            context.addPath(outline(in: rect))
            context.clip()
            context.setFillColor(CGColor(gray: 1, alpha: min(brighten, 1)))
            context.fill(rect)
            context.restoreGState()
        }
        context.addPath(outline(in: rect))
        context.setStrokeColor(CGColor(gray: 0, alpha: rimAlpha))
        context.setLineWidth(rimWidth * unit)
        context.setLineJoin(.round)
        context.strokePath()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// PURE's MenuCursor art, menu-cursor@3x.png (54 x 54 px).
    private static let artPNG = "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"
}

/// Every state's parameters, in PURE's menu-bar language: glow for live work, a small red dot for a problem.
enum PureCursorLook {
    // Click: a quick press, and a thin ring from the tip.
    static func pressScale(press: CGFloat) -> CGFloat { 1 - 0.12 * min(max(press, 0), 1) }
    static let ringWidth: CGFloat = 1
    static let ringColor = CursorColor(red: 1, green: 0.84, blue: 0.89)
    static func ring(progress: CGFloat) -> (radius: CGFloat, alpha: CGFloat) {
        let t = min(max(progress, 0), 1)
        return (3 + 11 * (1 - (1 - t) * (1 - t)), 0.38 * (1 - t))
    }

    // Hover and waiting: the menu bar's live glow (shadow rgb 1, .45, .6, blur 3.5 at 17 pt).
    static let glowColor = CursorColor(red: 1, green: 0.45, blue: 0.6)
    static let glowBlur: CGFloat = 3.5 * PureCursorArt.side / 17
    static let hoverGlowAlpha: CGFloat = 0.7
    static let breathPeriod: Double = 1.6
    /// The menu bar's breath: opacity 0.86 to 1, glow alpha 0.45 to 0.95 with it.
    static func breath(at time: CFTimeInterval) -> (opacity: CGFloat, glowAlpha: CGFloat) {
        let phase = time.truncatingRemainder(dividingBy: breathPeriod) / breathPeriod * 2 * .pi
        let opacity = CGFloat(0.86 + 0.14 * (0.5 + 0.5 * cos(phase)))
        return (opacity, 0.45 + 0.5 * (opacity - 0.86) / 0.14)
    }

    // Typing: a slim caret beside the tip.
    static let caretWidth: CGFloat = 1.5
    static let caretHeight: CGFloat = 12
    static let blinkPeriod: CFTimeInterval = 1.06
    static let caretColor = CursorColor(red: 1, green: 0.38, blue: 0.49)
    static func caretVisible(at time: CFTimeInterval) -> Bool { time.truncatingRemainder(dividingBy: blinkPeriod) < 0.6 }

    // Done: one soft brighten.
    static let doneDuration: CFTimeInterval = 0.45
    static func doneBrighten(at time: CFTimeInterval) -> CGFloat {
        guard time > 0, time < doneDuration else { return 0 }
        return CGFloat(0.3 * sin(.pi * time / doneDuration))
    }

    // Failed: the menu bar's problem dot at the top right, held, then gone.
    static let problemDotDiameter: CGFloat = 4
    static let problemDotColor = NSColor.systemRed
    static let problemDuration: CFTimeInterval = 1.6
    static func problemDotAlpha(at time: CFTimeInterval) -> CGFloat {
        let fadeStart = problemDuration - 0.2
        guard time > fadeStart else { return time >= 0 ? 1 : 0 }
        return CGFloat(max(0, (problemDuration - time) / 0.2))
    }

    // Several agents: a tiny mono numeral.
    static let numeralPointSize: CGFloat = 8.5
    static let numeralBackingAlpha: CGFloat = 0.6
}
