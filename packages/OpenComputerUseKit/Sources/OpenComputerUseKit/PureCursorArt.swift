import AppKit
import CoreGraphics
import Foundation

/// PURE's pointer, exactly as PURE shows it in the menu bar (its MenuCursor art), rebuilt as a vector so it is
/// crisp at any scale: the art's traced outline, its gradient stops sampled from menu-cursor@3x.png, and the
/// soft light along its edges. Units below are the art's 54-pixel square, y down.
enum PureCursorArt {
    /// The art's square in points. The arrow inside is about 94% of it: 20.7 pt tall.
    static let side: CGFloat = 22
    /// The tip, as a fraction of the square from its top left.
    static let tipFraction = CGPoint(x: 0.05, y: 0.07)
    /// Behind the arrow only this soft shadow (or, for hover and waiting, the pink glow).
    static let shadowAlpha: CGFloat = 0.25
    static let shadowBlur: CGFloat = 3
    static let shadowOffsetY: CGFloat = 1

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
    /// Colour by elliptical distance from a point near the tip: (distance, r, g, b).
    private static let gradientCenter = CGPoint(x: 13, y: 8)
    private static let gradientXScale: CGFloat = 0.7
    private static let stops: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (1.843, 1.0000, 0.3475, 0.4635),
        (5.530, 1.0000, 0.4333, 0.5329),
        (9.216, 1.0000, 0.5514, 0.6282),
        (12.903, 1.0000, 0.6400, 0.6992),
        (16.589, 1.0000, 0.6957, 0.7431),
        (20.276, 1.0000, 0.7588, 0.7933),
        (23.963, 1.0000, 0.8227, 0.8467),
        (27.649, 1.0000, 0.8859, 0.9004),
        (31.336, 1.0000, 0.9596, 0.9659),
        (35.022, 1.0000, 0.9886, 0.9902),
        (38.709, 1.0000, 0.9980, 0.9984),
        (42.395, 1.0000, 1.0000, 1.0000),
    ]
    /// The art's light edge: white mixed in by 1.0 * exp(-distance / 2.0) units from the outline.
    private static let edgeLight: (strength: CGFloat, width: CGFloat) = (1.0, 2.0)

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
        let size = side * unit * scale
        return CGRect(x: tip.x - tipFraction.x * size, y: tip.y - (1 - tipFraction.y) * size, width: size, height: size)
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [Int: CGImage] = [:]

    /// The arrow rasterized at `pixels` square: colour computed per pixel from the stops and edge light, then
    /// masked by the outline with Core Graphics antialiasing. Cached per size.
    static func image(pixels: Int) -> CGImage? {
        cacheLock.lock()
        if let cached = cache[pixels] { cacheLock.unlock(); return cached }
        cacheLock.unlock()
        let n = max(1, min(pixels, 1024))
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        var colour = [UInt8](repeating: 255, count: n * n * 4)
        let segments = contour.indices.map { (contour[$0], contour[($0 + 1) % contour.count]) }
        for row in 0..<n {
            let v = (CGFloat(row) + 0.5) / CGFloat(n) * units
            for column in 0..<n {
                let u = (CGFloat(column) + 0.5) / CGFloat(n) * units
                let t = hypot((u - gradientCenter.x) * gradientXScale, v - gradientCenter.y)
                var (r, g, b) = sample(t)
                var distance = CGFloat.greatestFiniteMagnitude
                for (a, c) in segments {
                    let abx = c.x - a.x, aby = c.y - a.y
                    let k = max(0, min(1, ((u - a.x) * abx + (v - a.y) * aby) / max(abx * abx + aby * aby, 1e-6)))
                    distance = min(distance, hypot(u - (a.x + k * abx), v - (a.y + k * aby)))
                }
                let light = edgeLight.strength * exp(-distance / edgeLight.width)
                r += (1 - r) * light; g += (1 - g) * light; b += (1 - b) * light
                let i = (row * n + column) * 4
                colour[i] = UInt8((min(max(r, 0), 1) * 255).rounded())
                colour[i + 1] = UInt8((min(max(g, 0), 1) * 255).rounded())
                colour[i + 2] = UInt8((min(max(b, 0), 1) * 255).rounded())
            }
        }
        guard let provider = CGDataProvider(data: Data(colour) as CFData),
              let plane = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let square = CGRect(x: 0, y: 0, width: n, height: n)
        context.addPath(outline(in: square))
        context.clip()
        context.draw(plane, in: square)
        guard let masked = context.makeImage() else { return nil }
        cacheLock.lock()
        if cache.count > 16 { cache.removeAll() }
        cache[pixels] = masked
        cacheLock.unlock()
        return masked
    }

    private static func sample(_ t: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
        guard let first = stops.first, let last = stops.last else { return (1, 0.45, 0.6) }
        if t <= first.0 { return (first.1, first.2, first.3) }
        if t >= last.0 { return (last.1, last.2, last.3) }
        for index in 1..<stops.count where t <= stops[index].0 {
            let a = stops[index - 1], b = stops[index]
            let f = (t - a.0) / (b.0 - a.0)
            return (a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f, a.3 + (b.3 - a.3) * f)
        }
        return (last.1, last.2, last.3)
    }

    /// Draws the arrow filling `rect` (the art's square), rasterized at the context's device pixel size and set on
    /// whole device pixels so its edges stay one pixel wide. `pixelsPerPoint` is user-space units per point.
    /// `glowAlpha` > 0 draws PURE's pink glow in place of the soft dark shadow.
    static func drawArrow(in rect: CGRect, context: CGContext, pixelsPerPoint: CGFloat, opacity: CGFloat = 1,
                          glowAlpha: CGFloat = 0, shadow: Bool = true, lift: CGFloat = 0) {
        let ctm = context.userSpaceToDeviceSpaceTransform
        let device = max(hypot(ctm.a, ctm.b), 0.01)
        let pixels = max(1, Int((rect.width * device).rounded()))
        guard let art = image(pixels: pixels) else { return }
        let size = CGFloat(pixels) / device
        let origin = CGPoint(x: (rect.minX * device).rounded() / device, y: (rect.minY * device).rounded() / device)
        let base = pixelsPerPoint * device
        context.saveGState()
        context.setAlpha(min(max(opacity, 0), 1))
        if glowAlpha > 0 {
            let glow = PureCursorLook.glowColor
            context.setShadow(offset: .zero, blur: PureCursorLook.glowBlur * base,
                              color: CGColor(srgbRed: glow.red, green: glow.green, blue: glow.blue, alpha: min(glowAlpha, 1)))
        } else if shadow {
            // Lifted (dragging): the shadow drops further and darkens, so the arrow reads as carried.
            context.setShadow(offset: CGSize(width: 0, height: -(shadowOffsetY + 3 * lift) * base), blur: (shadowBlur + 4 * lift) * base,
                              color: CGColor(gray: 0, alpha: shadowAlpha + (PureCursorLook.dragLift.shadow - PureCursorLook.restShadow) * lift))
        }
        context.interpolationQuality = .none
        context.draw(art, in: CGRect(origin: origin, size: CGSize(width: size, height: size)))
        context.restoreGState()
    }
}

