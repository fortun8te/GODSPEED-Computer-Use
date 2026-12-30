import AppKit

/// Local coordinates in the cursor view. A nil viewport is used by standalone glyph renders.
struct CursorPresentation {
    var name: String?
    var viewport: CGRect?
    var target: CGRect?
    var appearance = CursorAppearance()
    var pointerScale: CGFloat?
    var light: CGFloat = 0
    var travel = CursorTravelPose()
    var awaitingDrop = false
    var tint: CursorColor?
    var captionOpacity: CGFloat = 1
    var accessoryWidth: CGFloat?
    var reserved: [CGRect] = []
}

/// Keep the name and the current action on one contiguous surface. Measure the final width
/// before choosing a side, so a key appearing near an edge never flips halfway through a press.
enum CursorCaption {
    enum Mark: Equatable {
        case waiting, verified, sent, failed, uncertain, drag, scroll(CGVector), key(String)

        static func resolve(status: CursorStatus?, label: String?, indicator: CursorInteractionIndicator?,
                            awaitingDrop: Bool) -> Mark? {
            // A fast scroll may begin, finish and receive its receipt on one tick. Keep
            // the direction legible through the completion dwell, except on failure.
            if let direction = indicator?.feedback.scrollDirection, status != .failed, status != .uncertain {
                return .scroll(direction)
            }
            switch status {
            case .failed: return .failed
            case .uncertain: return .uncertain
            case .done: return .verified
            case .delivered: return .sent
            case .pressing:
                guard let label, !label.isEmpty else { return nil }
                return .key(label)
            case .thinking: return .waiting
            case .hovering, nil: break
            }
            guard let indicator else { return nil }
            if indicator.isCompleted { return .sent }
            if awaitingDrop { return .waiting }
            switch indicator.feedback {
            case .drag: return .drag
            case .typing: return nil // the I-beam is the action
            case .scroll: return indicator.feedback.scrollDirection.map(Mark.scroll)
            }
        }
    }

    /// The extension belongs to the capsule, not to an individual mark. A wait
    /// becoming a check keeps the same width instead of closing and reopening.
    struct Motion {
        private var start: CFTimeInterval = 0
        private var from: CGFloat = 0
        private var end: CGFloat = 0
        private var lastMark: Mark?
        private(set) var width: CGFloat = 0
        var isMoving: Bool { width != end }

        mutating func update(mark: Mark?, at time: CFTimeInterval, reduced: Bool) {
            if mark != lastMark {
                lastMark = mark
                let desired: CGFloat
                switch mark {
                case .key(let value): desired = min(110, max(12, ceil(text(value, font: keyFont).size().width))) + 12
                case nil: desired = 0
                default: desired = 24
                }
                if desired != end {
                    start = time
                    from = width
                    end = desired
                }
            }
            if reduced || time - start >= 0.145 {
                width = end
            } else {
                let t = PureCursorLook.smooth((time - start) / 0.145)
                width = from + (end - from) * t
            }
        }
    }

    struct Placement {
        let frame: CGRect
        let onLeft: Bool
    }

