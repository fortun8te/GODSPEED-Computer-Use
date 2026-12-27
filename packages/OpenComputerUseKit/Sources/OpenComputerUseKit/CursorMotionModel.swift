import CoreGraphics
import Foundation

struct CursorMotionSegment: Equatable {
    let end: CGPoint
    let control1: CGPoint
    let control2: CGPoint
}

struct CursorMotionPath: Equatable {
    let start: CGPoint
    let end: CGPoint
    let startControl: CGPoint?
    let arc: CGPoint?
    let arcIn: CGPoint?
    let arcOut: CGPoint?
    let endControl: CGPoint?
    let segments: [CursorMotionSegment]
    let curveScale: CGFloat

    init(
        start: CGPoint,
        end: CGPoint,
        startControl: CGPoint? = nil,
        arc: CGPoint? = nil,
        arcIn: CGPoint? = nil,
        arcOut: CGPoint? = nil,
        endControl: CGPoint? = nil,
        segments: [CursorMotionSegment],
        curveScale: CGFloat = 1
    ) {
        self.start = start
        self.end = end
        self.startControl = startControl
        self.arc = arc
        self.arcIn = arcIn
        self.arcOut = arcOut
        self.endControl = endControl
        self.segments = segments
        self.curveScale = curveScale
    }

    init(start: CGPoint, end: CGPoint, curveDirection: CGFloat? = nil, curveScale: CGFloat = 1) {
        let delta = end - start
        let distance = max(delta.length, 1)
        let normal = delta.perpendicular.normalized
        let resolvedCurveDirection = curveDirection ?? (delta.dx >= 0 ? 1 : -1)
        let resolvedCurveScale = max(curveScale, 0)
        let curveAmount = min(max(distance * 0.22, 28), 110) * resolvedCurveScale
        let controlOffset = normal.scaled(by: curveAmount * resolvedCurveDirection)
        let control1Base = CGPoint(
            x: start.x + (delta.dx * (resolvedCurveScale == 0 ? 1.0 / 3.0 : 0.18)),
            y: start.y + (delta.dy * (resolvedCurveScale == 0 ? 1.0 / 3.0 : 0.10))
        )
        let control2Base = CGPoint(
            x: start.x + (delta.dx * (resolvedCurveScale == 0 ? 2.0 / 3.0 : 0.80)),
            y: start.y + (delta.dy * (resolvedCurveScale == 0 ? 2.0 / 3.0 : 0.96))
        )
        let control1 = control1Base + controlOffset
        let control2 = control2Base + controlOffset.scaled(by: 0.48)

        self.init(
            start: start,
            end: end,
            startControl: control1,
            endControl: control2,
            segments: [
                CursorMotionSegment(end: end, control1: control1, control2: control2)
            ],
            curveScale: resolvedCurveScale
        )
    }

    func point(at progress: CGFloat) -> CGPoint {
        sample(at: progress).point
    }

    func tangent(at progress: CGFloat) -> CGVector {
        sample(at: progress).tangent
    }

    func sample(at progress: CGFloat) -> (point: CGPoint, tangent: CGVector) {
        guard !segments.isEmpty else {
            return (start, CGVector(dx: 1, dy: 0))
        }

        let clamped = progress.clamped(to: 0...1)
        let segmentCount = segments.count
        let segmentIndex: Int
        let localT: CGFloat

        if clamped >= 1 {
            segmentIndex = segmentCount - 1
            localT = 1
        } else {
            let scaled = clamped * CGFloat(segmentCount)
            segmentIndex = min(Int(scaled), segmentCount - 1)
            localT = scaled - CGFloat(segmentIndex)
        }

        let segment = segments[segmentIndex]
        let segmentStart = segmentIndex == 0 ? start : segments[segmentIndex - 1].end
        let point = sampleCubic(
            start: segmentStart,
            control1: segment.control1,
            control2: segment.control2,
            end: segment.end,
            t: localT
        )
        let tangent = sampleCubicTangent(
            start: segmentStart,
            control1: segment.control1,
            control2: segment.control2,
            end: segment.end,
            t: localT
        ).normalized
        return (point, tangent)
    }

