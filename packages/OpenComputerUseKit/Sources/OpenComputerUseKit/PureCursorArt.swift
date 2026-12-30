import AppKit
import CoreGraphics

/// The contour is traced from PURE's menu artwork in a 54-unit square. The material and
/// animation are independent of the silhouette. Nothing in this layer samples the desktop.
enum PureCursorArt {
    static let side: CGFloat = 19
    static let tipFraction = CGPoint(x: 0.05, y: 0.07)
    private static let units: CGFloat = 54
    /// The art's outline at alpha 0.5, traced at sub-pixel precision.
    static let contour: [CGPoint] = [
        CGPoint(x: 52.455, y: 24.263), CGPoint(x: 51.152, y: 26.372), CGPoint(x: 48.830, y: 28.139),
        CGPoint(x: 46.097, y: 29.487), CGPoint(x: 43.816, y: 30.596), CGPoint(x: 41.887, y: 31.539),
        CGPoint(x: 40.170, y: 32.340), CGPoint(x: 38.684, y: 33.066), CGPoint(x: 37.365, y: 33.743),
        CGPoint(x: 36.094, y: 34.323), CGPoint(x: 35.089, y: 35.038), CGPoint(x: 34.337, y: 36.000),
        CGPoint(x: 33.774, y: 37.288), CGPoint(x: 33.085, y: 38.582), CGPoint(x: 32.353, y: 40.047),
        CGPoint(x: 31.542, y: 41.721), CGPoint(x: 30.598, y: 43.617), CGPoint(x: 29.487, y: 45.837),
        CGPoint(x: 28.155, y: 48.565), CGPoint(x: 26.424, y: 51.129), CGPoint(x: 24.313, y: 52.622),
        CGPoint(x: 22.044, y: 53.148), CGPoint(x: 19.774, y: 52.962), CGPoint(x: 17.675, y: 51.953),
        CGPoint(x: 15.912, y: 50.162), CGPoint(x: 14.704, y: 47.503), CGPoint(x: 13.813, y: 44.902),
        CGPoint(x: 13.027, y: 42.706), CGPoint(x: 12.336, y: 40.767), CGPoint(x: 11.774, y: 38.961),
        CGPoint(x: 11.167, y: 37.424), CGPoint(x: 10.718, y: 35.886), CGPoint(x: 10.171, y: 34.548),
        CGPoint(x: 9.783, y: 33.176), CGPoint(x: 9.264, y: 31.938), CGPoint(x: 8.897, y: 30.656),
        CGPoint(x: 8.415, y: 29.434), CGPoint(x: 8.011, y: 28.182), CGPoint(x: 7.592, y: 26.915),
        CGPoint(x: 7.100, y: 25.621), CGPoint(x: 6.689, y: 24.265), CGPoint(x: 6.134, y: 22.834),
        CGPoint(x: 5.664, y: 21.309), CGPoint(x: 5.046, y: 19.637), CGPoint(x: 4.402, y: 17.790),
        CGPoint(x: 3.731, y: 15.732), CGPoint(x: 2.898, y: 13.345), CGPoint(x: 1.918, y: 10.529),
        CGPoint(x: 1.052, y: 7.353), CGPoint(x: 1.451, y: 4.733), CGPoint(x: 2.774, y: 2.723),
        CGPoint(x: 4.785, y: 1.402), CGPoint(x: 7.430, y: 1.038), CGPoint(x: 10.592, y: 1.889),
        CGPoint(x: 13.399, y: 2.855), CGPoint(x: 15.782, y: 3.679), CGPoint(x: 17.834, y: 4.330),
        CGPoint(x: 19.688, y: 4.997), CGPoint(x: 21.352, y: 5.567), CGPoint(x: 22.883, y: 6.068),
        CGPoint(x: 24.315, y: 6.591), CGPoint(x: 25.674, y: 7.023), CGPoint(x: 26.975, y: 7.479),
        CGPoint(x: 28.240, y: 7.930), CGPoint(x: 29.507, y: 8.295), CGPoint(x: 30.723, y: 8.805),
        CGPoint(x: 32.017, y: 9.161), CGPoint(x: 33.265, y: 9.668), CGPoint(x: 34.629, y: 10.080),
        CGPoint(x: 36.005, y: 10.587), CGPoint(x: 37.515, y: 11.075), CGPoint(x: 39.095, y: 11.651),
        CGPoint(x: 40.907, y: 12.221), CGPoint(x: 42.842, y: 12.924), CGPoint(x: 45.074, y: 13.700),
        CGPoint(x: 47.688, y: 14.597), CGPoint(x: 50.156, y: 15.878), CGPoint(x: 51.821, y: 17.668),
        CGPoint(x: 52.778, y: 19.761), CGPoint(x: 52.984, y: 22.010),
    ]
    /// The outline in `rect` (the art's square), y up, smoothed through the traced points.
    static func outline(in rect: CGRect) -> CGPath {
        let scale = rect.width / units
        let points = contour.map { CGPoint(x: rect.minX + $0.x * scale, y: rect.maxY - $0.y * scale) }
        let path = CGMutablePath()
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        path.move(to: mid(points[points.count - 1], points[0]))
        for index in points.indices {
            path.addQuadCurve(to: mid(points[index], points[(index + 1) % points.count]), control: points[index])
        }
        path.closeSubpath()
        return path
    }