    /// The anchor sits in the gap below the pointer. The opposite side and the space
    /// above the control are available on small displays and near screen boundaries.
    static func place(tip: CGPoint, pointerSize: CGFloat, width: CGFloat, height: CGFloat,
                      viewport: CGRect, target: CGRect?, reserved: [CGRect] = []) -> Placement? {
        guard !viewport.isNull, viewport.width >= width, viewport.height >= height,
              width > 0, height > 0, viewport.contains(tip) || viewport.insetBy(dx: -4, dy: -4).contains(tip) else { return nil }
        let right = tip.x + max(17, 0.88 * pointerSize + 2.5)
        let left = tip.x - 7 - width
        let below = tip.y - max(17, 0.73 * pointerSize + 5) - height / 2
        let above = tip.y + 6
        let obstacle = target.flatMap { $0.width > 0 && $0.height > 0 ? $0.insetBy(dx: -2, dy: -2) : nil }
        let extraBelow = min(below, (obstacle?.minY ?? tip.y) - height)
        let extraAbove = max(above, obstacle?.maxY ?? above)
        let preferred = [(right, below), (right, extraBelow), (left, below), (right, extraAbove),
                         (left, extraBelow), (left, extraAbove), (right, above), (left, above)]
        var fallback: Placement?
        var bestCost = CGFloat.greatestFiniteMagnitude
        for (x, y) in preferred {
            let frame = CGRect(x: x, y: y, width: width, height: height)
            guard viewport.contains(frame) else { continue }
            let candidate = Placement(frame: frame, onLeft: x < tip.x)
            // Very large text areas should not push the name to the far side of the panel.
            guard abs(frame.midY - tip.y) <= max(40, pointerSize + 22) else { continue }
            let cost = reserved.reduce(CGFloat(0)) { sum, other in
                let covered = frame.intersection(other)
                return covered.isNull ? sum : sum + covered.width * covered.height
            } + (obstacle?.intersects(frame) == true ? width * height : 0)
            if cost == 0 { return candidate }
            if cost < bestCost {
                bestCost = cost
                fallback = candidate
            }
        }
        if let fallback { return fallback }
        // Large accessibility pointers and very long commands can leave room only above or below.
        let x = min(max(right, viewport.minX), viewport.maxX - width)
        for y in [above, tip.y - pointerSize - height - 4] {
            let frame = CGRect(x: x, y: y, width: width, height: height)
            if viewport.contains(frame) { return Placement(frame: frame, onLeft: frame.midX < tip.x) }
        }
        return nil
    }

    private static var nameFont: NSFont {
        NSFont(name: "Figtree-SemiBold", size: 11) ?? NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    }
    private static var keyFont: NSFont { NSFont.systemFont(ofSize: 11, weight: .semibold) }

