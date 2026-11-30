import AppKit
import CoreGraphics
import Foundation

struct SoftwareCursorGlyphRenderState {
    let rotation: CGFloat
    let cursorBodyOffset: CGVector
    let fogOffset: CGVector
    let fogOpacity: CGFloat
    let fogScale: CGFloat
    let clickProgress: CGFloat

    init(
        rotation: CGFloat,
        cursorBodyOffset: CGVector,
        fogOffset: CGVector,
        fogOpacity: CGFloat,
        fogScale: CGFloat,
        clickProgress: CGFloat
    ) {
        self.rotation = rotation
        self.cursorBodyOffset = cursorBodyOffset
        self.fogOffset = fogOffset
        self.fogOpacity = fogOpacity
        self.fogScale = fogScale
        self.clickProgress = clickProgress
    }

    var appKitDrawingState: SoftwareCursorGlyphRenderState {
        SoftwareCursorGlyphRenderState(
            rotation: -rotation,
            cursorBodyOffset: CGVector(dx: cursorBodyOffset.dx, dy: -cursorBodyOffset.dy),
            fogOffset: CGVector(dx: fogOffset.dx, dy: -fogOffset.dy),
            fogOpacity: fogOpacity,
            fogScale: fogScale,
            clickProgress: clickProgress
        )
    }
}

enum CursorInteractionFeedback: Equatable {
    case drag
    case typing
    case scroll(CGVector)

    var phase: String {
        switch self {
        case .drag: "dragging"
        case .typing: "typing"
        case .scroll: "scrolling"
        }
    }

    var completionDuration: TimeInterval {
        switch self {
        case .drag: 0.16
        case .typing, .scroll: 0.22
        }
    }

    /// An AppKit unit vector for the direction of the scroll. Input deltas use screen coordinates.
    var scrollDirection: CGVector? {
        guard case let .scroll(delta) = self else { return nil }
        let length = hypot(delta.dx, delta.dy)
        guard length.isFinite, length > 0 else { return nil }
        return CGVector(dx: delta.dx / length, dy: -delta.dy / length)
    }
}

struct CursorInteractionIndicator: Equatable {
    let feedback: CursorInteractionFeedback
    var isCompleted = false

    var phase: String {
        if feedback == .drag, isCompleted { return "dropped" }
        return feedback.phase
    }
}

/// Frame values for a click ripple centered on the actual pointer tip.
struct CursorClickRipple {
    let radius: CGFloat
    let opacity: CGFloat
    let isSecondary: Bool

    init(progress: CGFloat, strength: CGFloat, reducesMotion: Bool, isSecondary: Bool = false) {
        let time = min(max(progress, 0), 1)
        let fade = 1 - time
        // A quiet ring from the tip, like a press seen in a screen recording: small, thin, gone in one beat.
        radius = reducesMotion ? 9 : 4 + 10 * (1 - fade * fade)
        opacity = 0.55 * strength * fade * fade
        // PURE's ring: 6 -> 22 pt, eased out, fading linearly from 0.55.
        self.progress = reducesMotion ? 0.5 : time
        self.strength = strength
        self.isSecondary = isSecondary
    }

    /// 0 at the press, 1 when the ring has faded.
    let progress: CGFloat
    let strength: CGFloat
}

/// A state the cursor shows beside the arrow, apart from moving, clicking, typing, scrolling and dragging.
enum CursorStatus: String, Equatable, Sendable {
    /// Resting on a control after a hover.
    case hovering
    /// A call is running and the cursor has nothing to move: reading, waiting or checking.
    case thinking
    /// The step finished and was delivered.
    case done
    /// The step failed. Nothing is retried by the cursor; it only says so.
    case failed
    /// A key or shortcut was pressed: a keycap with the key shows beside the arrow.
    case pressing

    /// How long a one-shot mark stays; nil while it lasts until replaced.
    var lifetime: CFTimeInterval? {
        switch self {
        case .done: PureCursorLook.doneDuration
        case .failed: PureCursorLook.problemDuration
        case .pressing: PureCursorLook.keyDuration
        case .hovering, .thinking: nil
        }
    }
}

/// One drawn moment of a status.
struct CursorStatusFrame: Equatable {
    let kind: CursorStatus
    /// Seconds since the status began.
    let age: CFTimeInterval

    /// Opacity: one-shot marks fade over their last quarter.
    var fade: CGFloat {
        guard let lifetime = kind.lifetime else { return 1 }
        let left = lifetime - age
        return CGFloat(min(1, max(0, left / (lifetime * 0.25))))
    }

    /// How red the arrow's rim is after a failure: in quickly, out with the mark.
    var alert: CGFloat {
        guard kind == .failed else { return 0 }
        return CGFloat(min(1, age / 0.08)) * fade
    }
}

enum SoftwareCursorGlyphMetrics {
    static let windowSize = CGSize(width: 126, height: 126)
    static let tipAnchor = CGPoint(x: 60.35, y: 70.3)
    static let referenceImageResourceName = "official-software-cursor-window-252"

    static let pointerSize = CGSize(width: 21, height: 21)
    static let pointerOffset = CGPoint(x: 2.6, y: -3.2)
    static let targetNeutralHeading = -(3 * CGFloat.pi / 4)

    /// Screen-space (y down) heading the fallback contour must be authored at so that
    /// `pointerArtworkRotation` lands its apex on `targetNeutralHeading`.
    ///
    /// The previous -96.5 deg made the fallback point straight down (+132 deg measured) while the
    /// reference artwork rests facing upper-left, so users who run the CLI without the bundled
    /// `Resources` (every non-app build) saw a pointer rotated ~135 deg away from the cursor.
    static let proceduralContourNeutralHeading = -(CGFloat.pi / 4)
    static let pointerArtworkRotation = targetNeutralHeading - proceduralContourNeutralHeading
}

/// The cursor window: the 126 pt glyph art in the middle, with room on both sides for the name tag, which sits
/// beside the arrow (to its right, or to its left next to the right edge of a display).
enum SoftwareCursorPanelMetrics {
    static let sideRoom: CGFloat = 132
    static let glyphRect = CGRect(origin: CGPoint(x: sideRoom, y: 0), size: SoftwareCursorGlyphMetrics.windowSize)
    static let size = CGSize(width: SoftwareCursorGlyphMetrics.windowSize.width + 2 * sideRoom,
                             height: SoftwareCursorGlyphMetrics.windowSize.height)
    static let tipAnchor = CGPoint(x: SoftwareCursorGlyphMetrics.tipAnchor.x + sideRoom, y: SoftwareCursorGlyphMetrics.tipAnchor.y)
}