    func sampledConstraintPoints(samplesPerSegment: Int = 6) -> [CGPoint] {
        let totalSteps = max(segments.count * max(samplesPerSegment, 1), 1)
        return (1...totalSteps).map { step in
            point(at: CGFloat(step) / CGFloat(totalSteps))
        }
    }

    func measure(bounds: CGRect?, minStepDistance: CGFloat = 0.01, samplesPerSegment: Int = 24) -> CursorMotionMeasurement {
        var totalLength: CGFloat = 0
        var angleChangeEnergy: CGFloat = 0
        var maxAngleChange: CGFloat = 0
        var totalTurn: CGFloat = 0
        var staysInBounds = bounds?.contains(start, padding: 20) ?? true
        var previousPoint = start
        var previousAngle: CGFloat?

        let totalSteps = max(segments.count * max(samplesPerSegment, 1), 1)
        for step in 1...totalSteps {
            let progress = CGFloat(step) / CGFloat(totalSteps)
            let point = point(at: progress)
            let delta = point - previousPoint
            let stepLength = delta.length

            if let bounds, staysInBounds {
                staysInBounds = bounds.contains(point, padding: 20)
            }

            if stepLength > minStepDistance {
                let angle = atan2(delta.dy, delta.dx)
                totalLength += stepLength

                if let previousAngle {
                    var angleDelta = angle - previousAngle
                    while angleDelta > .pi {
                        angleDelta -= (.pi * 2)
                    }
                    while angleDelta < -.pi {
                        angleDelta += (.pi * 2)
                    }

                    angleChangeEnergy += angleDelta * angleDelta
                    let absoluteDelta = abs(angleDelta)
                    maxAngleChange = max(maxAngleChange, absoluteDelta)
                    totalTurn += absoluteDelta
                }

                previousAngle = angle
                previousPoint = point
            }
        }

        return CursorMotionMeasurement(
            length: totalLength,
            angleChangeEnergy: angleChangeEnergy,
            maxAngleChange: maxAngleChange,
            totalTurn: totalTurn,
            staysInBounds: staysInBounds
        )
    }
}

struct CursorMotionMeasurement: Equatable {
    let length: CGFloat
    let angleChangeEnergy: CGFloat
    let maxAngleChange: CGFloat
    let totalTurn: CGFloat
    let staysInBounds: Bool
}

struct CursorVisualSpringConfiguration: Equatable {
    let response: CGFloat
    let dampingFraction: CGFloat
    let stiffness: CGFloat
    let drag: CGFloat
    let dt: CGFloat
    let idleVelocityThreshold: CGFloat

    init(
        response: CGFloat,
        dampingFraction: CGFloat,
        dt: CGFloat = 1.0 / 240.0,
        idleVelocityThreshold: CGFloat = 28_800
    ) {
        let rawStiffness = response > 0 ? pow((2 * .pi) / response, 2) : .infinity

        self.response = response
        self.dampingFraction = dampingFraction
        self.dt = dt
        self.idleVelocityThreshold = idleVelocityThreshold
        self.stiffness = min(rawStiffness, idleVelocityThreshold)
        self.drag = 2 * dampingFraction * sqrt(self.stiffness)
    }
}

struct CursorVisualDynamicsConfiguration: Equatable {
    let tipSpring: CursorVisualSpringConfiguration
    let angleSpring: CursorVisualSpringConfiguration
    let headingVelocityFloor: CGFloat
    let animatedAngleOffsetMax: CGFloat
    let bodyOffsetScale: CGFloat
    let bodyOffsetMax: CGFloat
    let bodyLateralScale: CGFloat
    let bodyLateralMax: CGFloat
    let fogOffsetScale: CGFloat
    let fogOffsetMax: CGFloat
    let fogOpacityBase: CGFloat
    let fogOpacityVelocityScale: CGFloat
    let fogScaleVelocityScale: CGFloat
    let fogScaleMaxDelta: CGFloat

    static let officialInspired = CursorVisualDynamicsConfiguration(
        tipSpring: CursorVisualSpringConfiguration(response: 0.18, dampingFraction: 0.76),
        angleSpring: CursorVisualSpringConfiguration(response: 0.24, dampingFraction: 0.82),
        headingVelocityFloor: 14,
        animatedAngleOffsetMax: 0.26,
        bodyOffsetScale: 0.0012,
        bodyOffsetMax: 2.4,
        bodyLateralScale: 0.06,
        bodyLateralMax: 1.4,
        fogOffsetScale: 0.0045,
        fogOffsetMax: 9,
        fogOpacityBase: 0.12,
        fogOpacityVelocityScale: 0.00006,
        fogScaleVelocityScale: 0.00012,
        fogScaleMaxDelta: 0.22
    )