/// Every state's parameters, in PURE's menu-bar language: glow for live work, a small red dot for a problem.
enum PureCursorLook {
    /// PURE's pink: the menu bar's live glow, also the click ring and the typing caret.
    static let glowColor = CursorColor(red: 1, green: 0.45, blue: 0.6)

    private static func clamp(_ v: CGFloat) -> CGFloat { min(max(v, 0), 1) }
    private static func easeOut(_ t: CGFloat) -> CGFloat { 1 - (1 - t) * (1 - t) * (1 - t) }
    private static func smooth(_ t: CGFloat) -> CGFloat { let c = clamp(t); return c * c * (3 - 2 * c) }
    /// A spring that overshoots a little and settles: 0 at 0, about 1.08 at its peak, 1 at the end.
    private static func spring(_ t: CGFloat) -> CGFloat {
        let c = clamp(t)
        return 1 - exp(-6 * c) * cos(9 * c) * (1 - c)
    }

    // Click: a quick press, then a wave: three pink rings leave the tip one after another, each fainter and thinner,
    // with a twinkle of four sparks flying out.
    static func pressScale(press: CGFloat) -> CGFloat { 1 - 0.12 * min(max(press, 0), 1) }
    static let ringWidth: CGFloat = 1.25
    static let ringColor = glowColor
    static let ringDuration: CFTimeInterval = 0.6
    /// The first ring alone (other cursor styles use it).
    static func ring(progress: CGFloat) -> (radius: CGFloat, alpha: CGFloat) {
        let first = waves(progress: progress)[0]
        return (first.radius, first.alpha)
    }
    static func waves(progress: CGFloat) -> [(radius: CGFloat, alpha: CGFloat, width: CGFloat)] {
        let t = clamp(progress)
        return (0..<3).map { i in
            let delay = CGFloat(i) * 0.14, span: CGFloat = 1 - 0.28
            let local = clamp((t - delay) / span)
            let started = t >= delay
            let fade = (1 - local) * (1 - local)
            let alpha = started && local < 1 ? 0.55 * (1 - 0.28 * CGFloat(i)) * fade : 0
            return (3 + (13 + 3 * CGFloat(i)) * easeOut(local), alpha, ringWidth * (1 - 0.22 * CGFloat(i)))
        }
    }
    /// A soft pink disc swelling from the tip under the rings, gone by 0.5.
    static func pulse(progress: CGFloat) -> (radius: CGFloat, alpha: CGFloat) {
        let t = clamp(progress / 0.5)
        return (2 + 9 * easeOut(t), t >= 1 ? 0 : 0.22 * (1 - t) * (1 - t))
    }