/// A cursor colour chosen in PURE (Settings > GODSPEED), as "#RRGGBB".
struct CursorColor: Equatable, Sendable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    init(red: CGFloat, green: CGFloat, blue: CGFloat) {
        self.red = red; self.green = green; self.blue = blue
    }

    init?(hex: String?) {
        guard var text = hex?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        red = CGFloat((value >> 16) & 0xFF) / 255
        green = CGFloat((value >> 8) & 0xFF) / 255
        blue = CGFloat(value & 0xFF) / 255
    }

    /// The same hue moved toward white by `amount` (0...1), for the softer outer glow stops.
    func lighter(_ amount: CGFloat, alpha: CGFloat) -> NSColor {
        NSColor(calibratedRed: red + (1 - red) * amount, green: green + (1 - green) * amount,
                 blue: blue + (1 - blue) * amount, alpha: alpha)
    }
}

private enum SoftwareCursorGlyphColors {
    /// Dark graphite, used when no colour is chosen.
    static let defaultBase = (red: CGFloat(0.105), green: CGFloat(0.11), blue: CGFloat(0.125))
    /// The cool blue the default cursor glows in.
    static let defaultGlow = "#5E5C60"

    /// The body's lighter top edge, so the fill reads as a soft sheen rather than a flat shape.
    static func sheen(_ tint: CursorColor?) -> NSColor {
        let base = tint ?? CursorColor(hex: "#1B1C20")!
        return base.lighter(0.20, alpha: 0.98)
    }

    static func fill(_ tint: CursorColor?) -> NSColor {
        guard let tint else {
            return NSColor(calibratedRed: defaultBase.red, green: defaultBase.green, blue: defaultBase.blue, alpha: 0.98)
        }
        return NSColor(calibratedRed: tint.red, green: tint.green, blue: tint.blue, alpha: 0.98)
    }

    static func glow(_ tint: CursorColor?, lighter amount: CGFloat, alpha: CGFloat) -> CGColor {
        let base = tint ?? CursorColor(hex: defaultGlow)!
        return base.lighter(amount, alpha: alpha).cgColor
    }

    static let pointerStroke = NSColor(calibratedWhite: 0.98, alpha: 0.96)
}

enum SoftwareCursorGlyphRenderer {
    nonisolated(unsafe) private static let referenceImage = loadReferenceCursorWindowImage()
    /// The chosen cursor colour (set from the request's cursor settings). With a colour, the cursor is
    /// drawn procedurally in that colour; without one, the original artwork is used.
    nonisolated(unsafe) static var tint: CursorColor?
    /// A recent picture of the screen under the cursor window and where it sits in the view, for the lens.
    nonisolated(unsafe) static var backdrop: (image: CGImage, rect: CGRect)?
    // The falloff curve stays the same as the cursor moves. Keep only the current tint's gradient.
    nonisolated(unsafe) private static var cachedFog: (tint: CursorColor?, gradient: CGGradient)?
    /// How much the glass enlarges what is under it.
    static let magnification: CGFloat = 1.4
    /// OPEN_COMPUTER_USE_CURSOR_STYLE: `pure` (default) draws PURE's own pointer: the red arrow of its app icon
    /// with a fine dark rim and a soft shadow, upright, every state shown on the arrow itself. `system` draws the macOS arrow, `glass` the
    /// leaning glass dart, `classic` the original grey artwork.
    enum Style: String { case pure, system, glass, classic }
    /// Read once at launch; tests may swap it.
    nonisolated(unsafe) static var style: Style = Style(
        rawValue: (ProcessInfo.processInfo.environment["OPEN_COMPUTER_USE_CURSOR_STYLE"] ?? "").lowercased()
    ) ?? .pure
    private static var usesClassicArtwork: Bool { style == .classic }
    /// Styles drawn like a person's pointer: upright, crisp, mono.
    static var isPointerStyle: Bool { style == .pure || style == .system }

    /// Whether the drawn glyph turns and leans with the motion. PURE's pointer never does, lens or not; the system
    /// arrow leans only to carry the old glass lens.
    static func rotates(lensEnabled: Bool) -> Bool {
        switch style {
        case .pure: false
        case .system: lensEnabled
        case .glass, .classic: true
        }
    }

    /// Whether the screen under the cursor is captured for the glass lens. PURE's pointer has no lens.
    static func usesBackdrop(lensEnabled: Bool) -> Bool { lensEnabled && style != .pure }

    static func draw(
        in bounds: CGRect,
        context: CGContext,
        state: SoftwareCursorGlyphRenderState,
        usesReferenceArtwork: Bool = true,
        ripple: CursorClickRipple? = nil,
        indicator: CursorInteractionIndicator? = nil,
        typingBlend: CGFloat? = nil,
        status: CursorStatusFrame? = nil,
        agentNumber: Int? = nil
    ) {
        let drawingState = state.appKitDrawingState
        let beam = typingBlend ?? (indicator?.feedback == .typing ? 1 : 0)
        if let ripple, ripple.opacity > 0, style != .pure {
            if isPointerStyle, backdrop == nil {
                drawPointerRipple(ripple, in: bounds, context: context)
            } else {
                drawClickRipple(ripple, in: bounds, context: context)
            }
        }
        if style == .pure {
            drawPure(in: bounds, context: context, press: state.clickProgress, ripple: ripple, indicator: indicator,
                     beam: beam, status: status, agentNumber: agentNumber)
            return
        }
        if let status, status.kind == .hovering {
            drawHoverRing(status, in: bounds, context: context)
        }

        context.saveGState()
        context.setAlpha(1 - beam)
        if beam > 0 { context.beginTransparencyLayer(auxiliaryInfo: nil) }
        if style == .system, backdrop == nil {
            drawSystemArrow(in: bounds, context: context, press: state.clickProgress)
        } else if let referenceImage, usesReferenceArtwork, tint == nil, usesClassicArtwork {
            drawReferenceImage(
                referenceImage,
                in: bounds,
                context: context,
                state: drawingState
            )
        } else {
            drawFog(
                in: context,
                center: CGPoint(x: bounds.midX + drawingState.fogOffset.dx, y: bounds.midY + drawingState.fogOffset.dy),
                pulse: drawingState.clickProgress,
                fogOpacity: state.fogOpacity,
                fogScale: state.fogScale
            )
            drawSmoothPointer(in: bounds, context: context, state: drawingState)
        }
        if beam > 0 { context.endTransparencyLayer() }
        context.restoreGState()
        if beam > 0 {
            context.saveGState()
            context.setAlpha(beam)
            drawInteractionIndicator(CursorInteractionIndicator(feedback: .typing), in: bounds, context: context)
            context.restoreGState()
        }
        if let indicator, indicator.feedback != .typing {
            drawInteractionIndicator(indicator, in: bounds, context: context)
        }
    }

    // MARK: PURE pointer