    /// OCU Fast: the official look with springs tight enough for 80 to 180 ms moves. The tip
    /// spring follows the playback rate; the lean, body offset and fog trail are unchanged.
    static func fast(speed: CGFloat) -> CursorVisualDynamicsConfiguration {
        let tipResponse = visualCursorTipSpringResponse(speed: speed)
        return CursorVisualDynamicsConfiguration(
            tipSpring: CursorVisualSpringConfiguration(response: tipResponse, dampingFraction: 0.86),
            angleSpring: CursorVisualSpringConfiguration(response: (tipResponse * 1.7).clamped(to: 0.07...0.24), dampingFraction: 0.82),
            headingVelocityFloor: officialInspired.headingVelocityFloor,
            animatedAngleOffsetMax: officialInspired.animatedAngleOffsetMax,
            bodyOffsetScale: officialInspired.bodyOffsetScale,
            bodyOffsetMax: officialInspired.bodyOffsetMax,
            bodyLateralScale: officialInspired.bodyLateralScale,
            bodyLateralMax: officialInspired.bodyLateralMax,
            fogOffsetScale: officialInspired.fogOffsetScale,
            fogOffsetMax: officialInspired.fogOffsetMax,
            fogOpacityBase: officialInspired.fogOpacityBase,
            fogOpacityVelocityScale: officialInspired.fogOpacityVelocityScale,
            fogScaleVelocityScale: officialInspired.fogScaleVelocityScale,
            fogScaleMaxDelta: officialInspired.fogScaleMaxDelta
        )
    }
}

struct CursorVisualDynamicsState: Equatable {
    var time: CGFloat
    var tipPosition: CGPoint
    var tipVelocity: CGVector
    var tipForce: CGVector
    var angle: CGFloat
    var angleVelocity: CGFloat
    var angleForce: CGFloat

    init(
        time: CGFloat = 0,
        tipPosition: CGPoint,
        tipVelocity: CGVector = CGVector(dx: 0, dy: 0),
        tipForce: CGVector = CGVector(dx: 0, dy: 0),
        angle: CGFloat = 0,
        angleVelocity: CGFloat = 0,
        angleForce: CGFloat = 0
    ) {
        self.time = time
        self.tipPosition = tipPosition
        self.tipVelocity = tipVelocity
        self.tipForce = tipForce
        self.angle = angle
        self.angleVelocity = angleVelocity
        self.angleForce = angleForce
    }
}

struct CursorVisualRenderState: Equatable {
    let tipPosition: CGPoint
    let rotation: CGFloat
    let cursorBodyOffset: CGVector
    let fogOffset: CGVector
    let fogOpacity: CGFloat
    let fogScale: CGFloat
}

enum CursorVisualDynamicsAnimator {
    static func state(at tipPosition: CGPoint, time: CGFloat = 0) -> CursorVisualDynamicsState {
        CursorVisualDynamicsState(time: time, tipPosition: tipPosition)
    }

    static func advance(
        state: CursorVisualDynamicsState,
        targetTipPosition: CGPoint,
        targetTime: CGFloat,
        idleAngleOffset: CGFloat = 0,
        baseHeading: CGFloat,
        renderYAxisMultiplier: CGFloat = 1,
        configuration: CursorVisualDynamicsConfiguration = .officialInspired
    ) -> (state: CursorVisualDynamicsState, renderState: CursorVisualRenderState) {
        var adjustedState = state

        if (targetTime - adjustedState.time) > 1 {
            adjustedState.time = targetTime - (1.0 / 60.0)
        }

        while adjustedState.time < targetTime {
            adjustedState = advanceStep(
                state: adjustedState,
                targetTipPosition: targetTipPosition,
                idleAngleOffset: idleAngleOffset,
                baseHeading: baseHeading,
                renderYAxisMultiplier: renderYAxisMultiplier,
                configuration: configuration
            )
        }

        return (
            adjustedState,
            renderState(
                state: adjustedState,
                idleAngleOffset: idleAngleOffset,
                baseHeading: baseHeading,
                renderYAxisMultiplier: renderYAxisMultiplier,
                configuration: configuration
            )
        )
    }

