import CoreGraphics

/// The soft falloff around the pointer is independent of the action and label.
/// One immutable gradient across all clients, without any screen sampling.
enum CodexCursorArt {
    nonisolated(unsafe) private static let field = CursorGlass.gradient((0...32).map { i in
        let t = CGFloat(i) / 32
        return (t, 0x38373D, 0.833 * (exp(-5.03 * t * t) - exp(-5.03)))
    })

    static func drawField(at tip: CGPoint, unit: CGFloat, opacity: CGFloat, in c: CGContext) {
        guard opacity > 0.001 else { return }
        let center = CGPoint(x: tip.x + 2.9 * unit, y: tip.y - 5.2 * unit)
        c.saveGState()
        c.setAlpha(opacity)
        c.translateBy(x: center.x, y: center.y)
        c.scaleBy(x: 1, y: 14 / 12.6)
        c.drawRadialGradient(field, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 40 * unit, options: [])
        c.restoreGState()
    }
}