    private static func text(_ string: String, font: NSFont) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: string, attributes: [
            .font: font, .foregroundColor: NSColor.white, .paragraphStyle: style,
        ])
    }

    private static func drawText(_ string: NSAttributedString, frame: CGRect) {
        guard frame.width > 0 else { return }
        let h = ceil(string.size().height)
        let rect = CGRect(x: frame.minX, y: (frame.midY - h / 2).rounded(), width: frame.width, height: h)
        string.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    static func draw(tip: CGPoint, pointerSize: CGFloat, agentNumber: Int?, status: CursorStatusFrame?,
                     indicator: CursorInteractionIndicator?, label: String?, presentation p: CursorPresentation,
                     in c: CGContext) {
        guard p.captionOpacity > 0.001 else { return }
        let mark = Mark.resolve(status: status?.kind, label: label, indicator: indicator, awaitingDrop: p.awaitingDrop)
        let identity = p.name ?? agentNumber.map(String.init)
        guard identity != nil || mark != nil else { return }
        let available = p.viewport ?? CGRect(x: tip.x - 186, y: tip.y - 65, width: 372, height: 118)
        let font = p.name == nil ? NSFont.monospacedDigitSystemFont(ofSize: PureCursorLook.numeralPointSize, weight: .semibold) : nameFont
        let name = identity.map { text($0, font: font) }
        var key: NSAttributedString?
        if case let .key(value) = mark { key = text(value, font: keyFont) }
        let height: CGFloat = name == nil ? 17 : PureCursorLook.tagHeight
        let padding: CGFloat = name == nil ? 5 : 8
        let gap: CGFloat = name != nil && mark != nil ? 12 : 0
        let room = max(available.maxX - tip.x - max(17, 0.88 * pointerSize + 2.5), tip.x - available.minX - 7)
        let budget = floor(min(169, room)) - 2 * padding - gap
        guard budget >= 9 else { return }
        let nameNatural = ceil(name?.size().width ?? 0)
        let markNatural: CGFloat = mark == nil ? 0 : max(12, ceil(key?.size().width ?? 0))
        let markWidth = min(markNatural, max(12, budget - min(nameNatural, 43)))
        let nameWidth = max(0, min(budget - markWidth, nameNatural))
        let baseWidth = 2 * padding + nameWidth
        let reservedWidth = name == nil ? 0 : min(max(0, p.accessoryWidth ?? 0), budget + gap - nameWidth)
        let full = max(height, baseWidth + max(gap + markWidth, reservedWidth))
        guard let placement = place(tip: tip, pointerSize: pointerSize, width: full, height: height,
                                    viewport: available, target: p.target, reserved: p.reserved) else { return }

        let reduced = p.appearance.reducedMotion
        let age = status?.age ?? 0
        var strength: CGFloat = 1, scale: CGFloat = 1
        if !reduced, indicator?.feedback.scrollDirection == nil {
            switch status?.kind {
            case .thinking:
                let wait = PureCursorLook.waitingBadge(age: age)
                strength = wait.alpha
                scale = wait.scale
            case .done:
                let done = PureCursorLook.doneBadge(at: age)
                strength = done.alpha
                scale = done.scale
            case .delivered: strength = PureCursorLook.smooth(age / 0.09) * (status?.fade ?? 1)
            case .pressing:
                let press = PureCursorLook.keyMorph(at: age)
                strength = press.capAlpha
                scale = press.capScale
            case .failed, .uncertain: strength = PureCursorLook.errorAlpha(at: age)
            default: break
            }
        }
        guard name != nil || strength > 0.001 else { return }

        let frame = placement.frame
        let shown = p.accessoryWidth == nil ? (gap + markWidth) * strength : reservedWidth
        let width = name == nil ? full : max(height, min(full, baseWidth + shown))
        let box = CGRect(x: placement.onLeft ? frame.maxX - width : frame.minX, y: frame.minY,
                         width: width, height: height)
        c.saveGState()
        defer { c.restoreGState() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        let opacity = p.captionOpacity * (name == nil ? strength : 1)
        if opacity < 1 {
            c.setAlpha(opacity)
            c.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        CursorGlass.capsule(box, appearance: p.appearance, tint: p.tint, in: c)
        if let name {
            let x = placement.onLeft ? box.maxX - padding - nameWidth : box.minX + padding
            drawText(name, frame: CGRect(x: x, y: box.minY, width: nameWidth, height: height))
        }
        if let mark, strength > 0.001 {
            // The label grows away from the tip. Text is never stretched as its container changes width.
            c.saveGState()
            c.addPath(CGPath(roundedRect: box, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
            c.clip()
            let middle = name == nil ? box.midX : (placement.onLeft ? box.minX + padding + markWidth / 2
                                                                   : box.maxX - padding - markWidth / 2)
            if name != nil {
                let edge = placement.onLeft ? frame.maxX - padding - nameWidth - gap / 2
                                            : frame.minX + padding + nameWidth + gap / 2
                c.setAlpha(strength)
                c.setFillColor(CGColor(gray: 1, alpha: p.appearance.highContrast ? 0.75 : 0.31))
                c.fill(CGRect(x: edge, y: box.midY - 5, width: 0.65, height: 10))
                c.clip(to: CGRect(x: placement.onLeft ? box.minX : edge + 1, y: box.minY,
                                  width: max(0, width - nameWidth - padding - gap / 2 - 1), height: height))
            }
            let shake = !reduced && mark == .failed ? PureCursorLook.shake(at: age) : 0
            c.translateBy(x: middle + shake, y: box.midY)
            c.scaleBy(x: scale, y: scale)
            if let key {
                drawText(key, frame: CGRect(x: -markWidth / 2, y: -height / 2, width: markWidth, height: height))
            } else {
                drawMark(mark, age: age, reduced: reduced, in: c)
            }
            c.restoreGState()
        }
        if opacity < 1 { c.endTransparencyLayer() }
    }

    private static func drawMark(_ mark: Mark, age: CFTimeInterval, reduced: Bool, in c: CGContext) {
        c.setFillColor(.white)
        c.setStrokeColor(.white)
        c.setLineWidth(1.42)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        func line(_ points: [(CGFloat, CGFloat)]) {
            c.beginPath()
            c.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
            c.strokePath()
        }
        switch mark {
        case .waiting:
            let dots = reduced ? [CGFloat](repeating: 1, count: 3) : PureCursorLook.waitingBadge(age: age).dots
            for (i, value) in dots.enumerated() {
                let r = 1.15 + 0.26 * value
                c.setFillColor(CGColor(gray: 1, alpha: value))
                c.fillEllipse(in: CGRect(x: CGFloat(i - 1) * 4.4 - r, y: -r, width: r * 2, height: r * 2))
            }
        case .verified:
            let progress = reduced ? 1 : PureCursorLook.doneBadge(at: age).check
            let a = min(1, progress / 0.35), b = max(0, (progress - 0.35) / 0.65)
            c.setLineWidth(1.8)
            var points: [(CGFloat, CGFloat)] = [(-4.1, 0), (-4.1 + 3.0 * a, -2.95 * a)]
            if b > 0 { points.append((-1.1 + 5.4 * b, -2.95 + 6.15 * b)) }
            line(points)
        case .sent:
            // Contact acknowledged, distinct from a verified check and from a download icon.
            c.setLineWidth(1.15)
            c.strokeEllipse(in: CGRect(x: -4.1, y: -4.1, width: 8.2, height: 8.2))
            c.fillEllipse(in: CGRect(x: -1.55, y: -1.55, width: 3.1, height: 3.1))
        case .failed:
            c.setFillColor(PureCursorLook.errorColor.cgColor)
            let d = PureCursorLook.errorDiameter
            c.fillEllipse(in: CGRect(x: -d / 2, y: -d / 2, width: d, height: d))
            line([(-2, -2), (2, 2)])
            line([(-2, 2), (2, -2)])
        case .uncertain:
            c.move(to: CGPoint(x: -2.5, y: 2.2))
            c.addCurve(to: CGPoint(x: 0, y: -1), control1: CGPoint(x: -1.4, y: 6.9),
                       control2: CGPoint(x: 5.9, y: 3.8))
            c.strokePath()
            c.fillEllipse(in: CGRect(x: -0.95, y: -4.1, width: 1.9, height: 1.9))
        case .drag:
            for x: CGFloat in [-1.85, 1.85] {
                for y: CGFloat in [-3.6, 0, 3.6] {
                    c.fillEllipse(in: CGRect(x: x - 1.1, y: y - 1.1, width: 2.2, height: 2.2))
                }
            }
        case let .scroll(direction):
            c.rotate(by: atan2(direction.dy, direction.dx) - .pi / 2)
            line([(-3.4, 0.75), (0, 3.65), (3.4, 0.75)])
            c.setStrokeColor(CGColor(gray: 1, alpha: 0.65))
            line([(-3.4, -3.4), (0, -0.5), (3.4, -3.4)])
        case .key: break
        }
    }
}

/// Local deformation about the hotspot. Travel never changes the event position.
struct CursorTravelPose: Equatable {
    var axis: CGFloat = 0
    var stretch: CGFloat = 0
    var tilt: CGFloat = 0
    var squash: CGFloat?

    init(velocity: CGVector = .zero, angle: CGFloat = 0) {
        let speed = hypot(velocity.dx, velocity.dy)
        guard speed.isFinite, angle.isFinite, speed > 40 else { return }
        let amount = min(1, (speed - 40) / 1500)
        axis = atan2(velocity.dy, velocity.dx)
        stretch = amount * 0.12
        tilt = max(-0.18, min(0.18, -angle)) * amount
    }

    func transform(around tip: CGPoint) -> CGAffineTransform {
        guard stretch != 0 || tilt != 0 else { return .identity }
        return CGAffineTransform(translationX: tip.x, y: tip.y)
            .rotated(by: axis)
            .scaledBy(x: 1 + stretch, y: squash.map { 1 - $0 } ?? (1 / (1 + stretch)))
            .rotated(by: tilt - axis)
            .translatedBy(x: -tip.x, y: -tip.y)
    }
}