    private static func advanceStep(
        state: CursorVisualDynamicsState,
        targetTipPosition: CGPoint,
        idleAngleOffset: CGFloat,
        baseHeading: CGFloat,
        renderYAxisMultiplier: CGFloat,
        configuration: CursorVisualDynamicsConfiguration
    ) -> CursorVisualDynamicsState {
        let dt = configuration.tipSpring.dt
        let halfDT = dt * 0.5

        let tipVelocityHalf = state.tipVelocity + state.tipForce.scaled(by: halfDT)
        let nextTipPosition = state.tipPosition + tipVelocityHalf.scaled(by: dt)
        let tipDisplacement = targetTipPosition - nextTipPosition
        let tipForce = tipDisplacement.scaled(by: configuration.tipSpring.stiffness)
            + tipVelocityHalf.scaled(by: -configuration.tipSpring.drag)
        let tipVelocity = tipVelocityHalf + tipForce.scaled(by: halfDT)
        let renderVelocity = visualCursorScreenStateVelocity(
            fromRuntimeVelocity: tipVelocity,
            yAxisMultiplier: renderYAxisMultiplier
        )

        let targetAngle = resolvedTargetAngle(
            velocity: renderVelocity,
            idleAngleOffset: idleAngleOffset,
            baseHeading: baseHeading,
            configuration: configuration
        )
        let angleVelocityHalf = state.angleVelocity + (state.angleForce * halfDT)
        let nextAngle = normalizeAngle(state.angle + (angleVelocityHalf * dt))
        let angleError = normalizeAngle(targetAngle - nextAngle)
        let angleForce = (angleError * configuration.angleSpring.stiffness)
            + ((-configuration.angleSpring.drag) * angleVelocityHalf)
        let angleVelocity = angleVelocityHalf + (angleForce * halfDT)

        return CursorVisualDynamicsState(
            time: state.time + dt,
            tipPosition: nextTipPosition,
            tipVelocity: tipVelocity,
            tipForce: tipForce,
            angle: normalizeAngle(nextAngle),
            angleVelocity: angleVelocity,
            angleForce: angleForce
        )
    }

    private static func renderState(
        state: CursorVisualDynamicsState,
        idleAngleOffset: CGFloat,
        baseHeading: CGFloat,
        renderYAxisMultiplier: CGFloat,
        configuration: CursorVisualDynamicsConfiguration
    ) -> CursorVisualRenderState {
        let renderVelocity = visualCursorScreenStateVelocity(
            fromRuntimeVelocity: state.tipVelocity,
            yAxisMultiplier: renderYAxisMultiplier
        )
        let speed = renderVelocity.length
        let direction = speed > 0.001
            ? renderVelocity.normalized
            : CGVector(dx: cos(baseHeading + idleAngleOffset), dy: sin(baseHeading + idleAngleOffset))
        let bodyBackward = direction.scaled(
            by: -min(speed * configuration.bodyOffsetScale, configuration.bodyOffsetMax)
        )
        let lateralAmount = CGFloat.clamped(
            state.angleVelocity * configuration.bodyLateralScale,
            lower: -configuration.bodyLateralMax,
            upper: configuration.bodyLateralMax
        )
        let bodyLateral = direction.perpendicular.scaled(by: lateralAmount)
        let cursorBodyOffset = bodyBackward + bodyLateral
        let fogOffset = direction.scaled(
            by: -min(speed * configuration.fogOffsetScale, configuration.fogOffsetMax)
        ) + bodyLateral.scaled(by: 0.6)
        let fogOpacity = min(
            configuration.fogOpacityBase + (speed * configuration.fogOpacityVelocityScale),
            0.34
        )
        let fogScale = 1 + min(
            speed * configuration.fogScaleVelocityScale,
            configuration.fogScaleMaxDelta
        )

        return CursorVisualRenderState(
            tipPosition: state.tipPosition,
            rotation: normalizeAngle(
                state.angle + idleAngleOffset.clamped(
                    to: -configuration.animatedAngleOffsetMax...configuration.animatedAngleOffsetMax
                )
            ),
            cursorBodyOffset: cursorBodyOffset,
            fogOffset: fogOffset,
            fogOpacity: fogOpacity,
            fogScale: fogScale
        )
    }