    /// The art's square for a tip at `tip` (y up), at `scale` times its size.
    static func rect(tip: CGPoint, unit: CGFloat, scale: CGFloat = 1) -> CGRect {
        let size = side * 0.85 * unit * scale
        return CGRect(x: tip.x - tipFraction.x * size, y: tip.y - (1 - tipFraction.y) * size, width: size, height: size)
    }

    /// Stroke the outline once in artwork coordinates. The two sides of the bevel catch
    /// light in opposite directions, leaving the face free of a tint or a white wash.
    private static let square = CGRect(x: 0, y: 0, width: units, height: units)
    // Core Graphics lacks Sendable annotations. Only immutable paths and gradients are shared.
    nonisolated(unsafe) private static let path = outline(in: square).copy()!
    nonisolated(unsafe) private static let shoulder = path.copy(strokingWithWidth: 9.0, lineCap: .round, lineJoin: .round, miterLimit: 2)
    nonisolated(unsafe) private static let lip = path.copy(strokingWithWidth: 2.85, lineCap: .round, lineJoin: .round, miterLimit: 2)
    nonisolated(unsafe) private static let face = CursorGlass.gradient([
        (0.00, 0xEEF4FF, 0.55), (0.13, 0x757B84, 0.32), (0.36, 0x171C24, 0.16),
        (0.63, 0x06080D, 0.02), (0.87, 0xB6C7D2, 0.25), (1.00, 0xEEF9FF, 0.58),
    ])
    nonisolated(unsafe) private static let refraction = CursorGlass.gradient([
        (0.00, 0xF9FCFF, 0.74), (0.20, 0xFFCE94, 0.64), (0.47, 0xFAE0E2, 0.14),
        (0.72, 0xA6B1FF, 0.46), (0.91, 0xA7D6F8, 0.70), (1.00, 0xDAFDFF, 0.55),
    ])
    nonisolated(unsafe) private static let rim = CursorGlass.gradient([
        (0.00, 0xFFFFFF, 1), (0.29, 0xFFF9F1, 0.97), (0.55, 0xFFFFFF, 0.69),
        (0.76, 0xDCEBFF, 0.96), (1.00, 0xFFFFFF, 0.79),
    ])

    static func drawArrow(in rect: CGRect, context c: CGContext, pixelsPerPoint unit: CGFloat, opacity: CGFloat = 1,
                          glowAlpha: CGFloat = 0, shadow: Bool = true, lift: CGFloat = 0,
                          appearance: CursorAppearance = .init(), light: CGFloat = 0) {
        guard opacity > 0.001, rect.width > 0, rect.height > 0 else { return }
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: rect.minX, y: rect.minY)
        c.scaleBy(x: rect.width / units, y: rect.height / units)
        if opacity < 1 {
            c.setAlpha(opacity)
            c.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        let solid = appearance.solid
        let lift = min(1, max(0, lift))
        c.saveGState()
        if shadow {
            // Core Graphics specifies shadow offsets in base coordinates, before the art transform.
            c.setShadow(offset: .init(width: 0, height: -(1.2 + 2.8 * lift) * unit), blur: (3.4 + lift * 3) * unit,
                        color: CGColor(gray: 0, alpha: PureCursorLook.restShadow * (1 - lift) + PureCursorLook.dragLift.shadow * lift))
        }
        c.addPath(path)
        c.setFillColor(CursorGlass.color(0x0D1016, solid ? 1 : 0.44))
        c.fillPath()
        c.restoreGState()
        c.setLineJoin(.round)
        c.addPath(path)
        c.setLineWidth(appearance.highContrast ? 6.25 : 3.48)
        c.setStrokeColor(CGColor(gray: 0.035, alpha: appearance.highContrast ? 1 : 0.32))
        c.strokePath()
        if !solid {
            // The highlight responds to the direction of travel, but the tip never rotates away from its target.
            let lean = min(1, max(-1, light))
            c.saveGState()
            c.addPath(path)
            c.clip()
            CursorGlass.paint(face, from: CGPoint(x: 10 + lean * 14, y: 53), to: CGPoint(x: 33 - lean * 6, y: 6), in: c)
            c.addPath(shoulder)
            c.clip()
            CursorGlass.paint(refraction, from: CGPoint(x: -1, y: 39 + lean * 8), to: CGPoint(x: 45, y: 17), in: c)
            c.restoreGState()
        }
        c.addPath(lip)
        if solid {
            c.setFillColor(.white)
            c.fillPath()
        } else {
            c.saveGState()
            c.clip()
            CursorGlass.paint(rim, from: CGPoint(x: 12, y: 54), to: CGPoint(x: 27, y: 0), in: c)
            c.restoreGState()
        }
        if glowAlpha > 0 {
            c.addPath(path)
            c.setStrokeColor(CGColor(gray: 1, alpha: min(1, glowAlpha)))
            c.setLineWidth(3.75)
            c.strokePath()
        }
        if opacity < 1 { c.endTransparencyLayer() }
    }
}