    static let alertColor = PureCursorLook.problemDotColor
    /// The caret's blink clock; the state sheet test pins it to an "on" moment.
    nonisolated(unsafe) static var caretClock: () -> CFTimeInterval = { CACurrentMediaTime() }

    private static func tipPoint(in bounds: CGRect) -> (tip: CGPoint, unit: CGFloat) {
        let unit = bounds.width / SoftwareCursorGlyphMetrics.windowSize.width
        return (CGPoint(x: bounds.minX + SoftwareCursorGlyphMetrics.tipAnchor.x * unit,
                        y: bounds.minY + SoftwareCursorGlyphMetrics.tipAnchor.y * unit), unit)
    }

    /// PURE's menu-bar pointer. 30 Nov 2026 ("the cursor should morph into other things"): each state changes the
    /// shape itself, the way the Flow pill morphs. Typing turns the arrow into an I-beam, waiting draws it in under a
    /// circling comet, done turns it into a tick that draws itself and springs back, failed shakes it; a click squishes
    /// it and sends a wave of rings with a twinkle.
    private static func drawPure(in bounds: CGRect, context: CGContext, press: CGFloat, ripple: CursorClickRipple?,
                                 indicator: CursorInteractionIndicator?, beam: CGFloat, status: CursorStatusFrame?,
                                 agentNumber: Int?) {
        var (tip, unit) = tipPoint(in: bounds)
        let size = unit * pointerScale
        // The click: a wave of white rings over a small glass pulse, around the tip (30 Nov 2026: no pink).
        if let ripple, ripple.opacity > 0 || ripple.progress < 1 {
            let pulse = PureCursorLook.pulse(progress: ripple.progress)
            if pulse.alpha > 0 {
                let r = pulse.radius * size
                let disc = CGRect(x: tip.x - r, y: tip.y - r, width: r * 2, height: r * 2)
                context.saveGState()
                context.setFillColor(CGColor(gray: 0.02, alpha: 1.6 * pulse.alpha * ripple.strength))
                context.fillEllipse(in: disc)
                context.setStrokeColor(CGColor(gray: 1, alpha: 2.2 * pulse.alpha * ripple.strength))
                context.setLineWidth(0.75 * size)
                context.strokeEllipse(in: disc)
                context.restoreGState()
            }
            for wave in PureCursorLook.waves(progress: ripple.progress) where wave.alpha > 0 {
                let r = wave.radius * size
                inkStroke(CGPath(ellipseIn: CGRect(x: tip.x - r, y: tip.y - r, width: r * 2, height: r * 2), transform: nil),
                          width: wave.width * size, alpha: min(1, 1.4 * wave.alpha * ripple.strength), size: size, context: context,
                          dash: ripple.isSecondary ? [2 * size, 2 * size] : nil)
            }
        }

        // How the arrow itself looks in this state.
        var arrowScale: CGFloat = 1, arrowAlpha: CGFloat = 1, glow: CGFloat = 0
        var orbit: (alpha: CGFloat, angle: CGFloat, radius: CGFloat)?
        var check: (progress: CGFloat, alpha: CGFloat, sparkle: CGFloat)?
        if let status {
            let appear = CGFloat(min(1, status.age / 0.18))
            switch status.kind {
            case .hovering:
                glow = PureCursorLook.hoverGlowAlpha * appear
                arrowScale = 1 + (PureCursorLook.hoverScale - 1) * appear
            case .thinking:
                let m = PureCursorLook.thinkingMorph(age: status.age)
                arrowScale = m.arrowScale; arrowAlpha = m.arrowAlpha
                glow = PureCursorLook.breath(at: status.age).glowAlpha * 0.6 * appear
                orbit = (m.orbitAlpha, m.orbitAngle, m.orbitRadius)
            case .done:
                let m = PureCursorLook.doneMorph(at: status.age)
                arrowScale = m.arrowScale; arrowAlpha = m.arrowAlpha
                check = (m.check, m.checkAlpha, m.sparkle)
                glow = PureCursorLook.fullGlowAlpha * m.arrowAlpha * (status.age > 0.7 ? 1 : 0)
            case .failed:
                tip.x += PureCursorLook.shake(at: status.age) * size
            case .pressing:
                arrowScale = PureCursorLook.keyMorph(at: status.age).arrowScale
            }
        }
        let typing = PureCursorLook.typingMorph(blend: beam)
        arrowScale *= PureCursorLook.pressScale(press: press)
        arrowAlpha *= typing.arrowAlpha
        let lifting = indicator?.feedback == .drag && indicator?.isCompleted == false
        if lifting { arrowScale *= PureCursorLook.dragLift.scale }

        let home = PureCursorArt.rect(tip: tip, unit: size)
        if arrowAlpha > 0.01 {
            // Scaled about the arrow's middle, so it draws in and out of the shapes that replace it; while it turns
            // into the I-beam it also squeezes sideways and stretches up about the tip.
            let art = home.insetBy(dx: home.width * (1 - arrowScale) / 2, dy: home.height * (1 - arrowScale) / 2)
            context.saveGState()
            if beam > 0.001 {
                context.translateBy(x: tip.x, y: tip.y)
                context.scaleBy(x: typing.arrowScaleX, y: typing.arrowScaleY)
                context.translateBy(x: -tip.x, y: -tip.y)
            }
            PureCursorArt.drawArrow(in: art, context: context, pixelsPerPoint: art.width / PureCursorArt.side,
                                    opacity: arrowAlpha, glowAlpha: glow, lift: lifting ? 1 : 0)
            context.restoreGState()
        }

        // Waiting: a white comet circling the arrow, bright at its head and fading along its tail, on a dark halo.
        if let orbit, orbit.alpha > 0.01 {
            let center = CGPoint(x: home.midX, y: home.midY)
            let radius = orbit.radius * size
            let segments = 14, sweep = CGFloat.pi * 0.62
            context.saveGState()
            context.setLineCap(.round)
            context.setStrokeColor(CGColor(gray: 0, alpha: PureCursorLook.haloAlpha * orbit.alpha))
            context.setLineWidth(3.2 * size)
            context.addArc(center: center, radius: radius, startAngle: orbit.angle, endAngle: orbit.angle + sweep, clockwise: false)
            context.strokePath()
            for i in 0..<segments {
                let f = CGFloat(i) / CGFloat(segments)
                let a0 = orbit.angle + sweep * f, a1 = orbit.angle + sweep * (f + 1 / CGFloat(segments))
                context.setStrokeColor(CGColor(gray: 1, alpha: orbit.alpha * (1 - f) * 0.95))
                context.setLineWidth((1.7 - 0.8 * f) * size)
                context.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: false)
                context.strokePath()
            }
            let head = CGPoint(x: center.x + cos(orbit.angle) * radius, y: center.y + sin(orbit.angle) * radius)
            context.setShadow(offset: .zero, blur: 2 * size, color: CGColor(gray: 0, alpha: 0.5 * orbit.alpha))
            context.setFillColor(CGColor(gray: 1, alpha: orbit.alpha))
            context.fillEllipse(in: CGRect(x: head.x - 1.5 * size, y: head.y - 1.5 * size, width: 3 * size, height: 3 * size))
            context.restoreGState()
        }

