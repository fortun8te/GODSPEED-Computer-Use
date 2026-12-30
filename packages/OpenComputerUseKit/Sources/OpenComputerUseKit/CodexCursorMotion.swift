import CoreGraphics
import Foundation

/// Closed-form underdamped step response. Time belongs to the presentation clock, so a
/// dropped frame or variable refresh never changes the path or introduces a catch-up loop.
struct CodexCursorMotion {
    static let scootLimit: CGFloat = 196
    let scoot: Bool
    let duration: Double

    private let decay: CGFloat
    private let frequency: CGFloat
    private let initial: CGFloat
    private let clockScale: CGFloat
    private let sineWeight: CGFloat
    private let entrySlope: CGFloat

    init(distance: CGFloat, length: CGFloat, path: CursorMotionPath?, direction: CGVector, speed: CGFloat,
         queued: Int, carried: CGFloat, fixedDuration: Double? = nil) {
        scoot = distance <= Self.scootLimit
        let response: CGFloat
        if scoot {
            response = 0.24
        } else {
            let m = path?.measure(bounds: nil)
            let excess = ((length / distance - 1) / 0.55).clamped(to: 0...1)
            let turn = ((m?.totalTurn ?? 0) / (1.4 * .pi)).clamped(to: 0...1)
            let energy = ((m?.angleChangeEnergy ?? 0) / 1.25).clamped(to: 0...1)
            let curve = 0.42 * excess + 0.38 * turn + 0.20 * energy
            let alignment = ((-0.08 - direction.dx * cos(134 * CGFloat.pi / 180)
                - direction.dy * sin(134 * CGFloat.pi / 180)) / 0.92).clamped(to: 0...1)
            let span = ((length - 180) / 760).clamped(to: 0...1)
            let arc: CGFloat = path?.arc == nil ? 0 : 0.04
            response = (0.9 * (0.42 + 0.22 * span + 0.12 * curve + 0.28 * alignment + arc)).clamped(to: 0.12...2.2)
        }
        let omega = 2 * .pi / response
        let decay = omega * (scoot ? 0.84 : 0.90)
        let frequency = sqrt(omega * omega - decay * decay)
        self.decay = decay
        self.frequency = frequency
        let playback = max(0.001, speed) / visualCursorCatchUpFactor(queuedBehind: queued)
        let alongPath = max(0, carried / max(1, length))
        func crossing(_ startRate: CGFloat) -> CGFloat {
            (.pi / 2 + atan((decay - startRate) / frequency)) / frequency
        }
        let startRate = min(decay, alongPath / playback)
        let unbounded = crossing(startRate) / playback
        duration = max(0.001, fixedDuration ?? min(queued >= 2 ? 0.16 : 2, unbounded))
        // A moved window can impose a new deadline. Reparameterize time with a monotone
        // curve whose initial derivative restores the incoming velocity without overshoot.
        let nominal = startRate * crossing(startRate) / duration
        entrySlope = nominal > 0 && duration != unbounded ? (alongPath / nominal).clamped(to: 0.1...4) : 1
        initial = startRate
        sineWeight = (decay - startRate) / frequency
        // The first crossing gives a stable landing, with no overshoot outside the target.
        clockScale = crossing(startRate) / duration
    }

    /// Keep the control points ordered along the chord, even at a display edge.
    /// This prevents a reversed first handle or a cusp at the midpoint of a long move.
    static func path(from start: CGPoint, to end: CGPoint, bounds: CGRect?) -> CursorMotionPath {
        let dx = end.x - start.x, dy = end.y - start.y
        let distance = hypot(dx, dy)
        let normal = CGVector(dx: -dy / distance, dy: dx / distance)
        let side = normal.dx * sin(-44 * CGFloat.pi / 180) + normal.dy * cos(-44 * CGFloat.pi / 180)
        let bend = min(0.2765523188 * distance, 440) * side
        func control(_ fraction: CGFloat, _ offset: CGFloat) -> CGPoint {
            let base = CGPoint(x: start.x + dx * fraction, y: start.y + dy * fraction)
            var scale: CGFloat = 1
            let x = normal.dx * offset, y = normal.dy * offset
            if let bounds, bounds.contains(start), bounds.contains(end) {
                if x != 0 { scale = min(scale, ((x > 0 ? bounds.maxX : bounds.minX) - base.x) / x) }
                if y != 0 { scale = min(scale, ((y > 0 ? bounds.maxY : bounds.minY) - base.y) / y) }
            }
            return CGPoint(x: base.x + x * scale, y: base.y + y * scale)
        }
        let a = control(0.4196029503, bend)
        let b = control(1 - 0.15, bend * 0.5783555328)
        return CursorMotionPath(start: start, end: end, startControl: a, endControl: b,
            segments: [.init(end: end, control1: a, control2: b)])
    }