struct CursorAppearance: Equatable, Sendable {
    var reducedMotion = false
    var reducedTransparency = false
    var highContrast = false
    var solid: Bool { highContrast || reducedTransparency }

    @MainActor static func current(reducedMotion: Bool = false) -> Self {
        let workspace = NSWorkspace.shared
        return Self(reducedMotion: OverlayTestVisibility.reducedMotion(requested: reducedMotion,
                                                                      system: workspace.accessibilityDisplayShouldReduceMotion),
                    reducedTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                    highContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
    }
}

/// Shared optics for the pointer and the adjoining label. Gradients are immutable, in sRGB.
enum CursorGlass {
    static func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    static func gradient(_ stops: [(CGFloat, Int, CGFloat)]) -> CGGradient {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                   colors: stops.map { color($0.1, $0.2) } as CFArray, locations: stops.map(\.0))!
    }

    static func paint(_ gradient: CGGradient, from a: CGPoint, to b: CGPoint, in c: CGContext) {
        c.drawLinearGradient(gradient, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    nonisolated(unsafe) private static let body = gradient([
        (0, 0x535961, 0.79), (0.17, 0x292C32, 0.87), (0.63, 0x111216, 0.87), (1, 0x1D2026, 0.91),
    ])
    nonisolated(unsafe) private static let edge = gradient([
        (0, 0xFFFFFF, 0.93), (0.18, 0xFFEBD3, 0.50), (0.5, 0xD7D7E2, 0.20),
        (0.82, 0xC5D8FD, 0.40), (1, 0xC4E4F9, 0.74),
    ])

    static func capsule(_ rect: CGRect, appearance: CursorAppearance, tint: CursorColor?, in c: CGContext) {
        let r = min(PureCursorLook.tagRadius, rect.height / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        let top = CGPoint(x: rect.midX, y: rect.maxY), bottom = CGPoint(x: rect.midX, y: rect.minY)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -1.6), blur: 4, color: color(0, 0.28))
        c.addPath(path)
        c.setStrokeColor(color(0, appearance.highContrast ? 1 : 0.38))
        c.setLineWidth(appearance.highContrast ? 2.4 : 1.4)
        c.strokePath()
        c.restoreGState()
        c.saveGState()
        c.addPath(path)
        c.clip()
        if appearance.solid {
            c.setFillColor(color(0x0D0E10))
            c.fill(rect)
        } else {
            paint(body, from: top, to: bottom, in: c)
            if let tint {
                c.setFillColor(CGColor(srgbRed: tint.red, green: tint.green, blue: tint.blue, alpha: 0.15))
                c.fill(rect)
            }
        }
        c.restoreGState()
        c.saveGState()
        c.addPath(path)
        if appearance.highContrast {
            c.setLineWidth(1.05)
            c.setStrokeColor(.white)
            c.strokePath()
        } else {
            c.setLineWidth(0.75)
            c.replacePathWithStrokedPath()
            c.clip()
            paint(edge, from: CGPoint(x: top.x - 2, y: top.y), to: CGPoint(x: bottom.x + 2, y: bottom.y), in: c)
        }
        c.restoreGState()
    }
}