    // Drag: the arrow is lifted while it carries something.
    static let restShadow: CGFloat = 0.25
    static let dragLift: (scale: CGFloat, shadow: CGFloat) = (1.08, 0.45)

    // The agent's name beside the arrow: a small black pill like Flow's.
    static let tagHeight: CGFloat = 20
    static let tagRadius: CGFloat = tagHeight / 2

    // Typing: the arrow morphs into a pink I-beam standing on the tip.
    static let beamHeight: CGFloat = 14
    /// How far the morph has gone (0 the arrow, 1 the beam): the arrow shrinks away as the beam grows in.
    /// The arrow squeezes sideways and stretches up about the tip as it becomes the beam, then hands over to it.
    static func typingMorph(blend: CGFloat) -> (arrowScaleX: CGFloat, arrowScaleY: CGFloat, arrowAlpha: CGFloat, beamScale: CGFloat, beamAlpha: CGFloat) {
        let b = smooth(blend)
        return (1 - 0.85 * b, 1 + 0.25 * b, 1 - smooth((b - 0.35) / 0.55), 0.55 + 0.45 * b, smooth((b - 0.25) / 0.6))
    }
    /// The I-beam with its serifs, centred on the tip (y up), `size` points per point.
    static func beamPath(tip: CGPoint, size: CGFloat, scale: CGFloat = 1) -> CGPath {
        let h = beamHeight * size * scale, serif = 2.6 * size * scale
        let path = CGMutablePath()
        path.move(to: CGPoint(x: tip.x, y: tip.y - h / 2)); path.addLine(to: CGPoint(x: tip.x, y: tip.y + h / 2))
        path.move(to: CGPoint(x: tip.x - serif, y: tip.y + h / 2)); path.addLine(to: CGPoint(x: tip.x + serif, y: tip.y + h / 2))
        path.move(to: CGPoint(x: tip.x - serif, y: tip.y - h / 2)); path.addLine(to: CGPoint(x: tip.x + serif, y: tip.y - h / 2))
        return path
    }
    /// The beam breathes (0.5 to 1) once a second instead of blinking hard.
    static func beamBreath(at time: CFTimeInterval) -> CGFloat {
        0.75 + 0.25 * CGFloat(cos(time / blinkPeriod * 2 * .pi))
    }

    // Waiting: the arrow draws in and a comet circles it.
    static let orbitPeriod: CFTimeInterval = 0.9
    /// The comet spins out of the arrow: its circle grows from the arrow's middle while the arrow draws in.
    static func thinkingMorph(age: CFTimeInterval) -> (arrowScale: CGFloat, arrowAlpha: CGFloat, orbitAlpha: CGFloat, orbitAngle: CGFloat, orbitRadius: CGFloat) {
        let a = smooth(CGFloat(age / 0.35))
        let angle = CGFloat(-age / orbitPeriod * 2 * .pi)
        return (1 - 0.32 * a, 1 - 0.25 * a, a, angle, 3 + 8.5 * easeOut(a))
    }

    // Hover and waiting: the menu bar's live glow (shadow rgb 1, .45, .6, blur 3.5 at 17 pt).
    static let glowBlur: CGFloat = 3.5 * PureCursorArt.side / 17
    static let hoverGlowAlpha: CGFloat = 0.7
    static let fullGlowAlpha: CGFloat = 0.95
    static let breathPeriod: Double = 1.6
    /// The menu bar's breath: opacity 0.86 to 1, glow alpha 0.45 to 0.95 with it.
    static func breath(at time: CFTimeInterval) -> (opacity: CGFloat, glowAlpha: CGFloat) {
        let phase = time.truncatingRemainder(dividingBy: breathPeriod) / breathPeriod * 2 * .pi
        let opacity = CGFloat(0.86 + 0.14 * (0.5 + 0.5 * cos(phase)))
        return (opacity, 0.45 + 0.5 * (opacity - 0.86) / 0.14)
    }