    private static func resolvedTargetAngle(
        velocity: CGVector,
        idleAngleOffset: CGFloat,
        baseHeading: CGFloat,
        configuration: CursorVisualDynamicsConfiguration
    ) -> CGFloat {
        let speed = velocity.length
        guard speed > configuration.headingVelocityFloor else {
            return 0
        }

        let heading = atan2(velocity.dy, velocity.dx)
        return normalizeAngle(heading - baseHeading)
    }

    private static func normalizeAngle(_ angle: CGFloat) -> CGFloat {
        var value = angle
        while value > .pi {
            value -= 2 * .pi
        }
        while value < -.pi {
            value += 2 * .pi
        }
        return value
    }
}

private func sampleCubic(start: CGPoint, control1: CGPoint, control2: CGPoint, end: CGPoint, t: CGFloat) -> CGPoint {
    let omt = 1 - t
    let omt2 = omt * omt
    let t2 = t * t

    return CGPoint(
        x: (omt2 * omt * start.x)
            + (3 * omt2 * t * control1.x)
            + (3 * omt * t2 * control2.x)
            + (t2 * t * end.x),
        y: (omt2 * omt * start.y)
            + (3 * omt2 * t * control1.y)
            + (3 * omt * t2 * control2.y)
            + (t2 * t * end.y)
    )
}

private func sampleCubicTangent(start: CGPoint, control1: CGPoint, control2: CGPoint, end: CGPoint, t: CGFloat) -> CGVector {
    let omt = 1 - t
    return CGVector(
        dx: (3 * omt * omt * (control1.x - start.x))
            + (6 * omt * t * (control2.x - control1.x))
            + (3 * t * t * (end.x - control2.x)),
        dy: (3 * omt * omt * (control1.y - start.y))
            + (6 * omt * t * (control2.y - control1.y))
            + (3 * t * t * (end.y - control2.y))
    )
}

private extension CGRect {
    func contains(_ point: CGPoint, padding: CGFloat) -> Bool {
        insetBy(dx: -padding, dy: -padding).contains(point)
    }
}

private extension CGPoint {
    static func + (lhs: CGPoint, rhs: CGVector) -> CGPoint {
        CGPoint(x: lhs.x + rhs.dx, y: lhs.y + rhs.dy)
    }

    static func - (lhs: CGPoint, rhs: CGVector) -> CGPoint {
        CGPoint(x: lhs.x - rhs.dx, y: lhs.y - rhs.dy)
    }

    static func - (lhs: CGPoint, rhs: CGPoint) -> CGVector {
        CGVector(dx: lhs.x - rhs.x, dy: lhs.y - rhs.y)
    }
}

private extension CGVector {
    static func + (lhs: CGVector, rhs: CGVector) -> CGVector {
        CGVector(dx: lhs.dx + rhs.dx, dy: lhs.dy + rhs.dy)
    }

    static func - (lhs: CGVector, rhs: CGVector) -> CGVector {
        CGVector(dx: lhs.dx - rhs.dx, dy: lhs.dy - rhs.dy)
    }

    var length: CGFloat {
        hypot(dx, dy)
    }

    var normalized: CGVector {
        let resolvedLength = max(length, 0.001)
        return CGVector(dx: dx / resolvedLength, dy: dy / resolvedLength)
    }

    var perpendicular: CGVector {
        CGVector(dx: -dy, dy: dx)
    }

    func scaled(by factor: CGFloat) -> CGVector {
        CGVector(dx: dx * factor, dy: dy * factor)
    }

    func limited(maxLength: CGFloat) -> CGVector {
        let resolvedLength = length
        guard resolvedLength > maxLength, resolvedLength > 0.001 else {
            return self
        }

        return scaled(by: maxLength / resolvedLength)
    }
}

extension CGFloat {
    static func clamped(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, lower), upper)
    }

    var cursorIdentifier: String {
        String(format: "%.2f", Double(self))
    }

    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
