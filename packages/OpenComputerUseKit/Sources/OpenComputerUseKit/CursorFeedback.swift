import AppKit
import QuartzCore

/// Times are measured on the presentation clock, independent of input delivery and refresh rate.
enum PureCursorLook {
    static let tagHeight: CGFloat = 18
    static let tagRadius = tagHeight / 2
    static let restDelay: TimeInterval = 1.6
    static let restAlpha: CGFloat = 0.35
    static let restShadow: CGFloat = 0.29
    static let dragLift: (scale: CGFloat, shadow: CGFloat) = (1.08, 0.41)
    static let hoverScale: CGFloat = 1.055
    static let numeralPointSize: CGFloat = 10
    static let beamHeight: CGFloat = 15
    static let typingDuration: CFTimeInterval = 0.19
    static let ringDuration: CFTimeInterval = 0.49
    static let doneDuration: CFTimeInterval = 1.0
    static let keyDuration: CFTimeInterval = 0.7
    static let problemDuration: CFTimeInterval = 1.6
    static let errorDiameter: CGFloat = 11.6
    static let errorColor = NSColor(srgbRed: 0xE5 / 255.0, green: 0x30 / 255.0, blue: 0x4F / 255.0, alpha: 1)

    static func smooth(_ t: CGFloat) -> CGFloat {
        let v = min(1, max(0, t))
        return v * v * (3 - 2 * v)
    }

    static func pressDepth(at fraction: CGFloat) -> CGFloat {
        min(smooth(fraction / 0.24), smooth((1 - fraction) / 0.76))
    }

    static func pressScale(press: CGFloat) -> CGFloat { 1 - 0.12 * min(1, max(0, press)) }

    static func ring(progress: CGFloat) -> (radius: CGFloat, alpha: CGFloat) {
        let t = min(1, max(0, progress))
        let out = 1 - pow(1 - t, 3)
        return (3.4 + 14 * out, 0.86 * (1 - smooth(t)))
    }

    /// The two silhouettes overlap around the same point. An interrupted handoff can reverse at any time.
    static func typingMorph(blend: CGFloat) -> (arrowScaleX: CGFloat, arrowScaleY: CGFloat, arrowAlpha: CGFloat,
                                               beamScale: CGFloat, beamAlpha: CGFloat) {
        let mix = smooth(blend)
        let size = 1 - 0.32 * mix
        return (size, size, 1 - smooth((blend - 0.18) / 0.82), 0.78 + 0.22 * mix, smooth(blend / 0.82))
    }

    static func beamPath(tip: CGPoint, size: CGFloat, scale: CGFloat = 1) -> CGPath {
        let u = size * scale, h = beamHeight * u / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: tip.x, y: tip.y - h))
        path.addLine(to: CGPoint(x: tip.x, y: tip.y + h))
        for sign: CGFloat in [-1, 1] {
            let y = tip.y + sign * h
            path.move(to: CGPoint(x: tip.x - 2.5 * u, y: y))
            path.addQuadCurve(to: CGPoint(x: tip.x, y: y - 0.9 * sign * u), control: CGPoint(x: tip.x, y: y))
            path.addQuadCurve(to: CGPoint(x: tip.x + 2.5 * u, y: y), control: CGPoint(x: tip.x, y: y))
        }
        return path
    }

    static func beamBreath(at time: CFTimeInterval) -> CGFloat {
        0.88 + 0.12 * cos(2 * .pi * time / 1.12)
    }

    static func waitingBadge(age: CFTimeInterval) -> (alpha: CGFloat, scale: CGFloat, dots: [CGFloat]) {
        let ease = smooth(age / 0.16)
        let dots = (0..<3).map { index -> CGFloat in
            let wave = cos(2 * .pi * (age / 1.06 - Double(index) / 3))
            return 0.42 + 0.58 * pow(0.5 + 0.5 * wave, 1.6)
        }
        return (ease, 0.82 + 0.18 * ease, dots)
    }

    static func doneBadge(at time: CFTimeInterval) -> (alpha: CGFloat, scale: CGFloat, check: CGFloat) {
        let enter = smooth(time / 0.13)
        let exit = smooth((time - 0.78) / 0.22)
        let check = 1 - pow(1 - min(1, max(0, (time - 0.035) / 0.30)), 2)
        return (enter * (1 - exit), 0.9 + 0.10 * enter, check)
    }

    static func shake(at time: CFTimeInterval) -> CGFloat {
        guard time > 0, time < 0.4 else { return 0 }
        return 2.4 * sin(2 * .pi * 7 * time) * exp(-time * 9)
    }

    static func errorAlpha(at time: CFTimeInterval) -> CGFloat {
        guard time >= 0 else { return 0 }
        return 1 - smooth((time - (problemDuration - 0.2)) / 0.2)
    }

    static func keyMorph(at time: CFTimeInterval) -> (arrowScale: CGFloat, capAlpha: CGFloat, capScale: CGFloat) {
        let appear = smooth(time / 0.09)
        let release = smooth((time - 0.5) / 0.2)
        let down = smooth((time - 0.07) / 0.07) * (1 - smooth((time - 0.17) / 0.13))
        return (1, appear * (1 - release), 0.92 + 0.08 * appear - 0.12 * down)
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
}

/// A reversible transition driven by the cursor's display link. Switching directions
/// starts at the last displayed blend. There is no second timer competing with travel.
struct CursorTypingTransition {
    private var start: CFTimeInterval = 0
    private var from: CGFloat = 0
    private var destination: CGFloat = 0
    private(set) var value: CGFloat = 0
    var isMoving: Bool { value != destination }

    mutating func update(typing: Bool, at now: CFTimeInterval, duration: CFTimeInterval) {
        let next: CGFloat = typing ? 1 : 0
        if next != destination {
            from = value
            destination = next
            start = now
        }
        let span = duration * abs(destination - from)
        if span <= 0 || now >= start + span {
            value = destination
        } else {
            value = from + (destination - from) * PureCursorLook.smooth((now - start) / span)
        }
    }
}

struct CursorRetirement {
    let start: CFTimeInterval
    let opacity: CGFloat
    static let duration: CFTimeInterval = 0.18

    func alpha(at time: CFTimeInterval) -> CGFloat {
        opacity * (1 - PureCursorLook.smooth((time - start) / Self.duration))
    }
}

/// Retire the label before the pointer. The contrast is still there while an agent
/// is active, but a parked tag stops masking text before the idle timeout.
struct CursorRest {
    let start: CFTimeInterval
    static let duration: CFTimeInterval = 0.36

    func frame(at time: CFTimeInterval) -> (arrow: CGFloat, caption: CGFloat) {
        let t = (time - start) / Self.duration
        return (1 - (1 - PureCursorLook.restAlpha) * PureCursorLook.smooth(t),
                1 - PureCursorLook.smooth(t / 0.76))
    }
}