    /// Difference of step responses for a 50 ms press followed by release.
    static func press(at elapsed: Double, count: Int = 1) -> CGFloat {
        func step(_ t: Double) -> Double {
            guard t > 0 else { return 0 }
            let f = sqrt(400 - 16.5 * 16.5)
            return 1 - exp(-16.5 * t) * (cos(f * t) + 16.5 / f * sin(f * t))
        }
        var depth = 0.0
        for beat in 0..<count {
            let t = elapsed - Double(beat) * 0.1
            depth += step(t) - step(t - 0.05)
        }
        return max(0, depth)
    }

    func progress(_ elapsed: Double) -> CGFloat {
        guard elapsed > 0 else { return 0 }
        guard elapsed < duration else { return 1 }
        let divisor = 1 + (entrySlope - 1) * elapsed / duration
        let t = elapsed * clockScale * entrySlope / divisor
        return (1 - exp(-decay * t) * (cos(frequency * t) + sineWeight * sin(frequency * t))).clamped(to: 0...1)
    }

    func rate(_ elapsed: Double) -> CGFloat {
        guard elapsed >= 0, elapsed < duration else { return 0 }
        let divisor = 1 + (entrySlope - 1) * elapsed / duration
        let t = elapsed * clockScale * entrySlope / divisor
        let phase = frequency * t
        let velocity = initial * cos(phase) + (frequency + decay * sineWeight) * sin(phase)
        return max(0, exp(-decay * t) * clockScale * velocity * entrySlope / (divisor * divisor))
    }
}

/// Stretch, heading and tilt respond separately. A new destination inherits the last
/// presented pose. The attachment point and input location always stay fixed.
struct CodexCursorPose {
    private struct Spring {
        var value: CGFloat = 0
        var velocity: CGFloat = 0

        mutating func advance(to goal: CGFloat, dt: CGFloat, response: CGFloat, damping: CGFloat) {
            guard dt > 0, value != goal || velocity != 0 else { return }
            let omega = 2 * CGFloat.pi / response
            let decay = omega * damping
            let frequency = omega * sqrt(1 - damping * damping)
            let delta = value - goal
            let attenuation = exp(-decay * dt)
            let a = cos(frequency * dt), b = sin(frequency * dt) / frequency
            value = goal + attenuation * (delta * a + (velocity + delta * decay) * b)
            velocity = attenuation * (velocity * a - (velocity * decay + delta * omega * omega) * b)
        }

        func isSettled(around target: CGFloat = 0) -> Bool {
            abs(value - target) < 0.0005 && abs(velocity) < 0.01
        }
    }

    private var stretch = Spring(), axis = Spring(), tilt = Spring(), heading = Spring()
    private var headingGlideStart: Double?
    private var continuousTangent: CGFloat = 0
    private var neutralHeading: CGFloat = 0
    var settled: Bool { stretch.isSettled() && tilt.isSettled() && heading.isSettled(around: neutralHeading) }

    mutating func advance(glide: CursorGlide?, at time: Double, dt: CGFloat) -> CursorTravelPose {
        var envelope: CGFloat = 0, rotation: CGFloat = 0, turn = neutralHeading
        let step = min(0.1, max(0, dt))
        if let glide, let motion = glide.codexMotion, let d = glide.direction(at: time) {
            if headingGlideStart != glide.startTime {
                headingGlideStart = glide.startTime
                continuousTangent = heading.value
                neutralHeading = heading.value - CursorPoseDynamics.normalize(heading.value)
                turn = neutralHeading
            }
            let p = glide.progress(at: time)
            let direction = atan2(d.dy, d.dx)
            if motion.scoot {
                envelope = min(1, p / 0.22) * pow(max(0, 1 - p), 0.62)
                let bias = (0.75 * d.dx + 0.62 * d.dy).clamped(to: -1...1)
                rotation = -bias * (76 * .pi / 180) * envelope
                if stretch.isSettled() { axis.value = direction; axis.velocity = 0 }
                let nearest = (direction - axis.value).remainder(dividingBy: .pi)
                axis.advance(to: axis.value + nearest, dt: step, response: 0.07, damping: 0.82)
            } else {
                let tangent = direction - 134 * CGFloat.pi / 180
                continuousTangent += CursorPoseDynamics.normalize(tangent - continuousTangent)
                if p < 0.97 {
                    neutralHeading = continuousTangent - CursorPoseDynamics.normalize(continuousTangent)
                }
                // The unwrapped tangent and a fixed equivalent of upright share one angular
                // branch during settling. The arrow cannot spin when the tangent crosses ±π.
                let weight = PureCursorLook.smooth((1 - p) / 0.03)
                turn = neutralHeading + (continuousTangent - neutralHeading) * weight
            }
        }
        stretch.advance(to: envelope, dt: step, response: 0.095, damping: 0.72)
        tilt.advance(to: rotation, dt: step, response: 0.055, damping: 0.76)
        heading.advance(to: turn, dt: step, response: 0.09, damping: 0.86)
        if settled && glide == nil { self = Self(); return .init() }
        var pose = CursorTravelPose()
        pose.axis = axis.value
        pose.stretch = 0.38 * stretch.value
        pose.squash = 0.18 * stretch.value
        pose.tilt = CursorPoseDynamics.normalize(tilt.value + heading.value)
        return pose
    }
}