        // Done: the arrow turns into a small glass disc (the pill's look) and a white tick draws itself on it.
        if let check, check.alpha > 0.01 {
            let c = CGPoint(x: home.midX - 1 * size, y: home.midY + 1 * size)
            let pop = status.map { PureCursorLook.donePop(at: $0.age) } ?? 1
            let r = 8.5 * size * pop
            let disc = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.saveGState()
            context.setAlpha(check.alpha)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -1.5 * size), blur: 4 * size, color: CGColor(gray: 0, alpha: 0.32))
            context.setFillColor(CGColor(gray: 0.02, alpha: PureCursorLook.glassFill + 0.12))
            context.fillEllipse(in: disc)
            context.restoreGState()
            context.setStrokeColor(CGColor(gray: 1, alpha: 0.55))
            context.setLineWidth(0.9 * size)
            context.strokeEllipse(in: disc.insetBy(dx: 0.45 * size, dy: 0.45 * size))
            let k = 0.95 * size * pop
            let p0 = CGPoint(x: c.x - 3.6 * k, y: c.y + 0.1 * k)
            let p1 = CGPoint(x: c.x - 1.1 * k, y: c.y - 2.5 * k)
            let p2 = CGPoint(x: c.x + 3.9 * k, y: c.y + 2.9 * k)
            let l1 = hypot(p1.x - p0.x, p1.y - p0.y), l2 = hypot(p2.x - p1.x, p2.y - p1.y)
            let drawn = check.progress * (l1 + l2)
            let path = CGMutablePath()
            path.move(to: p0)
            if drawn <= l1 {
                let f = drawn / l1
                path.addLine(to: CGPoint(x: p0.x + (p1.x - p0.x) * f, y: p0.y + (p1.y - p0.y) * f))
            } else {
                let f = (drawn - l1) / l2
                path.addLine(to: p1)
                path.addLine(to: CGPoint(x: p1.x + (p2.x - p1.x) * f, y: p1.y + (p2.y - p1.y) * f))
            }
            context.setLineCap(.round); context.setLineJoin(.round)
            context.setStrokeColor(CGColor(gray: 1, alpha: 1))
            context.setLineWidth(1.9 * size)
            context.addPath(path)
            context.strokePath()
            context.endTransparencyLayer()
            context.restoreGState()
        }

        // Typing: the I-beam the arrow became, breathing on the tip.
        if typing.beamAlpha > 0.01 {
            let alpha = typing.beamAlpha * (beam >= 0.99 ? PureCursorLook.beamBreath(at: caretClock()) : 1)
            inkStroke(PureCursorLook.beamPath(tip: tip, size: size, scale: typing.beamScale), width: 1.6 * size, alpha: alpha,
                      size: size, context: context)
        }

        if let status, status.kind == .pressing, let label = keyLabel {
            let m = PureCursorLook.keyMorph(at: status.age)
            if m.capAlpha > 0.01 { drawKeycap(label, beside: home, size: size, alpha: m.capAlpha, scale: m.capScale, context: context) }
        }
        if let indicator, indicator.feedback != .typing {
            drawPureIndicator(indicator, tip: tip, size: size, context: context)
        }
        if let status, status.kind == .failed {
            let d = PureCursorLook.problemDotDiameter * size
            let dot = CGRect(x: home.maxX - 0.5 * size - d, y: home.maxY - 0.5 * size - d, width: d, height: d)
            let a = PureCursorLook.problemDotAlpha(at: status.age)
            context.setFillColor(PureCursorLook.problemDotColor.withAlphaComponent(a).cgColor)
            context.fillEllipse(in: dot)
            context.setStrokeColor(CGColor(gray: 1, alpha: 0.8 * a))
            context.setLineWidth(0.75 * size)
            context.strokeEllipse(in: dot)
        } else if let agentNumber, arrowAlpha > 0.5 {
            drawNumeral(agentNumber, art: home, size: size, context: context)
        }
    }


    /// The key being pressed, for the `pressing` state (one cursor per process, set by the overlay).
    nonisolated(unsafe) static var keyLabel: String?

    /// A small black keycap in Flow's look beside the arrow's lower right, with the key on it.
    private static func drawKeycap(_ label: String, beside art: CGRect, size: CGFloat, alpha: CGFloat, scale: CGFloat, context: CGContext) {
        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 11 * size, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(alpha),
        ])
        let textSize = text.size()
        let h = 19 * size, w = max(h, textSize.width + 12 * size)
        let center = CGPoint(x: art.maxX + w / 2 - 2 * size, y: art.minY + art.height * 0.32)
        let frame = CGRect(x: center.x - w * scale / 2, y: center.y - h * scale / 2, width: w * scale, height: h * scale)
        let r = 5.5 * size * scale
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -2 * size), blur: 5 * size, color: CGColor(gray: 0, alpha: 0.35 * alpha))
        context.setFillColor(CGColor(gray: 0.04, alpha: 0.94 * alpha))
        context.addPath(CGPath(roundedRect: frame, cornerWidth: r, cornerHeight: r, transform: nil))
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.3 * alpha))
        context.setLineWidth(0.75 * size)
        context.addPath(CGPath(roundedRect: frame.insetBy(dx: 0.4 * size, dy: 0.4 * size), cornerWidth: r, cornerHeight: r, transform: nil))
        context.strokePath()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.translateBy(x: frame.midX, y: frame.midY)
        context.scaleBy(x: scale, y: scale)
        text.draw(at: CGPoint(x: -textSize.width / 2, y: -textSize.height / 2))
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
    }

    /// Scroll and drag marks, thin and pale like the click ring.
    private static func drawPureIndicator(_ indicator: CursorInteractionIndicator, tip: CGPoint, size: CGFloat, context: CGContext) {
        let path = CGMutablePath()
        switch indicator.feedback {
        case .drag:
            path.addEllipse(in: CGRect(x: tip.x - 6 * size, y: tip.y - 6 * size, width: 12 * size, height: 12 * size))
        case .scroll:
            guard let direction = indicator.feedback.scrollDirection else { return }
            let center = CGPoint(x: tip.x - 9 * size, y: tip.y - 6 * size)
            func point(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
                CGPoint(x: center.x + (along * direction.dx - across * direction.dy) * size,
                        y: center.y + (along * direction.dy + across * direction.dx) * size)
            }
            // Two chevrons, one behind the other, pointing the way the page moves.
            path.move(to: point(-2, -3.5)); path.addLine(to: point(2, 0)); path.addLine(to: point(-2, 3.5))
            path.move(to: point(-6, -3.5)); path.addLine(to: point(-2, 0)); path.addLine(to: point(-6, 3.5))
        case .typing:
            return
        }
        inkStroke(path, width: 1.2 * size, alpha: 0.85, size: size, context: context,
                  dash: indicator.feedback == .drag && !indicator.isCompleted ? [3 * size, 2 * size] : nil)
    }

    /// White ink over a faint dark halo: the mark reads on a white page and on a black one, like the pill's text.
    private static func inkStroke(_ path: CGPath, width: CGFloat, alpha: CGFloat, size: CGFloat, context: CGContext, dash: [CGFloat]? = nil) {
        guard alpha > 0.001 else { return }
        context.saveGState()
        context.setLineCap(.round); context.setLineJoin(.round)
        if let dash { context.setLineDash(phase: 0, lengths: dash) }
        context.addPath(path)
        context.setStrokeColor(CGColor(gray: 0, alpha: PureCursorLook.haloAlpha * alpha))
        context.setLineWidth(width + 1.6 * size)
        context.strokePath()
        context.addPath(path)
        context.setStrokeColor(CGColor(gray: 1, alpha: alpha))
        context.setLineWidth(width)
        context.strokePath()
        context.restoreGState()
    }

    /// A tiny mono numeral on 60% black, beside the arrow's empty lower right.
    private static func drawNumeral(_ number: Int, art: CGRect, size: CGFloat, context: CGContext) {
        let text = NSAttributedString(string: "\(number)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: PureCursorLook.numeralPointSize * size, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
        let textSize = text.size()
        let box = CGRect(x: art.minX + art.width * 0.62, y: art.minY + art.height * 0.06,
                         width: max(textSize.width + 4 * size, 10 * size), height: 10.5 * size)
        context.saveGState()
        context.setFillColor(CGColor(gray: 0, alpha: PureCursorLook.numeralBackingAlpha))
        context.addPath(CGPath(roundedRect: box, cornerWidth: 3 * size, cornerHeight: 3 * size, transform: nil))
        context.fillPath()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        text.draw(at: CGPoint(x: box.midX - textSize.width / 2, y: box.midY - textSize.height / 2))
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
    }

    /// A click for the system arrow: a thin white ring from the tip.
    static func drawPointerRipple(_ ripple: CursorClickRipple, in bounds: CGRect, context: CGContext) {
        let (tip, unit) = tipPoint(in: bounds)
        let ring = PureCursorLook.ring(progress: ripple.progress)
        let r = ring.radius * unit
        context.saveGState()
        context.setStrokeColor(NSColor.white.withAlphaComponent(ring.alpha * ripple.strength).cgColor)
        context.setLineWidth(unit)
        context.strokeEllipse(in: CGRect(x: tip.x - r, y: tip.y - r, width: r * 2, height: r * 2))
        context.restoreGState()
    }

    /// Hovering (other styles): a still ring around the tip, faded in quickly.
    static func drawHoverRing(_ status: CursorStatusFrame, in bounds: CGRect, context: CGContext) {
        let (tip, unit) = tipPoint(in: bounds)
        let appear = CGFloat(min(1, status.age / 0.14))
        let radius = (8 + 2 * appear) * unit
        let ring = CGRect(x: tip.x - radius, y: tip.y - radius, width: radius * 2, height: radius * 2)
        context.saveGState()
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.4 * appear).cgColor)
        context.setLineWidth(2.6 * unit)
        context.strokeEllipse(in: ring)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.9 * appear).cgColor)
        context.setLineWidth(1.3 * unit)
        context.strokeEllipse(in: ring)
        context.restoreGState()
    }

    // MARK: System arrow

    /// The user's pointer size from Accessibility > Display > Pointer size (1 = normal), read at most every 2 s.
    nonisolated(unsafe) private static var pointerScaleCache: (value: CGFloat, read: CFTimeInterval) = (1, -10)
    static var pointerScale: CGFloat {
        let now = CACurrentMediaTime()
        if now - pointerScaleCache.read > 2 {
            let raw = UserDefaults(suiteName: "com.apple.universalaccess")?.double(forKey: "mouseDriverCursorSize") ?? 1
            pointerScaleCache = (raw.isFinite && raw >= 1 ? min(CGFloat(raw), 4) : 1, now)
        }
        return pointerScaleCache.value
    }

    private struct ArrowKey: Equatable { let pixelsPerPoint: CGFloat; let size: CGFloat; let tint: CursorColor? }
    nonisolated(unsafe) private static var arrowCache: (key: ArrowKey, image: CGImage, hotSpot: CGPoint, size: CGSize)?

    /// The macOS arrow (NSCursor.arrow: 28x40 pt with its own shadow, hot spot 4,2 from the top left), rendered
    /// once per display scale, pointer size and colour. A chosen colour fills the body, as macOS's own pointer
    /// colour setting does; the white outline and shadow stay.
    private static func systemArrow(pixelsPerPoint: CGFloat) -> (image: CGImage, hotSpot: CGPoint, size: CGSize)? {
        let key = ArrowKey(pixelsPerPoint: pixelsPerPoint, size: pointerScale, tint: tint)
        if let arrowCache, arrowCache.key == key { return (arrowCache.image, arrowCache.hotSpot, arrowCache.size) }
        let cursor = NSCursor.arrow
        let source = cursor.image
        let hasImage = source.size.width > 0 && source.size.height > 0
        let base = hasImage ? source.size : CGSize(width: 28, height: 40)
        let hot = hasImage ? cursor.hotSpot : CGPoint(x: 4, y: 2)
        let size = CGSize(width: base.width * key.size, height: base.height * key.size)
        let width = Int((size.width * pixelsPerPoint).rounded()), height = Int((size.height * pixelsPerPoint).rounded())
        guard width > 0, height > 0, let bitmap = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        bitmap.interpolationQuality = .high
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        if hasImage, let image = source.cgImage(forProposedRect: nil, context: nil, hints: [
            .ctm: NSAffineTransform(transform: AffineTransform(scaleByX: CGFloat(width) / base.width, byY: CGFloat(height) / base.height)),
        ]) {
            bitmap.draw(image, in: canvas)
        } else {
            drawFallbackArrow(in: bitmap, unit: CGFloat(width) / base.width, height: CGFloat(height))
        }
        if let tint { recolorArrowBody(bitmap, width: width, height: height, tint: tint) }
        guard let image = bitmap.makeImage() else { return nil }
        let hotSpot = CGPoint(x: hot.x * key.size, y: hot.y * key.size)
        arrowCache = (key, image, hotSpot, size)
        return (image, hotSpot, size)
    }

    /// The arrow outline (points, y down from the image's top left), for hosts without the system cursor image.
    private static func drawFallbackArrow(in context: CGContext, unit: CGFloat, height: CGFloat) {
        let outline: [(CGFloat, CGFloat)] = [
            (4.5, 2.5), (4.5, 22.5), (9.0, 18.3), (12.2, 25.6), (15.6, 24.1), (12.5, 17.0), (18.6, 17.0),
        ]
        let path = CGMutablePath()
        for (index, point) in outline.enumerated() {
            let p = CGPoint(x: point.0 * unit, y: height - point.1 * unit)
            if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -1 * unit), blur: 2.5 * unit,
                          color: NSColor.black.withAlphaComponent(0.45).cgColor)
        context.addPath(path)
        context.setLineJoin(.round)
        context.setLineWidth(2.2 * unit)
        context.setStrokeColor(NSColor.white.cgColor)
        context.strokePath()
        context.restoreGState()
        context.addPath(path)
        context.setFillColor(NSColor.black.cgColor)
        context.fillPath()
    }

    /// Paints the dark body in `tint`, keeping the white edge, its anti-aliasing and the soft shadow.
    private static func recolorArrowBody(_ context: CGContext, width: Int, height: Int, tint: CursorColor) {
        guard let data = context.data else { return }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = CGFloat(pixels[index + 3]) / 255
            guard alpha > 0.6 else { continue }
            // Un-premultiplied lightness: 0 in the body, 1 on the outline.
            let light = (CGFloat(pixels[index]) + CGFloat(pixels[index + 1]) + CGFloat(pixels[index + 2])) / (3 * 255 * alpha)
            let l = min(max(light, 0), 1)
            pixels[index] = UInt8(((tint.red * (1 - l) + l) * alpha * 255).rounded())
            pixels[index + 1] = UInt8(((tint.green * (1 - l) + l) * alpha * 255).rounded())
            pixels[index + 2] = UInt8(((tint.blue * (1 - l) + l) * alpha * 255).rounded())
        }
    }

    /// Draws the arrow with its hot spot on the glyph tip anchor, on whole device pixels so it stays as crisp as
    /// the real pointer. A click presses it in slightly around the tip.
    private static func drawSystemArrow(in bounds: CGRect, context: CGContext, press: CGFloat) {
        let unit = bounds.width / SoftwareCursorGlyphMetrics.windowSize.width
        let device = context.userSpaceToDeviceSpaceTransform
        let pixelsPerPoint = max(1, (hypot(device.a, device.b) / max(unit, 0.0001)).rounded())
        guard let arrow = systemArrow(pixelsPerPoint: pixelsPerPoint) else { return }
        let tip = CGPoint(x: bounds.minX + SoftwareCursorGlyphMetrics.tipAnchor.x * unit,
                          y: bounds.minY + SoftwareCursorGlyphMetrics.tipAnchor.y * unit)
        var rect = CGRect(x: tip.x - arrow.hotSpot.x * unit, y: tip.y - (arrow.size.height - arrow.hotSpot.y) * unit,
                          width: arrow.size.width * unit, height: arrow.size.height * unit)
        // Snap the image origin to the device pixel grid (a fraction of a point at most).
        let snap = { (value: CGFloat, scale: CGFloat) -> CGFloat in (value * scale).rounded() / scale }
        let deviceScale = max(hypot(device.a, device.b), 0.0001)
        rect.origin = CGPoint(x: snap(rect.minX, deviceScale), y: snap(rect.minY, deviceScale))
        context.saveGState()
        let squeeze = 1 - 0.1 * min(max(press, 0), 1)
        if squeeze < 1 {
            context.translateBy(x: tip.x, y: tip.y)
            context.scaleBy(x: squeeze, y: squeeze)
            context.translateBy(x: -tip.x, y: -tip.y)
            context.interpolationQuality = .high
        } else {
            context.interpolationQuality = .none
        }
        context.draw(arrow.image, in: rect)
        context.restoreGState()
    }

    private static func drawInteractionIndicator(_ indicator: CursorInteractionIndicator, in bounds: CGRect, context: CGContext) {
        let unit = bounds.width / SoftwareCursorGlyphMetrics.windowSize.width
        let tip = SoftwareCursorGlyphMetrics.tipAnchor
        let path = CGMutablePath()
        switch indicator.feedback {
        case .drag:
            path.addEllipse(in: CGRect(x: -6, y: -6, width: 12, height: 12))
        case .typing:
            path.move(to: CGPoint(x: 0, y: -8))
            path.addLine(to: CGPoint(x: 0, y: 8))
            path.move(to: CGPoint(x: -3.5, y: -8))
            path.addLine(to: CGPoint(x: 3.5, y: -8))
            path.move(to: CGPoint(x: -3.5, y: 8))
            path.addLine(to: CGPoint(x: 3.5, y: 8))
        case .scroll:
            guard let direction = indicator.feedback.scrollDirection else { return }
            // Place the chevron beside the pointer and aim it along the scroll delta.
            let center = CGPoint(x: -13, y: 9)
            func point(along: CGFloat, across: CGFloat) -> CGPoint {
                CGPoint(
                    x: center.x + along * direction.dx - across * direction.dy,
                    y: center.y + along * direction.dy + across * direction.dx
                )
            }
            path.move(to: point(along: -2, across: -4))
            path.addLine(to: point(along: 2, across: 0))
            path.addLine(to: point(along: -2, across: 4))
        }

        context.saveGState()
        context.translateBy(x: bounds.minX + tip.x * unit, y: bounds.minY + tip.y * unit)
        context.scaleBy(x: unit, y: unit)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        if indicator.feedback == .drag, !indicator.isCompleted {
            context.setLineDash(phase: 0, lengths: [4, 2.3])
        }
        context.addPath(path)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.7).cgColor)
        context.setLineWidth(3.2)
        context.strokePath()
        context.addPath(path)
        context.setStrokeColor((tint?.lighter(0.8, alpha: 1) ?? .white).cgColor)
        context.setLineWidth(1.5)
        context.strokePath()
        context.restoreGState()
    }

    private static func drawClickRipple(_ ripple: CursorClickRipple, in bounds: CGRect, context: CGContext) {
        let unit = bounds.width / SoftwareCursorGlyphMetrics.windowSize.width
        let center = CGPoint(
            x: bounds.minX + SoftwareCursorGlyphMetrics.tipAnchor.x * unit,
            y: bounds.minY + SoftwareCursorGlyphMetrics.tipAnchor.y * unit
        )
        let radius = ripple.radius * unit
        let ring = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.saveGState()
        if ripple.isSecondary {
            context.setLineDash(phase: 0, lengths: [2.5 * unit, 2.5 * unit])
        }
        context.setStrokeColor(NSColor.black.withAlphaComponent(ripple.opacity * 0.35).cgColor)
        context.setLineWidth(2.2 * unit)
        context.strokeEllipse(in: ring)
        context.setStrokeColor((tint?.lighter(0.75, alpha: ripple.opacity) ?? .white.withAlphaComponent(ripple.opacity)).cgColor)
        context.setLineWidth(1.1 * unit)
        context.strokeEllipse(in: ring)
        context.restoreGState()
    }

    /// The pointer as a smooth outline matching the original artwork's shape and size: a rounded dart with a
    /// small notch, dark with a soft sheen, a crisp white edge and a drop shadow.
    private static func drawSmoothPointer(in bounds: CGRect, context: CGContext, state: SoftwareCursorGlyphRenderState) {
        let unit = bounds.width / 126
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: bounds.minX + x * unit, y: bounds.minY + y * unit) }
        let tip = point(56.6, 68.4), wing = point(74.0, 62.6), notch = point(67.0, 59.3), tail = point(64.1, 51.4)
        let path = NSBezierPath()
        path.move(to: CGPoint(x: (tip.x + wing.x) / 2, y: (tip.y + wing.y) / 2))
        path.appendArc(from: wing, to: notch, radius: 1.5 * unit)
        path.appendArc(from: notch, to: tail, radius: 1.6 * unit)
        path.appendArc(from: tail, to: tip, radius: 1.5 * unit)
        path.appendArc(from: tip, to: wing, radius: 1.3 * unit)
        path.close()
        path.lineJoinStyle = .round

        let motionCompression = min(hypot(state.cursorBodyOffset.dx, state.cursorBodyOffset.dy) * 0.008, 0.018)
        let pulseCompression = state.clickProgress * 0.03
        let baseTransform = context.ctm
        context.saveGState()
        context.translateBy(x: bounds.midX + state.cursorBodyOffset.dx, y: bounds.midY + state.cursorBodyOffset.dy)
        context.rotate(by: state.rotation)
        context.scaleBy(x: 1 - motionCompression - pulseCompression, y: 1 + (pulseCompression * 0.4))
        context.translateBy(x: -bounds.midX, y: -bounds.midY)

        // Clear liquid glass: nothing grey inside, what is under it shows through slightly magnified, a light
        // caught at the tip, a faint colour split along the edge and a bright rim.
        let space = CGColorSpaceCreateDeviceRGB()
        let box = path.bounds
        let cg = path.cgPath
        let lit = CGPoint(x: box.minX, y: box.maxY), far = CGPoint(x: box.maxX, y: box.minY)
        func white(_ alpha: CGFloat) -> CGColor { NSColor(calibratedWhite: 1, alpha: alpha).cgColor }

        // A soft shadow around the glass only, so the inside stays clear.
        context.saveGState()
        context.addRect(box.insetBy(dx: -30 * unit, dy: -30 * unit))
        context.addPath(cg)
        context.clip(using: .evenOdd)
        context.setShadow(offset: CGSize(width: 0, height: -1.6 * unit), blur: (5.5 + state.clickProgress * 1.6) * unit,
                          color: NSColor.black.withAlphaComponent(0.40).cgColor)
        context.addPath(cg)
        context.setFillColor(NSColor.black.cgColor)
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(cg)
        context.clip()
        // The lens: the screen under the cursor, drawn a little larger. Skipped when no fresh picture of it exists
        // (the window is see-through, so the real screen simply shows unmagnified).
        if let backdrop {
            let glassCenter = CGPoint(x: (box.minX + box.maxX) / 2, y: (box.minY + box.maxY) / 2).applying(context.ctm).applying(baseTransform.inverted())
            context.saveGState()
            context.concatenate(context.ctm.inverted())
            context.concatenate(baseTransform)
            context.translateBy(x: glassCenter.x, y: glassCenter.y)
            context.scaleBy(x: Self.magnification, y: Self.magnification)
            context.translateBy(x: -glassCenter.x + 0.8 * unit, y: -glassCenter.y - 0.8 * unit)
            context.interpolationQuality = .high
            context.draw(backdrop.image, in: backdrop.rect)
            context.restoreGState()
        }
        let tintTop = tint?.lighter(0.6, alpha: 0.22).cgColor ?? white(0.10)
        let tintBottom = tint?.lighter(0.2, alpha: 0.10).cgColor ?? white(0)
        if let body = CGGradient(colorsSpace: space, colors: [tintTop, tintBottom] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(body, start: lit, end: far, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        if let shine = CGGradient(colorsSpace: space, colors: [white(0.50), white(0.10), white(0)] as CFArray, locations: [0, 0.45, 1]) {
            let at = CGPoint(x: box.minX + box.width * 0.22, y: box.maxY - box.height * 0.14)
            context.drawRadialGradient(shine, startCenter: at, startRadius: 0, endCenter: at, endRadius: box.width * 0.6, options: [])
        }
        if let pool = CGGradient(colorsSpace: space, colors: [
            NSColor(calibratedRed: 0.85, green: 0.93, blue: 1, alpha: 0.22).cgColor, white(0),
        ] as CFArray, locations: [0, 1]) {
            let at = CGPoint(x: box.minX + box.width * 0.60, y: box.minY + box.height * 0.32)
            context.drawRadialGradient(pool, startCenter: at, startRadius: 0, endCenter: at, endRadius: box.width * 0.32, options: [])
        }
        // Thickness: a light inner edge, and a faint darker one beside it.
        context.setLineJoin(.round)
        context.addPath(cg)
        context.setStrokeColor(white(0.18))
        context.setLineWidth(2.2 * unit)
        context.strokePath()
        context.translateBy(x: -0.9 * unit, y: 0.9 * unit)
        context.addPath(cg)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.10).cgColor)
        context.setLineWidth(1.2 * unit)
        context.strokePath()
        context.restoreGState()

        // The colour split at the edge.
        for (dx, dy, color) in [
            (0.5, -0.5, NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.36, alpha: 0.27)),
            (-0.5, 0.5, NSColor(calibratedRed: 0.36, green: 0.72, blue: 1.0, alpha: 0.29)),
            (0.5, 0.5, NSColor(calibratedRed: 0.72, green: 0.50, blue: 1.0, alpha: 0.15)),
        ] {
            context.saveGState()
            context.translateBy(x: CGFloat(dx) * unit, y: CGFloat(dy) * unit)
            context.addPath(cg)
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(1.0 * unit)
            context.setLineJoin(.round)
            context.strokePath()
            context.restoreGState()
        }
        // The rim: brightest toward the light.
        context.saveGState()
        context.addPath(cg.copy(strokingWithWidth: 1.15 * unit, lineCap: .round, lineJoin: .round, miterLimit: 4))
        context.clip()
        if let rim = CGGradient(colorsSpace: space, colors: [white(1), white(0.92), white(0.85)] as CFArray, locations: [0, 0.5, 1]) {
            context.drawLinearGradient(rim, start: lit, end: far, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        context.restoreGState()
        context.restoreGState()
    }

    private static func drawReferenceImage(
        _ image: NSImage,
        in bounds: CGRect,
        context: CGContext,
        state: SoftwareCursorGlyphRenderState
    ) {
        let motionCompression = min(hypot(state.cursorBodyOffset.dx, state.cursorBodyOffset.dy) * 0.008, 0.018)
        let pulseCompression = state.clickProgress * 0.03

        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(
            x: bounds.midX + state.cursorBodyOffset.dx,
            y: bounds.midY + state.cursorBodyOffset.dy
        )
        context.rotate(by: state.rotation)
        context.scaleBy(
            x: 1 - motionCompression - pulseCompression,
            y: 1 + (pulseCompression * 0.4)
        )
        context.translateBy(x: -bounds.midX, y: -bounds.midY)
        image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
        context.restoreGState()
    }

    private static func drawFog(
        in context: CGContext,
        center: CGPoint,
        pulse: CGFloat,
        fogOpacity: CGFloat,
        fogScale: CGFloat
    ) {
        // A white halo that fades like a soft light: a bell curve, so there is no ring or flat patch in it.
        let radius = (22 * fogScale) + (pulse * 3)
        let peak = min(0.55 * max(0.5, min(fogOpacity / 0.12, 1.5)) + pulse * 0.2, 0.9)
        guard let gradient = fogGradient() else { return }
        context.saveGState()
        context.setAlpha(peak)
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        context.restoreGState()
    }

    private static func fogGradient() -> CGGradient? {
        if let cachedFog, cachedFog.tint == tint { return cachedFog.gradient }
        let base = tint?.lighter(0.55, alpha: 1) ?? NSColor.white
        let falloff: CGFloat = 4.2
        let floor = exp(-falloff)
        let locations = (0...24).map { CGFloat($0) / 24 }
        let colors = locations.map { t in
            base.withAlphaComponent((exp(-falloff * t * t) - floor) / (1 - floor)).cgColor
        }
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: locations
        ) else { return nil }
        cachedFog = (tint, gradient)
        return gradient
    }

    private static func drawPointer(
        in context: CGContext,
        center: CGPoint,
        rotation: CGFloat,
        clickProgress: CGFloat,
        cursorBodyOffset: CGVector,
        boundsMidpoint: CGPoint
    ) {
        let pointerRect = CGRect(
            x: center.x - (SoftwareCursorGlyphMetrics.pointerSize.width / 2),
            y: center.y - (SoftwareCursorGlyphMetrics.pointerSize.height / 2),
            width: SoftwareCursorGlyphMetrics.pointerSize.width,
            height: SoftwareCursorGlyphMetrics.pointerSize.height
        )
        let outerPath = pointerPath(in: pointerRect)

        context.saveGState()
        context.translateBy(
            x: boundsMidpoint.x + cursorBodyOffset.dx,
            y: boundsMidpoint.y + cursorBodyOffset.dy
        )
        context.rotate(by: rotation)
        context.scaleBy(x: 1 - (clickProgress * 0.04), y: 1 + (clickProgress * 0.02))
        context.translateBy(
            x: -(boundsMidpoint.x + cursorBodyOffset.dx),
            y: -(boundsMidpoint.y + cursorBodyOffset.dy)
        )
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: SoftwareCursorGlyphMetrics.pointerArtworkRotation)
        context.translateBy(x: -center.x, y: -center.y)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 4.5 + (clickProgress * 1.6)
        shadow.shadowOffset = CGSize(width: 0, height: -1.0)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.34)
        shadow.set()
        NSColor.black.withAlphaComponent(0.20).setFill()
        outerPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        if let gradient = NSGradient(starting: SoftwareCursorGlyphColors.sheen(tint), ending: SoftwareCursorGlyphColors.fill(tint)) {
            gradient.draw(in: outerPath, angle: -90)
        } else {
            SoftwareCursorGlyphColors.fill(tint).setFill()
            outerPath.fill()
        }

        SoftwareCursorGlyphColors.pointerStroke.setStroke()
        outerPath.lineWidth = 1.45
        outerPath.lineJoinStyle = .round
        outerPath.lineCapStyle = .round
        outerPath.stroke()

        context.restoreGState()
    }

    private static func pointerPath(in rect: CGRect) -> NSBezierPath {
        let contourRows: [(y: CGFloat, minX: CGFloat, maxX: CGFloat)] = [
            (39, 17, 21), (38, 16, 22), (37, 15, 22), (36, 15, 23), (35, 15, 24),
            (34, 15, 24), (33, 14, 25), (32, 14, 25), (31, 14, 26), (30, 14, 27),
            (29, 13, 29), (28, 13, 31), (27, 13, 34), (26, 13, 36), (25, 13, 37),
            (24, 12, 37), (23, 12, 37), (22, 12, 37), (21, 12, 37), (20, 12, 36),
            (19, 11, 36), (18, 11, 34), (17, 11, 32), (16, 11, 30), (15, 10, 27),
            (14, 10, 25), (13, 10, 23), (12, 11, 21), (11, 11, 19), (10, 13, 16),
        ]
        let sourceMinX: CGFloat = 10
        let sourceMaxX: CGFloat = 38
        let sourceMinY: CGFloat = 10
        let sourceMaxY: CGFloat = 39

        func mappedPoint(x: CGFloat, y: CGFloat) -> CGPoint {
            CGPoint(
                x: rect.minX + ((x - sourceMinX) / (sourceMaxX - sourceMinX) * rect.width),
                y: rect.minY + ((y - sourceMinY) / (sourceMaxY - sourceMinY) * rect.height)
            )
        }

        let leftBoundary = contourRows.map { mappedPoint(x: $0.minX, y: $0.y) }
        let rightBoundary = contourRows.reversed().map { mappedPoint(x: $0.maxX, y: $0.y) }

        let path = NSBezierPath()
        path.move(to: leftBoundary[0])
        leftBoundary.dropFirst().forEach { path.line(to: $0) }
        rightBoundary.forEach { path.line(to: $0) }
        path.close()
        path.lineJoinStyle = .round
        return path
    }
}

func loadReferenceCursorWindowImage() -> NSImage? {
    if let bundledReference = Bundle.main.url(
        forResource: SoftwareCursorGlyphMetrics.referenceImageResourceName,
        withExtension: "png"
    ), let image = NSImage(contentsOf: bundledReference) {
        return image
    }

    let fileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let repoRoot = fileURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let referenceURL = repoRoot
        .appendingPathComponent("docs/references/codex-computer-use-reverse-engineering/assets/extracted-2026-04-19/\(SoftwareCursorGlyphMetrics.referenceImageResourceName).png")

    return NSImage(contentsOf: referenceURL)
}