    // Typing: a slim pink caret beside the arrow's lower right, like an I-beam next to a pointer.
    static let caretWidth: CGFloat = 1.5
    static let caretHeight: CGFloat = 11
    static let caretColor = glowColor
    static let blinkPeriod: CFTimeInterval = 1
    static func caretVisible(at time: CFTimeInterval) -> Bool { time.truncatingRemainder(dividingBy: blinkPeriod) < 0.5 }
    /// The caret's frame for the art's square `art` (y up), `size` points per point.
    static func caretRect(art: CGRect, size: CGFloat) -> CGRect {
        CGRect(x: art.minX + art.width * 0.84, y: art.maxY - art.height * 0.6 - caretHeight * size,
               width: caretWidth * size, height: caretHeight * size)
    }

    // Done: the arrow morphs into a tick that draws itself with a twinkle, holds, then springs back into the arrow.
    static let doneDuration: CFTimeInterval = 1.0
    static func doneMorph(at time: CFTimeInterval) -> (arrowScale: CGFloat, arrowAlpha: CGFloat, check: CGFloat, checkAlpha: CGFloat, sparkle: CGFloat) {
        let t = CGFloat(time)
        let away = smooth(t / 0.14)                       // the arrow shrinks out
        let back = t < 0.72 ? 0 : smooth((t - 0.72) / 0.26)  // and springs back at the end
        let arrowScale = t < 0.72 ? 1 - 0.8 * away : 0.2 + 0.8 * spring(back)
        let arrowAlpha = t < 0.72 ? 1 - away : back
        let check = easeOut(clamp((t - 0.06) / 0.3))
        let checkAlpha = t < 0.06 ? 0 : (t < 0.72 ? smooth((t - 0.06) / 0.08) : 1 - smooth((t - 0.72) / 0.2))
        let sparkle = t > 0.2 && t < 0.65 ? sin((t - 0.2) / 0.45 * .pi) : 0
        return (arrowScale, arrowAlpha, check, checkAlpha, sparkle)
    }

    // Failed: a short, decaying shake (points) as the problem dot appears.
    static func shake(at time: CFTimeInterval) -> CGFloat {
        guard time > 0, time < 0.5 else { return 0 }
        return 3.5 * CGFloat(sin(time * 2 * .pi * 9) * exp(-time * 7))
    }

    // Key presses: the arrow ducks aside and a keycap with the key pops in, presses down, lets go and leaves.
    static let keyDuration: CFTimeInterval = 0.7
    static func keyMorph(at time: CFTimeInterval) -> (arrowScale: CGFloat, capAlpha: CGFloat, capScale: CGFloat) {
        let t = CGFloat(time)
        let inn = smooth(t / 0.1), out = t < 0.5 ? 0 : smooth((t - 0.5) / 0.2)
        let press: CGFloat = t < 0.1 ? 0 : (t < 0.2 ? smooth((t - 0.1) / 0.06) : 1 - smooth((t - 0.2) / 0.1))
        return (1 - 0.35 * inn * (1 - out), inn * (1 - out), (0.85 + 0.15 * inn) * (1 - 0.1 * press))
    }
    /// "cmd+shift+t" as a Mac keyboard writes it: "⇧⌘T".
    static func keyLabel(_ key: String) -> String {
        let parts = key.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        let order: [(Set<String>, String)] = [(["ctrl", "control"], "⌃"), (["option", "opt", "alt"], "⌥"),
                                               (["shift"], "⇧"), (["cmd", "command", "meta", "super"], "⌘")]
        var mods = "", rest: [String] = []
        for (names, symbol) in order where parts.contains(where: names.contains) { mods += symbol }
        for part in parts where !order.contains(where: { $0.0.contains(part) }) { rest.append(part) }
        let names: [String: String] = ["return": "↩", "enter": "↩", "escape": "esc", "esc": "esc", "tab": "⇥",
                                       "delete": "⌫", "backspace": "⌫", "forwarddelete": "⌦", "space": "space",
                                       "left": "←", "right": "→", "up": "↑", "down": "↓", "home": "↖", "end": "↘",
                                       "pageup": "⇞", "pagedown": "⇟"]
        let main = rest.map { names[$0] ?? $0.uppercased() }.joined(separator: " ")
        return mods + main
    }

    /// Hover: the arrow lifts a touch.
    static let hoverScale: CGFloat = 1.06
    static func doneGlow(at time: CFTimeInterval) -> CGFloat {
        guard time >= 0, time < doneDuration else { return 0 }
        guard time > 0.25 else { return fullGlowAlpha }
        let t = CGFloat((time - 0.25) / 0.4)
        return fullGlowAlpha * (1 - t * t * (3 - 2 * t))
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
