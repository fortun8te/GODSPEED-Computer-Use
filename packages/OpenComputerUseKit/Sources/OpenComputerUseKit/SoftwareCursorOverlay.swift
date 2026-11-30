import AppKit
import CoreGraphics
import Foundation
import QuartzCore

public enum VisualCursorSupport {
    /// Set by short-lived one-shot processes (the CLI `call` command). The process
    /// exits before a queued animation can finish, so the glyph only flickered at
    /// stale positions (the screen corner it started from) and never reached the
    /// target. Long-lived MCP servers keep the cursor.
    nonisolated(unsafe) public static var shortLivedProcess = false

    private static let settingsSnapshotKey = "com.michael.ocufast.cursor.settings-snapshot"
    private static let cursorClientKey = "com.michael.ocufast.cursor.client"

    /// The agent whose cursor the running animation drives. Queued animations run on the main thread, outside
    /// the request's `ClientScope`, so the client is captured when the animation is queued.
    static var cursorClient: String {
        (Thread.current.threadDictionary[cursorClientKey] as? String) ?? ClientScope.current
    }

    public static var isEnabled: Bool { settings.enabled }

    /// Every cursor setting for the current request. Queued animations use the settings
    /// captured from the request that scheduled them.
    static var settings: VisualCursorSettings {
        if let snapshot = Thread.current.threadDictionary[settingsSnapshotKey] as? VisualCursorSettings {
            return snapshot
        }
        // PURE's Settings > GODSPEED fill in whatever the environment does not set.
        let environment = GodspeedSettings.merged(RequestConfiguration.environment)
        var settings = VisualCursorSettings(environment: environment)
        if shortLivedProcess {
            settings.enabled = false
        }
        return settings
    }

    /// OPEN_COMPUTER_USE_CURSOR_ASYNC (default on): cursor animations are queued on the main thread
    /// and play while the action runs, so the action never waits for them. Order is kept (move, then pulse).
    static var animatesAsync: Bool {
        let raw = RequestConfiguration.environment["OPEN_COMPUTER_USE_CURSOR_ASYNC"]?.lowercased() ?? "1"
        return !["0", "false", "no", "off"].contains(raw)
    }

    /// Moves can be replaced by a newer move for the same client. Other
    /// requests mark an interaction boundary and are always delivered.
    enum AnimationKind: Sendable { case move, other }

    private struct AnimationRequest: Sendable {
        let kind: AnimationKind
        let client: String
        let generation: UInt64
        let body: @MainActor () -> Void
    }

    private struct AnimationQueue {
        var pending: [AnimationRequest] = []
        var deliveriesRemaining = 0
        var drainScheduled = false
        var generation: UInt64 = 0
    }

    private static let queueLock = NSLock()
    nonisolated(unsafe) private static var animationQueue = AnimationQueue()
    @MainActor static var deferredReset = false
    @MainActor static var isDraining: Bool { queueLock.withLock { animationQueue.drainScheduled } }
    @MainActor static var isAnimating: Bool { isDraining || SoftwareCursorOverlay.isBusy }

    /// Deliveries still waiting in the incoming queue or a retained main-thread slice.
    static var queuedAnimations: Int {
        queueLock.withLock { animationQueue.pending.count + animationQueue.deliveriesRemaining }
    }

    /// Delivery-driven gestures capture this generation so reset cannot resurrect an old drag.
    static var animationGeneration: UInt64 { queueLock.withLock { animationQueue.generation } }

    static func performCursorAnimation(kind: AnimationKind = .other,
                                       capturedSettings: VisualCursorSettings? = nil,
                                       capturedClient: String? = nil,
                                       _ body: @escaping @MainActor () -> Void) {
        let captured = capturedSettings ?? settings
        let client = capturedClient ?? ClientScope.current
        let perform: @MainActor () -> Void = {
            let dictionary = Thread.current.threadDictionary
            let previous = dictionary[settingsSnapshotKey]
            let previousClient = dictionary[cursorClientKey]
            dictionary[settingsSnapshotKey] = captured
            dictionary[cursorClientKey] = client
            defer {
                if let previous { dictionary[settingsSnapshotKey] = previous }
                else { dictionary.removeObject(forKey: settingsSnapshotKey) }
                if let previousClient { dictionary[cursorClientKey] = previousClient }
                else { dictionary.removeObject(forKey: cursorClientKey) }
            }
            body()
        }
        guard animatesAsync else {
            performOnMain(perform)
            return
        }
        let shouldSchedule = queueLock.withLock {
            animationQueue.pending.append(AnimationRequest(
                kind: kind, client: client, generation: animationQueue.generation, body: perform
            ))
            guard !animationQueue.drainScheduled else { return false }
            animationQueue.drainScheduled = true
            return true
        }
        if shouldSchedule { DispatchQueue.main.async { drainAnimationSlice() } }
    }

    /// A reset also revokes deliveries that have not reached a stage yet. In particular, a
    /// queued move must not reclaim the desktop after another process takes cursor ownership.
    /// Keep the scheduled drain alive so new work can use it, but invalidate retained slices
    /// as well as the pending array.
    @MainActor
    static func discardQueuedAnimations() {
        queueLock.withLock {
            animationQueue.generation &+= 1
            animationQueue.pending.removeAll()
            animationQueue.deliveriesRemaining = 0
        }
        deferredReset = false
    }

    @MainActor
    private static func drainAnimationSlice(_ remainder: ArraySlice<AnimationRequest> = []) {
        var deliveries = remainder
        if deliveries.isEmpty {
            let pending = queueLock.withLock {
                let batch = animationQueue.pending
                animationQueue.pending = []
                animationQueue.deliveriesRemaining = batch.count
                return batch
            }
            var newerMoves: Set<String> = []
            let retained = pending.reversed().filter { request in
                if request.kind == .move { return newerMoves.insert(request.client).inserted }
                newerMoves.remove(request.client)
                return true
            }.reversed()
            deliveries = Array(retained)[...]
        }

        // Yield between slices if callbacks queue a long gesture sequence.
        // A single expensive WindowServer operation can still exceed this budget.
        let deadline = CACurrentMediaTime() + 0.004
        while let next = deliveries.popFirst() {
            if queueLock.withLock({ next.generation == animationQueue.generation }) { next.body() }
            if CACurrentMediaTime() >= deadline { break }
        }
        let drained = queueLock.withLock {
            animationQueue.deliveriesRemaining = deliveries.count
            if deliveries.isEmpty, animationQueue.pending.isEmpty {
                animationQueue.drainScheduled = false
                return true
            }
            return false
        }
        if drained {
            if deferredReset {
                deferredReset = false
                SoftwareCursorOverlay.resetWhenIdle()
            }
        } else {
            let retained = deliveries
            DispatchQueue.main.async { drainAnimationSlice(retained) }
        }
    }

    static func performOnMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                body()
            }
            return
        }

        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                body()
            }
        }
    }
}

/// Tells an agent's cursor when one of its tool calls starts and ends, so it can show waiting, done and failed.
/// Cosmetic only: it never delays or changes the call.
enum CursorCallSignal {
    /// Calls that never involve the desktop cursor.
    static let quietTools: Set<String> = ["list_apps", "clipboard", "browser", "browser_batch", "teach"]
    /// Calls that change something; a success shows a done check.
    static let actionTools: Set<String> = [
        "click", "type_text", "press_key", "set_value", "select_text", "scroll", "scroll_into_view", "drag",
        "gesture", "perform_secondary_action", "press_menu", "batch", "handoff", "save_as",
    ]

    /// Returns whether the end must be signalled too.
    static func begin(tool: String) -> Bool {
        guard !quietTools.contains(tool), VisualCursorSupport.isEnabled,
              VisualCursorSupport.settings.feedbackEnabled else { return false }
        VisualCursorSupport.performCursorAnimation { SoftwareCursorOverlay.callStarted() }
        return true
    }

    static func end(tool: String, isError: Bool) {
        let outcome = outcome(tool: tool, isError: isError)
        VisualCursorSupport.performCursorAnimation { SoftwareCursorOverlay.callEnded(outcome: outcome) }
    }

    static func outcome(tool: String, isError: Bool) -> CursorStatus? {
        if isError { return tool == "get_app_state" || tool == "query" ? nil : .failed }
        return actionTools.contains(tool) ? .done : nil
    }
}

func visualCursorEnabled(environment: [String: String]) -> Bool {
    guard let rawValue = environment["OPEN_COMPUTER_USE_VISUAL_CURSOR"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
        return true
    }

    return !["0", "false", "no", "off"].contains(rawValue)
}

func defaultVisualCursorInitialTipPosition(
    windowOrigin: CGPoint = .zero,
    tipAnchor: CGPoint = SoftwareCursorPanelMetrics.tipAnchor
) -> CGPoint {
    return CGPoint(
        x: windowOrigin.x + tipAnchor.x,
        y: windowOrigin.y + tipAnchor.y
    )
}

func visualCursorRenderBaseHeading(
    artworkNeutralHeading: CGFloat = SoftwareCursorGlyphMetrics.targetNeutralHeading
) -> CGFloat {
    artworkNeutralHeading
}

func visualCursorAppKitForwardHeading(
    renderRotation: CGFloat,
    artworkNeutralHeading: CGFloat = SoftwareCursorGlyphMetrics.targetNeutralHeading
) -> CGFloat {
    -artworkNeutralHeading - renderRotation
}

func visualCursorRuntimeRenderYAxisMultiplier() -> CGFloat {
    // Window placement uses AppKit global coordinates, but glyph render state is
    // still interpreted as CursorMotion's y-down screen state before drawing.
    -1
}

func visualCursorScreenStateVelocity(
    fromRuntimeVelocity velocity: CGVector,
    yAxisMultiplier: CGFloat
) -> CGVector {
    CGVector(dx: velocity.dx, dy: velocity.dy * yAxisMultiplier)
}

/// The cursor settings one request runs with (see `VisualCursorSupport.settings`).
struct VisualCursorSettings: Equatable, Sendable {
    var enabled: Bool
    /// Playback rate relative to the OCU Fast default timing: 1 is the default, larger is faster,
    /// `.infinity` is instant. See `visualCursorSpeed(environment:)` for the setting's scale.
    var speed: CGFloat
    var floats: Bool
    var lensEnabled: Bool
    var feedbackEnabled: Bool
    var labelEnabled: Bool
    var reducedMotion: Bool
    var idleHideDelay: TimeInterval
    var observationFilePath: String?
    var traceFilePath: String?
    /// OPEN_COMPUTER_USE_CURSOR_COLOR ("#RRGGBB"); nil keeps the original cursor artwork.
    var color: CursorColor?
    var automaticTint: Bool
    var agentName: String?

    init(environment: [String: String]) {
        let rawColor = environment["OPEN_COMPUTER_USE_CURSOR_COLOR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        color = CursorColor(hex: rawColor)
        automaticTint = rawColor == nil || rawColor?.lowercased() == "auto"
        agentName = cursorAgentName(environment["OPEN_COMPUTER_USE_CURSOR_NAME"])
            ?? cursorAgentName(environment["OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME"])
        enabled = visualCursorEnabled(environment: environment)
        speed = visualCursorSpeed(environment: environment)
        floats = visualCursorFloats(environment: environment)
        lensEnabled = ["1", "true", "on", "yes"].contains(
            environment["OPEN_COMPUTER_USE_CURSOR_LENS"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        )
        feedbackEnabled = !["0", "false", "off", "no"].contains(
            environment["OPEN_COMPUTER_USE_CURSOR_FEEDBACK"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        )
        labelEnabled = !["0", "false", "off", "no"].contains(
            environment["OPEN_COMPUTER_USE_CURSOR_LABEL"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        )
        reducedMotion = environment["OPEN_COMPUTER_USE_CURSOR_MOTION"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "reduced"
        idleHideDelay = visualCursorPostInteractionIdleTimeout(environment: environment)
        observationFilePath = visualCursorObservationFileURL(environment: environment)?.path
        let trace = environment["OPEN_COMPUTER_USE_CURSOR_TRACE_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        traceFilePath = trace.isEmpty ? nil : trace
    }
}

/// A cursor label is separate from its private client/session ID.
func cursorAgentName(_ value: String?) -> String? {
    guard let value, value.utf8.count <= 96 else { return nil }
    let name = value.trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty, name.count <= 20,
          name.unicodeScalars.first.map(CharacterSet.letters.contains) == true,
          name.unicodeScalars.allSatisfy({
              CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
                  || $0 == " " || $0 == "-"
          }) else { return nil }
    return name
}

func availableCursorAgentName(_ name: String, taken: Set<String>) -> String {
    guard taken.contains(name.lowercased()) else { return name }
    var ordinal = 2
    while taken.contains("\(name.lowercased()) \(ordinal)") { ordinal += 1 }
    return "\(name) \(ordinal)"
}

/// The OPEN_COMPUTER_USE_CURSOR_SPEED value that plays the OCU Fast default timing. The number
/// stays on the scale existing callers already use (they pass 2 or 4; 1 was upstream's slow
/// original), so nobody has to change a config to get the default feel.
let visualCursorDefaultSpeedSetting: Double = 4

/// OPEN_COMPUTER_USE_CURSOR_SPEED: how fast the cursor's travel and click pulse play.
/// Unset or 4 is the default: 150 to 450 ms of travel and a 150 ms pulse. 8 is twice as
/// fast, 2 half as fast. There is no upper limit; `instant` (also `inf`, `max`) places the cursor
/// on the target with no travel at all. Anything unreadable means the default.
/// Returns the playback rate relative to the default timing (setting / 4).
func visualCursorSpeed(environment: [String: String] = RequestConfiguration.environment) -> CGFloat {
    let raw = (environment["OPEN_COMPUTER_USE_CURSOR_SPEED"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["instant", "inf", "infinity", "max", "teleport"].contains(raw) { return .infinity }
    guard let value = Double(raw), !value.isNaN, value > 0 else { return 1 }
    return CGFloat(value / visualCursorDefaultSpeedSetting)
}

/// An animation shorter than one frame cannot be seen; it is skipped and the end state drawn.
let visualCursorMinimumAnimatedDuration: TimeInterval = 1.0 / 120.0

/// How much faster an animation plays when `queuedBehind` others are already waiting, so the cursor
/// catches up with a fast batch instead of replaying it for seconds afterwards.
func visualCursorCatchUpFactor(queuedBehind: Int) -> Double {
    // Floored so a long backlog still glides visibly instead of turning every step into a jump.
    max(0.6, 1 / (1 + 0.35 * Double(max(queuedBehind, 0))))
}

/// Seconds one move takes at playback rate `speed`. At 1x a short hop takes about 160 ms and the time rises
/// gently with distance to at most 450 ms across a whole screen: enough frames for the eye to follow the glide
/// (a full-screen move stays under about 100 pt per 60 Hz frame), short enough that it never feels like
/// waiting. Actions never wait for it (the cursor plays asynchronously).
/// Returns 0 (place directly) for instant speed or when the result would be under one frame.
func visualCursorTravelDuration(distance: CGFloat, speed: CGFloat, queuedBehind: Int = 0) -> TimeInterval {
    guard speed.isFinite, speed > 0, distance.isFinite, distance > 0 else { return 0 }
    let base = 0.15 + 0.30 * (1 - exp(-Double(distance) / 800))
    let duration = base / Double(speed) * visualCursorCatchUpFactor(queuedBehind: queuedBehind)
    // An extremely small positive numeric setting can overflow division to infinity. A cosmetic
    // move must still finish and release its frame clock, even with malformed external settings.
    let bounded = min(duration, queuedBehind >= 2 ? 0.16 : 2)
    return bounded < visualCursorMinimumAnimatedDuration ? 0 : bounded
}

/// Seconds one click pulse takes at `speed` (150 ms at 1x). 0 means skip the pulse.
func visualCursorClickPulseDuration(speed: CGFloat, queuedBehind: Int = 0) -> TimeInterval {
    guard speed.isFinite, speed > 0 else { return 0 }
    let duration = min(0.4, 0.15 / Double(speed) * visualCursorCatchUpFactor(queuedBehind: queuedBehind))
    return duration < visualCursorMinimumAnimatedDuration ? 0 : duration
}

/// Response time of the spring that carries the drawn tip after the path point. Tight enough that
/// the tip lands with the path, loose enough to lean into the move. Follows the playback rate.
func visualCursorTipSpringResponse(speed: CGFloat) -> CGFloat {
    guard speed.isFinite, speed > 0 else { return 0.04 }
    return (0.07 / speed).clamped(to: 0.04...0.18)
}

/// Where a cursor that is not on screen yet appears: a short step behind the target along the
/// arrow's heading, so it glides in instead of crossing the display from a screen corner.
func visualCursorFreshStartPoint(target: CGPoint, forward: CGVector, distance: CGFloat = 96) -> CGPoint {
    CGPoint(x: target.x - forward.dx * distance, y: target.y - forward.dy * distance)
}

/// The same step, kept on the target's display. Near the bottom or right edge the plain step lies
/// off the display: clamped back, the cursor slid in along the edge with its body out of view, or
/// started on the neighbouring display. Mirrored, it glides in from inside the display instead.
func visualCursorFreshStartPoint(
    target: CGPoint, forward: CGVector, distance: CGFloat = 96, keptInside frame: CGRect
) -> CGPoint {
    let plain = visualCursorFreshStartPoint(target: target, forward: forward, distance: distance)
    guard frame.contains(target) else { return plain }
    let mirrored = CGPoint(
        x: plain.x < frame.minX || plain.x > frame.maxX ? target.x + (target.x - plain.x) : plain.x,
        y: plain.y < frame.minY || plain.y > frame.maxY ? target.y + (target.y - plain.y) : plain.y
    )
    // A small window can be narrower than the approach on both sides. Mirroring alone then
    // puts the arrival on the opposite edge, outside the target window.
    return CGPoint(x: mirrored.x.clamped(to: frame.minX...frame.maxX.nextDown),
                   y: mirrored.y.clamped(to: frame.minY...frame.maxY.nextDown))
}

func visualCursorNearDisplayEdge(_ point: CGPoint, in frame: CGRect) -> Bool {
    !frame.insetBy(dx: 36, dy: 36).contains(point)
}

func visualCursorFloats(environment: [String: String] = RequestConfiguration.environment) -> Bool {
    let raw = environment["OPEN_COMPUTER_USE_CURSOR_FLOAT"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "0"
    return ["1", "true", "yes", "on"].contains(raw)
}

/// How long the cursor stays parked after the last action before it fades out
/// (OPEN_COMPUTER_USE_CURSOR_IDLE_HIDE_SECONDS, default 6). Long enough that the next call of the
/// same batch or turn continues from where it is, short enough that it is gone soon after the
/// work stops. `turn-ended` still clears it at once.
func visualCursorPostInteractionIdleTimeout(environment: [String: String] = RequestConfiguration.environment) -> TimeInterval {
    let raw = (environment["OPEN_COMPUTER_USE_CURSOR_IDLE_HIDE_SECONDS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(raw), value.isFinite, value >= 0 else { return 6 }
    return max(value, 0.2)
}

public struct VisualCursorObservationPoint: Codable, Sendable {
    public let x: Double
    public let y: Double

    public init(point: CGPoint) {
        x = point.x
        y = point.y
    }
}

public struct VisualCursorObservationSnapshot: Codable, Sendable {
    public let phase: String
    public let tipPosition: VisualCursorObservationPoint?
    public let restingTipPosition: VisualCursorObservationPoint?
    public let rotation: Double?
    public let timestamp: Double

    public init(
        phase: String,
        tipPosition: CGPoint?,
        restingTipPosition: CGPoint?,
        rotation: CGFloat?,
        timestamp: CFTimeInterval
    ) {
        self.phase = phase
        self.tipPosition = tipPosition.map(VisualCursorObservationPoint.init(point:))
        self.restingTipPosition = restingTipPosition.map(VisualCursorObservationPoint.init(point:))
        self.rotation = rotation.map(Double.init)
        self.timestamp = timestamp
    }
}

public func visualCursorObservationFileURL(environment: [String: String]) -> URL? {
    guard
        let rawPath = environment["OPEN_COMPUTER_USE_VISUAL_CURSOR_OBSERVATION_FILE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
        !rawPath.isEmpty
    else {
        return nil
    }

    return URL(fileURLWithPath: rawPath)
}

public let openComputerUseTurnEndedNotificationName = Notification.Name("com.ifuryst.opencomputeruse.turn-ended")

public func postOpenComputerUseTurnEndedNotification() {
    DistributedNotificationCenter.default().postNotificationName(
        openComputerUseTurnEndedNotificationName,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
}

/// Prepares the software cursor at startup so the first action's glide starts without a hitch.
@MainActor
public func prewarmOpenComputerUseVisualCursor() {
    SoftwareCursorOverlay.prewarm()
}

@MainActor
public func resetOpenComputerUseVisualCursor() {
    SoftwareCursorOverlay.resetWhenIdle()
}

struct CursorTargetWindow: Equatable, Sendable {
    let windowID: CGWindowID
    let layer: Int
}

struct CursorWindowGeometry {
    let windowSize: CGSize
    let tipAnchor: CGPoint

    func origin(forTipPosition tipPosition: CGPoint) -> CGPoint {
        CGPoint(
            x: tipPosition.x - tipAnchor.x,
            y: tipPosition.y - tipAnchor.y
        )
    }

    func tipPosition(forOrigin origin: CGPoint) -> CGPoint {
        CGPoint(
            x: origin.x + tipAnchor.x,
            y: origin.y + tipAnchor.y
        )
    }
}

private struct CursorArtwork {
    let geometry: CursorWindowGeometry
    static let active = CursorArtwork(
        geometry: CursorWindowGeometry(
            windowSize: SoftwareCursorPanelMetrics.size,
            tipAnchor: SoftwareCursorPanelMetrics.tipAnchor
        ),
    )
}

// MARK: - Glide and pose math

/// The glide the overlay plays for one move. Pure, so the offline motion renderer and tests build
/// exactly what the overlay draws.
func visualCursorPlanGlide(
    from start: CGPoint, to target: CGPoint, velocity: CGVector, poseAngle: CGFloat,
    screenFrame: CGRect?, dragging: Bool, changesDisplay: Bool, route: CursorMotionPath?,
    at now: CFTimeInterval, speed: CGFloat, queuedBehind: Int, fadesIn: Bool
) -> CursorGlide {
    let forward = visualCursorAppKitForwardHeading(renderRotation: poseAngle)
    let rest = visualCursorAppKitForwardHeading(renderRotation: 0)
    // A drag travels straight, like the mouse events it draws. Next to a display edge the arc is kept on
    // screen by the planner (it shortens only the sideways bend), so edge targets glide like any other.
    return CursorGlide(
        start: start,
        end: target,
        startVelocity: velocity,
        startForward: CGVector(dx: cos(forward), dy: sin(forward)),
        restForward: CGVector(dx: cos(rest), dy: sin(rest)),
        bounds: screenFrame,
        planned: !dragging && !changesDisplay,
        route: dragging ? nil : route,
        startTime: now,
        speed: speed,
        queuedBehind: queuedBehind,
        fadesIn: fadesIn
    )
}

/// The glide that replaces `current` when its target window moves mid-flight: it starts at the drawn tip
/// with the tip's velocity and lands in the time the old glide had left.
func visualCursorRetargetGlide(
    _ current: CursorGlide, to moved: CGPoint, at now: CFTimeInterval, poseAngle: CGFloat, speed: CGFloat
) -> CursorGlide {
    let forward = visualCursorAppKitForwardHeading(renderRotation: poseAngle)
    let rest = visualCursorAppKitForwardHeading(renderRotation: 0)
    let tip = current.point(at: now)
    let velocity = current.velocity(at: now)
    let forwardVector = CGVector(dx: cos(forward), dy: sin(forward))
    let restVector = CGVector(dx: cos(rest), dy: sin(rest))
    let chord = CGVector(dx: moved.x - tip.x, dy: moved.y - tip.y)
    // Leave in the direction the tip is already moving, so the turn toward the moved target is a bend, not a
    // corner. No sideways arc: the target is following a window.
    let route = hypot(velocity.dx, velocity.dy) > 30 && hypot(moved.x - tip.x, moved.y - tip.y) > 1
        ? CursorPathPlanner.plan(start: tip, end: moved, bounds: nil, startForward: chord, restForward: chord,
                                 startTangent: velocity).path
        : nil
    return CursorGlide(
        start: tip, end: moved, startVelocity: velocity,
        startForward: forwardVector, restForward: restVector,
        bounds: nil, planned: false, route: route, startTime: now, speed: speed, queuedBehind: 0,
        fixedDuration: max(current.endTime - now, 0.08)
    )
}

/// Where the name tag sits in the cursor window: beside the arrow, just right of its lower edge (the arrow
/// points up-left, so its body hangs down-right of the tip). Next to a display's right edge it moves to the
/// left of the tip, and next to the bottom edge above it, so it is never cut off.
func visualCursorNameTagFrame(width: CGFloat, height: CGFloat, available: CGRect,
                              tip: CGPoint = SoftwareCursorPanelMetrics.tipAnchor) -> CGRect {
    var x = tip.x + 21
    if x + width > available.maxX { x = tip.x - 9 - width }
    x = min(max(x, available.minX), max(available.minX, available.maxX - width))
    var y = tip.y - 22 - height / 2
    if y < available.minY { y = tip.y + 6 }
    return CGRect(x: x, y: y, width: width, height: height)
}

/// What the arrow's angle aims for during `glide` at `time` (render rotation, radians). Shared by the
/// overlay and the offline motion renderer so both draw the same lean.
func visualCursorGlideTargetAngle(_ glide: CursorGlide, at time: CFTimeInterval, baseHeading: CGFloat) -> CGFloat {
    // Drags and window following stay upright.
    if case let .straight(tilt) = glide.shape, tilt == 0 { return 0 }
    guard let direction = glide.direction(at: time) else { return 0 }
    let rest = visualCursorAppKitForwardHeading(renderRotation: 0, artworkNeutralHeading: baseHeading)
    // The lean rises and falls with speed, read slightly ahead so the pose spring's lag puts the arrow
    // upright as the tip lands rather than after.
    let lead = min(0.03, glide.duration * 0.12)
    return visualCursorLean(direction: direction, restForward: CGVector(dx: cos(rest), dy: sin(rest)))
        * glide.speedFraction(at: min(time + lead, glide.endTime - 0.0001))
}

/// Moves up to this long travel straight. Longer ones bend in gradually, so there is no visible change of
/// style at any one distance.
let visualCursorStraightDistance: CGFloat = 48
/// From this distance on, a move gets its full bend.
let visualCursorFullBendDistance: CGFloat = 260
/// Largest lean (radians) of the arrow into a move that crosses its axis.
let visualCursorMaxLean: CGFloat = 0.2
/// The highest start rate (in path lengths per glide duration) the easing accepts without backtracking.
let visualCursorMaxInitialRate: CGFloat = 2.4

/// Progress (0...1) along the path at normalized time `s`, starting at `initialRate`.
///
/// Velocity is v(s) = (1-s)^3 * (r(1+3s) + c s^2) with c = 60 - 24r: it starts at rate r with no jolt, peaks a
/// little before the middle and lands with zero speed and zero acceleration. With r = 0 this is the asymmetric
/// minimum-jerk profile of an aimed human pointing move (quick start, longer gentle settle).
func visualCursorEase(_ s: CGFloat, initialRate: CGFloat = 0) -> CGFloat {
    let s = s.clamped(to: 0...1)
    let r = initialRate.clamped(to: 0...visualCursorMaxInitialRate)
    let c = 60 - 24 * r
    let s2 = s * s, s3 = s2 * s, s4 = s3 * s, s5 = s4 * s, s6 = s5 * s
    return r * (s - 2 * s3 + 2 * s4 - 0.6 * s5) + c * (s3 / 3 - 0.75 * s4 + 0.6 * s5 - s6 / 6)
}

/// d(progress)/d(s) of `visualCursorEase`.
func visualCursorEaseRate(_ s: CGFloat, initialRate: CGFloat = 0) -> CGFloat {
    let s = s.clamped(to: 0...1)
    let r = initialRate.clamped(to: 0...visualCursorMaxInitialRate)
    let u = 1 - s
    return u * u * u * (r * (1 + 3 * s) + (60 - 24 * r) * s * s)
}

/// One cursor glide, a pure function of time so every frame lands exactly on it whatever the frame clock does.
///
/// Moves bend into a shallow arc that grows with distance; drags, window following and display changes without
/// a route travel straight. Position follows the path by arc length, so the easing is the real on-screen speed
/// even where a path's control points are uneven. A glide that replaces one in flight carries its velocity.
struct CursorGlide {
    enum Shape {
        case planned(CursorMotionPath)
        /// Straight line; `tilt` is the peak lean (radians) into the hop.
        case straight(tilt: CGFloat)
    }

    let start: CGPoint
    let end: CGPoint
    let shape: Shape
    let startTime: CFTimeInterval
    let duration: CFTimeInterval
    /// Progress rate at the start (1 = the average rate), from a carried velocity.
    let initialRate: CGFloat
    let fadesIn: Bool
    /// Path length in points.
    let length: CGFloat
    /// Highest progress rate the easing reaches; speed fractions are relative to it.
    private let peakRate: CGFloat
    /// Cumulative arc length at evenly spaced path parameters, for the arc-length mapping.
    private let arcTable: [CGFloat]

    /// - Parameters:
    ///   - startForward: the arrow's current heading (AppKit).
    ///   - restForward: the arrow's resting heading (AppKit).
    ///   - planned: false forces a straight path for drags, window following, and screen changes.
    ///   - crossing: a point on a shared display edge to pass through (straight legs are bent smoothly through it).
    ///   - route: a ready path (multi-display routes, carried motion); wins over `crossing` and `planned`.
    init(
        start: CGPoint,
        end: CGPoint,
        startVelocity: CGVector,
        startForward: CGVector,
        restForward: CGVector,
        bounds: CGRect?,
        planned: Bool,
        via crossing: CGPoint? = nil,
        route: CursorMotionPath? = nil,
        startTime: CFTimeInterval,
        speed: CGFloat,
        queuedBehind: Int,
        fadesIn: Bool = false,
        fixedDuration: CFTimeInterval? = nil
    ) {
        self.start = start
        self.end = end
        self.startTime = startTime
        self.fadesIn = fadesIn
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)
        let carriedSpeed = hypot(startVelocity.dx, startVelocity.dy)
        let lean = visualCursorLean(direction: CGVector(dx: dx, dy: dy), restForward: restForward)

        var chosen: Shape = .straight(tilt: 0)
        if let route, route.start == start, route.end == end {
            chosen = .planned(route)
        } else if let crossing, hypot(crossing.x - start.x, crossing.y - start.y) > 0.5,
                  hypot(end.x - crossing.x, end.y - crossing.y) > 0.5 {
            chosen = .planned(CursorPathPlanner.through([start, crossing, end], displays: nil))
        } else if planned, distance > visualCursorStraightDistance {
            let tangent = carriedSpeed > 30 ? startVelocity : nil
            chosen = .planned(CursorPathPlanner.plan(
                start: start, end: end, bounds: bounds, startForward: startForward, restForward: restForward,
                startTangent: tangent
            ).path)
        } else if distance > 0.5 {
            chosen = .straight(tilt: planned ? lean : 0)
        }
        shape = chosen

        switch chosen {
        case let .planned(path):
            var table: [CGFloat] = [0]
            let samples = 48 * max(path.segments.count, 1)
            var previous = path.start
            for index in 1...samples {
                let point = path.point(at: CGFloat(index) / CGFloat(samples))
                table.append(table[index - 1] + hypot(point.x - previous.x, point.y - previous.y))
                previous = point
            }
            arcTable = table
            length = max(table[samples], distance)
        case .straight:
            arcTable = []
            length = distance
        }

        let computed = fixedDuration ?? visualCursorTravelDuration(distance: length, speed: speed, queuedBehind: queuedBehind)
        duration = max(computed, 0.001)

        // Carried momentum continues along the new path's start direction; the part pointing elsewhere is
        // absorbed by the path's own start tangent.
        var rate: CGFloat = 0
        if carriedSpeed > 1, length > 1 {
            let direction: CGVector
            switch chosen {
            case let .planned(path): direction = path.tangent(at: 0)
            case .straight: direction = distance > 0.001 ? CGVector(dx: dx / distance, dy: dy / distance) : .zero
            }
            let along = max(0, startVelocity.dx * direction.dx + startVelocity.dy * direction.dy)
            rate = (along * CGFloat(duration) / length).clamped(to: 0...visualCursorMaxInitialRate)
        }
        initialRate = rate
        var peak: CGFloat = 0
        for index in 0...64 { peak = max(peak, visualCursorEaseRate(CGFloat(index) / 64, initialRate: rate)) }
        peakRate = max(peak, 0.001)
    }

    var endTime: CFTimeInterval { startTime + duration }

    func isFinished(at time: CFTimeInterval) -> Bool { time - startTime >= duration }

    func timeFraction(at time: CFTimeInterval) -> CGFloat {
        CGFloat(((time - startTime) / duration).clamped(to: 0...1))
    }

    /// Fraction of the path covered at `time`.
    func progress(at time: CFTimeInterval) -> CGFloat {
        visualCursorEase(timeFraction(at: time), initialRate: initialRate)
    }

    /// Speed at `time` as a fraction of this glide's top speed (0 before the start and after landing).
    func speedFraction(at time: CFTimeInterval) -> CGFloat {
        guard time >= startTime, !isFinished(at: time) else { return 0 }
        return (visualCursorEaseRate(timeFraction(at: time), initialRate: initialRate) / peakRate).clamped(to: 0...1)
    }

    func point(at time: CFTimeInterval) -> CGPoint {
        point(progress: progress(at: time))
    }

    /// Path parameter at a fraction of the arc length.
    private func parameter(atArcFraction fraction: CGFloat) -> CGFloat {
        guard arcTable.count > 1, let total = arcTable.last, total > 0 else { return fraction }
        let target = fraction.clamped(to: 0...1) * total
        var low = 0
        var high = arcTable.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if arcTable[middle] < target { low = middle } else { high = middle }
        }
        let span = arcTable[high] - arcTable[low]
        let local = span > 0 ? (target - arcTable[low]) / span : 0
        return (CGFloat(low) + local) / CGFloat(arcTable.count - 1)
    }

    func point(progress p: CGFloat) -> CGPoint {
        switch shape {
        case let .planned(path):
            return p >= 1 ? end : path.point(at: parameter(atArcFraction: p))
        case .straight:
            return CGPoint(x: start.x + (end.x - start.x) * p, y: start.y + (end.y - start.y) * p)
        }
    }

    /// Velocity in points per second, from a symmetric difference of the exact curve.
    func velocity(at time: CFTimeInterval) -> CGVector {
        guard !isFinished(at: time) else { return CGVector(dx: 0, dy: 0) }
        let h = min(0.004, duration / 8)
        let a = point(at: max(startTime, time - h))
        let b = point(at: min(endTime, time + h))
        let span = CGFloat(min(endTime, time + h) - max(startTime, time - h))
        guard span > 0 else { return CGVector(dx: 0, dy: 0) }
        return CGVector(dx: (b.x - a.x) / span, dy: (b.y - a.y) / span)
    }

    /// Path tangent (AppKit) for a planned glide, nil for a straight one.
    func tangent(at time: CFTimeInterval) -> CGVector? {
        guard case let .planned(path) = shape else { return nil }
        return path.tangent(at: parameter(atArcFraction: min(progress(at: time), 0.999)))
    }

    /// Direction of travel at `time` (unit, AppKit).
    func direction(at time: CFTimeInterval) -> CGVector? {
        if let tangent = tangent(at: time), hypot(tangent.dx, tangent.dy) > 0.001 { return tangent }
        let dx = end.x - start.x, dy = end.y - start.y
        let distance = hypot(dx, dy)
        return distance > 0.5 ? CGVector(dx: dx / distance, dy: dy / distance) : nil
    }

    /// Lean (radians) of a straight hop at `time`: rises and falls with the hop's speed.
    func tilt(at time: CFTimeInterval) -> CGFloat {
        guard case let .straight(tilt) = shape, tilt != 0 else { return 0 }
        return tilt * speedFraction(at: time)
    }

    /// Opacity while a fresh cursor glides in.
    func alpha(at time: CFTimeInterval) -> CGFloat {
        guard fadesIn else { return 1 }
        let s = min(1, timeFraction(at: time) / 0.35)
        return s * s * (3 - 2 * s)
    }
}

/// Peak lean (render rotation, radians) for travel along `direction`: the tip turns toward the travel direction,
/// most for moves across the arrow's axis and not at all along it, so a move straight along or against the
/// arrow never flips its lean from side to side.
func visualCursorLean(direction: CGVector, restForward: CGVector) -> CGFloat {
    let length = hypot(direction.dx, direction.dy)
    let restLength = hypot(restForward.dx, restForward.dy)
    guard length > 0.001, restLength > 0.001 else { return 0 }
    let across = (restForward.dx * direction.dy - restForward.dy * direction.dx) / (length * restLength)
    return -visualCursorMaxLean * across
}

/// The arrow's angle, body offset and fog trail. The angle follows a target the glide gives (its path tangent,
/// or a scoot's tilt) through a well-damped spring, so it banks smoothly and never flips; body and fog lag
/// with the tip's true velocity.
struct CursorPoseDynamics {
    var angle: CGFloat = 0
    var angleVelocity: CGFloat = 0
    var smoothedVelocity = CGVector(dx: 0, dy: 0)

    /// A critically damped rotation spring with an eight-hertz natural frequency: quick enough that the
    /// arrow is upright when it lands, slow enough to bank smoothly.
    static let angleFrequency: CGFloat = 2 * .pi * 8

    /// Advances the pose toward `targetAngle` and returns the render state for `tip`.
    mutating func advance(
        tip: CGPoint,
        velocity: CGVector,
        targetAngle: CGFloat,
        idleAngleOffset: CGFloat,
        dt rawDT: CGFloat,
        baseHeading: CGFloat,
        configuration: CursorVisualDynamicsConfiguration
    ) -> CursorVisualRenderState {
        let dt = rawDT.clamped(to: 0...0.05)
        let blend = dt > 0 ? 1 - exp(-dt / 0.018) : 1
        smoothedVelocity = CGVector(
            dx: smoothedVelocity.dx + (velocity.dx - smoothedVelocity.dx) * blend,
            dy: smoothedVelocity.dy + (velocity.dy - smoothedVelocity.dy) * blend
        )
        // Render state is interpreted y-down (see visualCursorRuntimeRenderYAxisMultiplier).
        let renderVelocity = CGVector(dx: smoothedVelocity.dx, dy: -smoothedVelocity.dy)
        let speed = hypot(renderVelocity.dx, renderVelocity.dy)

        if dt > 0 {
            let displacement = Self.normalize(angle - targetAngle)
            let frequency = Self.angleFrequency
            let carry = angleVelocity + frequency * displacement
            let decay = exp(-frequency * dt)
            angle = Self.normalize(targetAngle + (displacement + carry * dt) * decay)
            angleVelocity = (angleVelocity - frequency * carry * dt) * decay
        }

        let direction: CGVector = speed > 0.001
            ? CGVector(dx: renderVelocity.dx / speed, dy: renderVelocity.dy / speed)
            : CGVector(dx: cos(baseHeading + idleAngleOffset), dy: sin(baseHeading + idleAngleOffset))
        let perpendicular = CGVector(dx: -direction.dy, dy: direction.dx)
        let back = -min(speed * configuration.bodyOffsetScale, configuration.bodyOffsetMax)
        let lateral = (angleVelocity * configuration.bodyLateralScale)
            .clamped(to: -configuration.bodyLateralMax...configuration.bodyLateralMax)
        let body = CGVector(
            dx: direction.dx * back + perpendicular.dx * lateral,
            dy: direction.dy * back + perpendicular.dy * lateral
        )
        let fogBack = -min(speed * configuration.fogOffsetScale, configuration.fogOffsetMax)
        let fog = CGVector(
            dx: direction.dx * fogBack + perpendicular.dx * lateral * 0.6,
            dy: direction.dy * fogBack + perpendicular.dy * lateral * 0.6
        )
        let offset = idleAngleOffset.clamped(
            to: -configuration.animatedAngleOffsetMax...configuration.animatedAngleOffsetMax
        )
        return CursorVisualRenderState(
            tipPosition: tip,
            rotation: Self.normalize(angle + offset),
            cursorBodyOffset: body,
            fogOffset: fog,
            fogOpacity: min(configuration.fogOpacityBase + speed * configuration.fogOpacityVelocityScale, 0.34),
            fogScale: 1 + min(speed * configuration.fogScaleVelocityScale, configuration.fogScaleMaxDelta)
        )
    }

    var isAtRest: Bool {
        abs(angle) < 0.002 && abs(angleVelocity) < 0.02 && hypot(smoothedVelocity.dx, smoothedVelocity.dy) < 1
    }

    static func normalize(_ value: CGFloat) -> CGFloat {
        var angle = value.truncatingRemainder(dividingBy: 2 * .pi)
        if angle > .pi { angle -= 2 * .pi }
        if angle < -.pi { angle += 2 * .pi }
        return angle
    }
}

/// Drives the overlay from the display's refresh. A CADisplayLink paces frames to vsync; a slow
/// fallback timer keeps time moving while no display link fires (locked screen, a window that is
/// ordered out). Nothing ever blocks or pumps the main run loop.
@MainActor
private final class CursorFrameClock: NSObject {
    private var link: CADisplayLink?
    private weak var linkedView: NSView?
    private var fallback: Timer?
    private(set) var lastTick: CFTimeInterval = 0
    private let onFrame: @MainActor (CFTimeInterval) -> Void
    private(set) var isRunning = false

    init(onFrame: @escaping @MainActor (CFTimeInterval) -> Void) {
        self.onFrame = onFrame
    }

    func start(on view: NSView?) {
        if let view, linkedView !== view || link == nil {
            link?.invalidate()
            let link = view.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
            // Ask for the display's full rate (120 Hz on ProMotion); macOS otherwise may pace an overlay lower.
            let maximum = Float(view.window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 120)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
            link.add(to: .main, forMode: .common)
            self.link = link
            linkedView = view
        }
        link?.isPaused = false
        if fallback == nil {
            let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated {
                    // Only steps in when the display link has gone quiet.
                    if CACurrentMediaTime() - self.lastTick > 1 / 40 { self.fire() }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            fallback = timer
        }
        if !isRunning { lastTick = CACurrentMediaTime() }
        isRunning = true
        // The app agent runs hidden, which lets App Nap throttle its timers and frame callbacks to a few
        // per second. Hold a latency-critical activity only while the cursor animates.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Animating the agent cursor"
            )
        }
    }

    private var activity: NSObjectProtocol?

    func stop() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        isRunning = false
        link?.isPaused = true
        fallback?.invalidate()
        fallback = nil
    }

    func invalidate() {
        stop()
        link?.invalidate()
        link = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        // Sample the motion at the moment this frame reaches the screen, not when the callback happened to
        // run: callbacks wander by a millisecond or more, presentation times do not, so steps stay even.
        fire(presentedAt: link.targetTimestamp)
    }

    private var lastPresented: CFTimeInterval = 0

    private func fire(presentedAt target: CFTimeInterval? = nil) {
        guard isRunning else { return }
        lastTick = CACurrentMediaTime()
        let time = max(target ?? lastTick, lastPresented)
        lastPresented = time
        onFrame(time)
    }
}

// MARK: - Overlay

/// One agent's cursor: its own window, queue, path and frame clock. Agents working in parallel each get one,
/// so their glides never pull a shared cursor back and forth between windows.
private final class CursorObservationWriter: @unchecked Sendable {
    static let shared = CursorObservationWriter()
    private let queue = DispatchQueue(label: "godspeed.cursor.observation", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: VisualCursorObservationSnapshot] = [:]
    private var scheduled = false

    func submit(_ snapshot: VisualCursorObservationSnapshot, at path: String) {
        let start = lock.withLock {
            pending[path] = snapshot
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            let batch = lock.withLock {
                let batch = pending
                pending = [:]
                if batch.isEmpty { scheduled = false }
                return batch
            }
            guard !batch.isEmpty else { return }
            for (path, snapshot) in batch {
                let url = URL(fileURLWithPath: path)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            }
        }
    }

    func flushForTesting() { queue.sync {} }
}

@MainActor
final class CursorStage {
    let client: String
    private let fallbackName: String
    /// A turn-end reset that waits for this cursor's queued work to play.
    private var deferredReset = false

    init(client: String, fallbackName: String = "Agent") {
        self.client = client
        self.fallbackName = fallbackName
        Self.createdCount += 1
        order = Self.createdCount
    }

    nonisolated(unsafe) private static var createdCount = 0
    /// Creation order: agents on screen together are numbered by it.
    let order: Int

    private let artwork = CursorArtwork.active
    private let renderBaseHeading = visualCursorRenderBaseHeading()
    private var panel: CursorPanel?
    private var cursorView: SoftwareCursorView?
    private let windowActivity = CursorWindowActivityOverlay()
    private var activeWindowBounds: CGRect?
    private var activityScreenMappings: [VisualCursorScreenMapping] = []

    /// Where the tip is drawn now; nil while the cursor is hidden.
    private var displayedTipPosition: CGPoint?
    private var lastDrawnTip: CGPoint?
    private var lastDrawnWindow: CGWindowID?
    private var missedVisibilityRead = false
    /// Where the tip rests once the current glide lands.
    private var restingTipPosition: CGPoint?
    private var activeTargetWindow: CursorTargetWindow?
    private var restingAnchor: CursorRestingAnchor?
    private var lastAnchorFrame: CGRect?

    private var glide: CursorGlide?
    private var pulse: ActivePulse?
    private var pose = CursorPoseDynamics()
    /// The tip's velocity on the last drawn frame; a new glide starts with it.
    private var tipVelocity = CGVector(dx: 0, dy: 0)
    private var lastFrameTime: CFTimeInterval = 0
    private var nextHousekeeping: CFTimeInterval = 0
    private var nextRetarget: CFTimeInterval = 0
    /// Feedback marks (typing, scroll, drag) hold the arrow upright under the mark.
    private var interactionIndicator: CursorInteractionIndicator?
    private var deliveredDragGesture: UInt64 = 0
    private var deliveredDragTimestamp: UInt64 = 0
    private var deliveredDragPhase: NativeDragProgress.Phase?
    private var timeline: [Step] = []
    private var observationPhase = "hidden"
    private var activeSettings = VisualCursorSettings(environment: [:])

    private var feedbackTimer: Timer?
    /// PURE's click ring plays on its own clock (longer than the press): start, secondary, strength.
    private var clickRing: (start: CFTimeInterval, secondary: Bool, strength: CGFloat)?
    var clickRingProgressForTesting: CGFloat? {
        clickRing.map { CGFloat((CACurrentMediaTime() - $0.start) / PureCursorLook.ringDuration) }
    }
    /// The status beside the arrow and when it began.
    private var status: (kind: CursorStatus, start: CFTimeInterval)?
    /// Tool calls of this agent that have started and not ended.
    private var callsInFlight = 0
    private var thinkingTimer: Timer?
    private var fadeTimer: Timer?
    /// Parked and still: after a moment the cursor rests at a low opacity (30 Nov 2026), until it moves again.
    private var restTimer: Timer?
    /// Checks the target window between actions, while no frame clock runs.
    private var watchTimer: Timer?
    /// Internal (not private) so CursorHideTimerTests can assert scheduling order.
    var hideTimer: Timer?

    private lazy var clock = CursorFrameClock { [weak self] time in self?.tick(at: time) }

    /// The cursor's opacity. It lives on the cursor view's layer: changing a window's alpha is a synchronous
    /// window-server call, which stalls a frame whenever the window server is busy.
    private var cursorAlpha: CGFloat {
        get { cursorView?.alphaValue ?? 0 }
        set { if let cursorView, cursorView.alphaValue != newValue { cursorView.alphaValue = newValue } }
    }

    /// The arrow's colour. The real-arrow style stays black unless a colour was chosen; the automatic per-agent
    /// tint then marks only the window glow, as a person's pointer would not change colour.
    private func glyphTint(for settings: VisualCursorSettings) -> CursorColor? {
        if let color = settings.color { return color }
        guard settings.automaticTint, SoftwareCursorGlyphRenderer.rotates(lensEnabled: settings.lensEnabled) else { return nil }
        return assignedTint
    }

    private struct ActivePulse {
        let point: CGPoint
        let startTime: CFTimeInterval
        let beatDuration: CFTimeInterval
        let beats: Int
        let strength: CGFloat
        let isSecondary: Bool
        let reducesMotion: Bool

        var gap: CFTimeInterval { beatDuration * 0.15 }
        var totalDuration: CFTimeInterval { beatDuration * Double(beats) + gap * Double(max(beats - 1, 0)) }

        /// Press depth and ripple for the beat playing at `time`.
        func sample(at time: CFTimeInterval) -> (press: CGFloat, ripple: CursorClickRipple?) {
            if reducesMotion {
                return (0, CursorClickRipple(progress: 0.5, strength: strength, reducesMotion: true, isSecondary: isSecondary))
            }
            let elapsed = time - startTime
            let period = beatDuration + gap
            let beat = min(Int(elapsed / period), beats - 1)
            let local = elapsed - Double(beat) * period
            guard local <= beatDuration else { return (0, nil) }
            let raw = CGFloat((local / beatDuration).clamped(to: 0...1))
            // Quick press, softer release.
            let attack = min(raw / 0.24, 1)
            let release = max((1 - raw) / 0.76, 0)
            let press = min(attack * attack * (3 - 2 * attack), release * release * (3 - 2 * release)) * strength
            return (press, CursorClickRipple(progress: raw, strength: strength, reducesMotion: false, isSecondary: isSecondary))
        }
    }

    /// One queued piece of cursor work. Glides and pulses take time; the others apply at once when
    /// they reach the head of the queue, so a click's pulse always plays after its glide lands.
    private enum Step {
        case glide(target: CGPoint, window: CursorTargetWindow?, anchor: CursorRestingAnchor?, settings: VisualCursorSettings)
        case pulse(target: CGPoint, clickCount: Int, button: MouseButtonKind, window: CursorTargetWindow?, anchor: CursorRestingAnchor?, settings: VisualCursorSettings)
        case settle(target: CGPoint, window: CursorTargetWindow?, anchor: CursorRestingAnchor?, settings: VisualCursorSettings)
        case beginFeedback(CursorInteractionFeedback, target: CGPoint?, window: CursorTargetWindow?, anchor: CursorRestingAnchor?, settings: VisualCursorSettings)
        case endFeedback(CursorInteractionFeedback, target: CGPoint?, window: CursorTargetWindow?, anchor: CursorRestingAnchor?, settings: VisualCursorSettings)
        case cancelFeedback(CursorInteractionFeedback)
        /// A status mark (hover ring, done check, failed cross) that shows once the steps before it played.
        case status(CursorStatus, settings: VisualCursorSettings)

        var isGlide: Bool { if case .glide = self { return true } else { return false } }
    }

    /// True while queued or playing cursor work remains.
    var isBusy: Bool { glide != nil || pulse != nil || !timeline.isEmpty }

    /// Steps still waiting behind the one playing; drives catch-up.
    var pendingStepCount: Int { timeline.count }

    var isVisible: Bool { panel?.isVisible == true && displayedTipPosition != nil }

    private(set) var currentAgentName: String?
    private(set) var assignedTint: CursorColor?

    /// Builds the window, draws the glyph once and sets up the frame clock without showing anything, so the
    /// first real move does not pay for them (about 110 ms, measured).
    func prewarm() {
        prepareWindowIfNeeded()
        cursorView?.needsDisplay = true
        cursorView?.displayIfNeeded()
        clock.start(on: cursorView)
        clock.stop()
    }

    /// Releases the window and frame clock of a cursor that is no longer needed.
    func shutdown() {
        reset()
        clock.invalidate()
        panel?.close()
        panel = nil
        cursorView = nil
        windowActivity.close()
    }

    // MARK: Public entry points (all return immediately)

    /// A disabled request must also dismiss this client's previous presentation. Merely skipping
    /// the new animation leaves an older glide, feedback mark or idle cursor visible.
    private func applyVisibilityPreference() -> Bool {
        guard VisualCursorSupport.isEnabled else {
            reset()
            return false
        }
        return true
    }

    func moveCursor(
        to targetPoint: CGPoint,
        in targetWindow: CursorTargetWindow?,
        anchor: CursorRestingAnchor? = nil
    ) {
        guard applyVisibilityPreference(), canPresentOverlay else { return }
        deferredReset = false
        // Claim only when another process holds the cursor (or none is shown). Re-claiming on every
        // move reset another OCU process mid-glide each time, so two agents made the cursor flicker.
        if SoftwareCursorOverlay.latestClaimPID != ProcessInfo.processInfo.processIdentifier || displayedTipPosition == nil {
            SoftwareCursorOverlay.claimDesktopCursor()
        }
        enqueue(.glide(target: targetPoint, window: targetWindow, anchor: anchor, settings: VisualCursorSupport.settings))
    }

    func pulseClick(
        at targetPoint: CGPoint,
        clickCount: Int,
        mouseButton: MouseButtonKind,
        in targetWindow: CursorTargetWindow?,
        anchor: CursorRestingAnchor? = nil
    ) {
        guard applyVisibilityPreference(), canPresentOverlay, SoftwareCursorOverlay.ownsCursor() else { return }
        deferredReset = false
        enqueue(.pulse(
            target: targetPoint, clickCount: max(clickCount, 1), button: mouseButton,
            window: targetWindow, anchor: anchor, settings: VisualCursorSupport.settings
        ))
    }

    func settle(
        at targetPoint: CGPoint,
        in targetWindow: CursorTargetWindow?,
        anchor: CursorRestingAnchor? = nil
    ) {
        guard applyVisibilityPreference(), canPresentOverlay, SoftwareCursorOverlay.ownsCursor() else { return }
        deferredReset = false
        enqueue(.settle(target: targetPoint, window: targetWindow, anchor: anchor, settings: VisualCursorSupport.settings))
    }

    func beginFeedback(
        _ feedback: CursorInteractionFeedback,
        at targetPoint: CGPoint? = nil,
        in targetWindow: CursorTargetWindow? = nil,
        anchor: CursorRestingAnchor? = nil
    ) {
        guard applyVisibilityPreference(), canPresentOverlay, SoftwareCursorOverlay.ownsCursor() else { return }
        guard targetPoint != nil || displayedTipPosition != nil || isBusy else { return }
        deferredReset = false
        enqueue(.beginFeedback(feedback, target: targetPoint, window: targetWindow, anchor: anchor, settings: VisualCursorSupport.settings))
    }

    func endFeedback(
        _ feedback: CursorInteractionFeedback,
        at targetPoint: CGPoint? = nil,
        in targetWindow: CursorTargetWindow? = nil,
        anchor: CursorRestingAnchor? = nil
    ) {
        guard applyVisibilityPreference(), SoftwareCursorOverlay.ownsCursor() else { return }
        enqueue(.endFeedback(feedback, target: targetPoint, window: targetWindow, anchor: anchor, settings: VisualCursorSupport.settings))
    }

    func cancelFeedback(_ feedback: CursorInteractionFeedback) {
        guard applyVisibilityPreference(), SoftwareCursorOverlay.ownsCursor() else { return }
        enqueue(.cancelFeedback(feedback))
    }

    /// A tool call of this agent began. If it runs on while the cursor has nothing to play (a read, a wait,
    /// a check), the cursor shows that it is waiting. Nothing appears when the cursor is not on screen.
    func callStarted() {
        callsInFlight += 1
        armThinking()
    }

    /// A tool call ended. `outcome` (done or failed) shows after the call's own cursor work has played, and
    /// only when the cursor is on screen or about to be.
    func callEnded(outcome: CursorStatus?) {
        callsInFlight = max(0, callsInFlight - 1)
        if callsInFlight == 0 {
            thinkingTimer?.invalidate()
            thinkingTimer = nil
            if status?.kind == .thinking { setStatus(nil) }
        }
        guard let outcome, VisualCursorSupport.settings.feedbackEnabled, canPresentOverlay,
              SoftwareCursorOverlay.ownsCursor(), isVisible || isBusy else { return }
        enqueue(.status(outcome, settings: VisualCursorSupport.settings))
    }

    /// A key or shortcut was pressed: the keycap shows beside the arrow where it rests.
    func showKey(_ key: String) {
        guard applyVisibilityPreference(), canPresentOverlay, SoftwareCursorOverlay.ownsCursor(),
              VisualCursorSupport.settings.feedbackEnabled, isVisible else { return }
        SoftwareCursorGlyphRenderer.keyLabel = PureCursorLook.keyLabel(key)
        enqueue(.status(.pressing, settings: VisualCursorSupport.settings))
    }

    /// A command with no pointer of its own (a menu item): its words in the state pill, like a key (30 Nov 2026:
    /// "no hidden actions").
    func showLabel(_ label: String) {
        guard applyVisibilityPreference(), canPresentOverlay, SoftwareCursorOverlay.ownsCursor(),
              VisualCursorSupport.settings.feedbackEnabled, isVisible else { return }
        SoftwareCursorGlyphRenderer.keyLabel = label
        enqueue(.status(.pressing, settings: VisualCursorSupport.settings))
    }

    /// The cursor rests on a hovered control: a still ring around the tip until the next move.
    func showHover() {
        guard applyVisibilityPreference(), canPresentOverlay, SoftwareCursorOverlay.ownsCursor(),
              VisualCursorSupport.settings.feedbackEnabled else { return }
        enqueue(.status(.hovering, settings: VisualCursorSupport.settings))
    }

    var statusForTesting: CursorStatus? { status?.kind }

    private func armThinking() {
        thinkingTimer?.invalidate()
        let timer = Timer(timeInterval: 0.3, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                thinkingTimer = nil
                startThinkingIfIdle()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        thinkingTimer = timer
    }

    private func startThinkingIfIdle() {
        // Waiting never replaces a state already shown (a hover, a done or failed mark).
        guard callsInFlight > 0, activeSettings.feedbackEnabled, isVisible, fadeTimer == nil, status == nil else { return }
        // Still moving or marking: look again shortly.
        guard !isBusy, interactionIndicator == nil else { armThinking(); return }
        setStatus(.thinking)
    }

    private func setStatus(_ kind: CursorStatus?, at now: CFTimeInterval = CACurrentMediaTime()) {
        guard status?.kind != kind || kind?.lifetime != nil else { return }
        status = kind.map { ($0, now) }
        cursorView?.needsDisplay = true
        guard kind != nil else { return }
        wakeFromRest()
        if kind == .thinking { cancelPendingHide() }
        if glide == nil, let tip = restingTipPosition ?? displayedTipPosition {
            render(tip: tip, velocity: .zero, at: now)
        }
        startClock()
    }

    /// Delivery is authoritative during a drag. Never replay a glide to a position that the
    /// real input passed earlier, or keep an old click animation in front of live progress.
    func presentDeliveredDrag(_ frame: CursorDeliveredDragFrame) {
        // Requests can wait for the input lock in a different order from their creation.
        // Compare the actual event time; an old gesture's late completion cannot replace a
        // newer posted position, while a waiting gesture that really posts later still can.
        guard frame.progress.timestamp >= deliveredDragTimestamp,
              frame.progress.timestamp != deliveredDragTimestamp || deliveredDragGesture == 0 || frame.gesture == deliveredDragGesture,
              applyVisibilityPreference(), canPresentOverlay else { return }
        deliveredDragGesture = frame.gesture
        deliveredDragTimestamp = frame.progress.timestamp
        deferredReset = false
        if SoftwareCursorOverlay.latestClaimPID != ProcessInfo.processInfo.processIdentifier || displayedTipPosition == nil {
            SoftwareCursorOverlay.claimDesktopCursor()
        }
        timeline.removeAll()
        glide = nil
        pulse = nil
        releaseTail = nil
        clearFeedback()
        cancelPendingHide()
        stopWatch()
        adopt(VisualCursorSupport.settings)
        prepareWindowIfNeeded()
        endFade()
        // While the button is down the tip is the posted screen point. Only after delivery
        // stops may a resting anchor follow a later move of the destination window.
        let anchor = frame.completion == nil ? nil : frame.target.anchor
        adoptAnchor(anchor)
        lastAnchorFrame = anchor?.windowBounds
        guard configureOrdering(relativeTo: frame.target.window) else { return }
        cursorAlpha = 1
        let point = clampTipPosition(frame.target.point)
        restingTipPosition = point
        interactionIndicator = CursorInteractionIndicator(feedback: .drag)
        deliveredDragPhase = frame.progress.phase
        observationPhase = frame.progress.phase == .moved || frame.progress.phase == .released ? "waiting" : "dragging"
        let now = CACurrentMediaTime()
        render(tip: point, velocity: .zero, at: now)
        switch frame.completion {
        case .delivered:
            run(.endFeedback(.drag, target: nil, window: frame.target.window,
                             anchor: anchor, settings: activeSettings), at: now)
        case .cancelled:
            clearFeedback()
            resumeIdle(at: now)
        case nil:
            scheduleHide(after: max(activeSettings.idleHideDelay, 12))
            startClock()
        }
    }

    /// The overlay window, exposed for tests that must observe presentation state.
    var overlayPanelForTesting: NSWindow? { panel }
    /// Where the arrow's tip is drawn on screen (AppKit), from the moved cursor view inside the still panel.
    var drawnTipForTesting: CGPoint? {
        guard let panel, let cursorView else { return nil }
        return CGPoint(x: panel.frame.minX + cursorView.frame.minX + artwork.geometry.tipAnchor.x,
                       y: panel.frame.minY + cursorView.frame.minY + artwork.geometry.tipAnchor.y)
    }
    var overlayAlphaForTesting: CGFloat { cursorAlpha }
    var activityPanelForTesting: NSWindow? { windowActivity.panelForTesting }

    /// Runs the main run loop until queued cursor work has played (tests and the smoke suite).
    func waitUntilIdleForTesting(timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while isBusy, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(1 / 120))
        }
    }

    /// Reset now, or once the queued animations have played (see `VisualCursorSupport.deferredReset`).
    func resetWhenIdle() {
        if VisualCursorSupport.isDraining || isBusy {
            deferredReset = true
        } else {
            fadeOutAndReset()
        }
    }

    /// The end of a turn: a visible cursor fades out (a new action takes it back mid-fade), a
    /// hidden one is simply cleared.
    private func fadeOutAndReset() {
        if panel?.isVisible == true, displayedTipPosition != nil, fadeTimer == nil {
            hideOverlay()
        } else if fadeTimer == nil {
            reset(preservePosition: true)
        }
    }

    func reset(preserveTimeline: Bool = false, preservePosition: Bool = false) {
        if !preservePosition {
            lastDrawnTip = nil
            lastDrawnWindow = nil
        }
        missedVisibilityRead = false
        if panel?.isVisible == true { trace("reset") }
        if !preserveTimeline {
            timeline.removeAll()
            deferredReset = false
        }
        glide = nil
        pulse = nil
        releaseTail = nil
        endFade()
        clearFeedback()
        status = nil
        clickRing = nil
        cursorView?.status = nil
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        cancelPendingHide()
        stopWatch()
        clock.stop()
        displayedTipPosition = nil
        restingTipPosition = nil
        activeTargetWindow = nil
        activeWindowBounds = nil
        windowActivity.hide()
        adoptAnchor(nil)
        pose = CursorPoseDynamics()
        tipVelocity = CGVector(dx: 0, dy: 0)
        cursorView?.rotation = 0
        observationPhase = "hidden"
        writeObservationSnapshot(tipPosition: nil, rotation: nil)
        panel?.orderOut(nil)
        cursorAlpha = 1
    }

    // MARK: Timeline

    private func enqueue(_ step: Step) {
        timeline.append(step)
        // A glide in flight is replaced by the next glide right away (velocity carries over), instead
        // of finishing its landing first. Pulses and marks still wait for their own glide to land.
        // A drag still lands on its press point first, so the drawn drag starts where the real one did.
        if step.isGlide, timeline.count == 1, let current = glide, pulse == nil,
           interactionIndicator != CursorInteractionIndicator(feedback: .drag) {
            let now = CACurrentMediaTime()
            glide = nil
            render(tip: current.point(at: now), velocity: current.velocity(at: now), angle: targetAngle(for: current, at: now), at: now)
        }
        advanceTimeline(at: CACurrentMediaTime())
        if glide != nil || pulse != nil || needsFrames {
            startClock()
        }
    }

    /// Starts every step whose turn has come. Instant steps run synchronously, so a settle or mark
    /// queued while nothing plays shows up at once.
    private func advanceTimeline(at now: CFTimeInterval) {
        if let current = glide, current.isFinished(at: now) { landGlide(current, at: now) }
        if let current = pulse {
            let elapsed = now - current.startTime
            // With more work waiting, leave time for a visible press without replaying an old pulse.
            let visibleDuration = current.beats == 1 ? current.totalDuration * 0.6 : current.totalDuration
            let deadline = timeline.isEmpty ? current.totalDuration : min(0.16, visibleDuration)
            if elapsed >= deadline { finishPulse(at: now) }
        }
        while glide == nil, pulse == nil, !timeline.isEmpty {
            let step = timeline.removeFirst()
            // Consecutive glides collapse: only the last one of a run is drawn, from wherever the tip is.
            if step.isGlide, timeline.first?.isGlide == true { continue }
            run(step, at: now)
        }
        if glide == nil, pulse == nil, timeline.isEmpty, deferredReset, !VisualCursorSupport.isDraining {
            deferredReset = false
            fadeOutAndReset()
        }
    }

    private func run(_ step: Step, at now: CFTimeInterval) {
        switch step {
        case let .glide(target, window, anchor, settings):
            adopt(settings)
            beginGlide(to: target, window: window, anchor: anchor, at: now)
        case let .pulse(target, clickCount, button, window, anchor, settings):
            adopt(settings)
            beginPulse(at: target, clickCount: clickCount, button: button, window: window, anchor: anchor, now: now)
        case let .settle(target, window, anchor, settings):
            adopt(settings)
            if arrive(at: target, window: window, anchor: anchor, now: now) { return }
            if displayedTipPosition != nil, interactionIndicator == nil { resumeIdle(at: now) }
        case let .beginFeedback(feedback, target, window, anchor, settings):
            adopt(settings)
            guard let point = target ?? displayedTipPosition else { return }
            clearFeedback()
            cancelPendingHide()
            if target != nil {
                arrive(at: point, window: window, anchor: anchor, now: now, keepsIdle: true)
            }
            guard displayedTipPosition != nil else { return }
            interactionIndicator = CursorInteractionIndicator(feedback: feedback)
            observationPhase = interactionIndicator?.phase ?? observationPhase
            // The mark shows at once, not on the next frame.
            if glide == nil, let tip = restingTipPosition ?? displayedTipPosition {
                render(tip: tip, velocity: CGVector(dx: 0, dy: 0), at: now)
            }
            // Recover if an interrupted operation never queues its completion.
            scheduleHide(after: max(activeSettings.idleHideDelay, 12))
            startClock()
        case let .endFeedback(feedback, target, window, anchor, settings):
            guard interactionIndicator == CursorInteractionIndicator(feedback: feedback) else { return }
            adopt(settings)
            cancelPendingHide()
            if let target, arrive(at: target, window: window, anchor: anchor, now: now, keepsIdle: true) {
                timeline.insert(step, at: 0)
                return
            }
            guard displayedTipPosition != nil else { return }
            interactionIndicator?.isCompleted = true
            observationPhase = interactionIndicator?.phase ?? observationPhase
            if glide == nil, let tip = restingTipPosition ?? displayedTipPosition {
                render(tip: tip, velocity: CGVector(dx: 0, dy: 0), at: now)
            }
            startClock()
            feedbackTimer?.invalidate()
            let timer = Timer(timeInterval: feedback.completionDuration, repeats: false) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated {
                    clearFeedback()
                    resumeIdle(at: CACurrentMediaTime())
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            feedbackTimer = timer
        case let .cancelFeedback(feedback):
            guard interactionIndicator == CursorInteractionIndicator(feedback: feedback) else { return }
            clearFeedback()
            resumeIdle(at: now)
        case let .status(kind, settings):
            adopt(settings)
            guard displayedTipPosition != nil, panel?.isVisible == true, fadeTimer == nil else { return }
            setStatus(kind, at: now)
            // A one-shot mark is seen before the cursor fades.
            scheduleHide(after: max(activeSettings.idleHideDelay, (kind.lifetime ?? 0) + 0.3))
        }
    }

    private func adopt(_ settings: VisualCursorSettings) {
        let nameChanged = activeSettings.agentName != settings.agentName
        let labelChanged = activeSettings.labelEnabled != settings.labelEnabled
        activeSettings = settings
        if nameChanged || currentAgentName == nil {
            currentAgentName = SoftwareCursorOverlay.nameForCursor(client: client, preferred: settings.agentName ?? fallbackName)
            updateNameTag()
        }
        if labelChanged { updateNameTag() }
        if settings.automaticTint && assignedTint == nil {
            assignedTint = SoftwareCursorOverlay.tintForCursor(client: client)
        }
        cursorView?.tint = glyphTint(for: settings)
        cursorView?.lensEnabled = settings.lensEnabled
        cursorView?.prefersReducedMotion = settings.reducedMotion
    }

    private var targetAppName: String?

    private func updateNameTag() {
        let label = activeSettings.labelEnabled ? currentAgentName.map { name in
            targetAppName.map { "\(name) · \($0)" } ?? name
        } : nil
        if cursorView?.agentName != label {
            cursorView?.agentName = label
            cursorView?.needsDisplay = true
        }
    }

    private var reducesMotion: Bool {
        activeSettings.reducedMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func beginGlide(
        to targetPoint: CGPoint, window: CursorTargetWindow?, anchor: CursorRestingAnchor?, at now: CFTimeInterval,
        keepsFeedback: Bool = false
    ) {
        if !keepsFeedback, interactionIndicator != CursorInteractionIndicator(feedback: .drag) { clearFeedback() }
        clearStatus()
        prepareWindowIfNeeded()
        endFade()
        wakeFromRest()
        releaseTail = nil
        cancelPendingHide()
        // A move alone must still own a disappearance: if the pipeline throws before any settle or
        // pulse is queued, nothing else schedules the hide. Long enough for a slow action to finish.
        scheduleHide(after: max(activeSettings.idleHideDelay, 12))

        adoptAnchor(anchor)
        lastAnchorFrame = anchor.flatMap { CursorWindowFrameTracker.liveFrame(for: $0.windowID) } ?? anchor?.windowBounds
        let target = clampTipPosition(liveTargetPoint(targetPoint, anchor: anchor))
        restingTipPosition = target
        let screens = NSScreen.screens
        let screenFrame = (screen(containing: target) ?? nearestScreen(to: target))?.frame
        let changesWindow = activeTargetWindow?.windowID != window?.windowID
        if changesWindow { panel?.orderOut(nil) }
        let wasVisible = panel?.isVisible == true && cursorAlpha > 0
        let approachFrame = wasVisible ? nil : window.flatMap {
            windowApproachFrame(target: target, screenFrame: screenFrame, window: $0)
        }
        let remembered = lastDrawnWindow == window?.windowID ? lastDrawnTip : nil
        let existingTip = (wasVisible ? displayedTipPosition : remembered).flatMap { tip -> CGPoint? in
            guard screens.contains(where: { $0.frame.contains(tip) }) else { return nil }
            if !wasVisible, window != nil, approachFrame?.contains(tip) != true { return nil }
            return tip
        }
        let startFrame = existingTip.flatMap { tip in screens.first { $0.frame.contains(tip) }?.frame }
        let changesDisplay = existingTip != nil && startFrame != screenFrame
        var route: CursorMotionPath?
        var leavesDisplay = false
        if changesDisplay, let existingTip {
            let displays = screens.map(\.frame)
            leavesDisplay = !CursorPathPlanner.isVisibleTrip(from: existingTip, to: target, displays: displays)
            // Across offset displays the cursor banks through the shared edges (any number of displays).
            if leavesDisplay, let waypoints = CursorPathPlanner.route(from: existingTip, to: target, displays: displays) {
                route = CursorPathPlanner.through(waypoints, displays: displays)
            }
        }
        // A real display gap has no point to draw on. Fade in on the
        // destination instead of animating an off-screen pointer.
        let dragging = interactionIndicator == CursorInteractionIndicator(feedback: .drag)
        let leftTargetWindow = changesDisplay && window.map { window in
            guard let existingTip else { return false }
            return windowApproachFrame(target: existingTip, screenFrame: startFrame, window: window) == nil
        } == true
        let disconnected = leavesDisplay && (route == nil || dragging)
        let continuedTip = disconnected || leftTargetWindow ? nil : existingTip
        let visible = wasVisible && continuedTip != nil
        let freshBounds: CGRect?
        if let window {
            freshBounds = approachFrame ?? (visible ? nil : windowApproachFrame(target: target, screenFrame: screenFrame, window: window))
        } else {
            freshBounds = screenFrame
        }
        let freshStart = freshBounds.map {
            let distance = min(96, min($0.width, $0.height) * 0.32)
            return clampTipPosition(visualCursorFreshStartPoint(
                target: target, forward: restingForwardVector(), distance: distance, keptInside: $0
            ))
        } ?? target
        let start = continuedTip ?? freshStart
        let distance = hypot(target.x - start.x, target.y - start.y)
        let velocity = visible ? tipVelocity : CGVector(dx: 0, dy: 0)
        let speed = activeSettings.speed
        let instant = reducesMotion || !speed.isFinite || speed <= 0
        let candidate = instant ? nil : visualCursorPlanGlide(
            from: start, to: target, velocity: velocity, poseAngle: visible ? pose.angle : 0,
            screenFrame: continuedTip != nil ? screenFrame : freshBounds ?? screenFrame,
            dragging: dragging, changesDisplay: continuedTip != nil && changesDisplay, route: continuedTip == nil ? nil : route,
            at: now, speed: speed, queuedBehind: timeline.count, fadesIn: !visible
        )
        let duration = candidate.map { $0.duration > 0.0011 ? $0.duration : 0 } ?? 0
        trace("move from=(\(Int(start.x)),\(Int(start.y))) to=(\(Int(target.x)),\(Int(target.y))) fresh=\(!visible) ms=\(Int(duration * 1000))")
        observationPhase = "moving"

        if !visible {
            panel?.orderOut(nil)
            pose = CursorPoseDynamics()
            cursorAlpha = duration > 0 ? 0 : 1
            render(tip: duration > 0 ? start : target, velocity: CGVector(dx: 0, dy: 0), at: now)
        }
        guard configureOrdering(relativeTo: window) else { return }
        startWatch()

        guard let candidate, duration > 0, distance > 0.5 || hypot(velocity.dx, velocity.dy) > 30 else {
            glide = nil
            cursorAlpha = 1
            scheduleStandaloneMoveHide()
            render(tip: target, velocity: .zero, at: now)
            return
        }
        glide = candidate
        nextRetarget = now + 0.1
        startClock()
    }

    private func landGlide(_ landed: CursorGlide, at now: CFTimeInterval) {
        glide = nil
        cursorAlpha = 1
        scheduleStandaloneMoveHide()
        render(tip: landed.end, velocity: .zero, at: now)
    }

    private func scheduleStandaloneMoveHide() {
        guard timeline.isEmpty, interactionIndicator == nil else { return }
        observationPhase = "idle"
        scheduleHide(after: activeSettings.idleHideDelay)
        scheduleRest()
    }

    /// Puts the cursor on `targetPoint` for a step that does not travel itself (a pulse, a mark, a
    /// settle). A hidden or displaced cursor approaches before the next step plays.
    /// Returns true when a glide was started.
    @discardableResult
    private func arrive(
        at targetPoint: CGPoint, window: CursorTargetWindow?, anchor: CursorRestingAnchor?,
        now: CFTimeInterval, keepsIdle: Bool = false
    ) -> Bool {
        prepareWindowIfNeeded()
        endFade()
        adoptAnchor(anchor)
        let target = clampTipPosition(liveTargetPoint(targetPoint, anchor: anchor))
        let hidden = displayedTipPosition == nil || panel?.isVisible != true
        if hidden || activeTargetWindow?.windowID != window?.windowID
            || displayedTipPosition.map({ hypot($0.x - target.x, $0.y - target.y) > 0.5 }) == true {
            beginGlide(to: targetPoint, window: window, anchor: anchor, at: now, keepsFeedback: keepsIdle)
            return glide != nil
        }
        if restingTipPosition != target { releaseTail = nil }
        restingTipPosition = target
        guard configureOrdering(relativeTo: window) else { return false }
        render(tip: target, velocity: .zero, at: now)
        startWatch()
        if !keepsIdle { startClock() }
        return false
    }

    private func beginPulse(
        at targetPoint: CGPoint, clickCount: Int, button: MouseButtonKind,
        window: CursorTargetWindow?, anchor: CursorRestingAnchor?, now: CFTimeInterval
    ) {
        clearFeedback()
        clearStatus()
        cancelPendingHide()
        // The pulse plays where the tip lands. If it still has to get there, glide first and put the
        // pulse back at the head of the queue.
        if arrive(at: targetPoint, window: window, anchor: anchor, now: now) {
            timeline.insert(.pulse(
                target: targetPoint, clickCount: clickCount, button: button,
                window: window, anchor: anchor, settings: activeSettings
            ), at: 0)
            return
        }
        let duration = activeSettings.feedbackEnabled
            ? visualCursorClickPulseDuration(speed: activeSettings.speed, queuedBehind: timeline.count) : 0
        guard panel?.isVisible == true, let point = restingTipPosition else { return }
        trace("pulse at=(\(Int(point.x)),\(Int(point.y))) count=\(clickCount) ms=\(Int(duration * 1000))")
        observationPhase = "pulse"
        guard duration > 0 else {
            resumeIdle(at: now)
            return
        }
        // Multi-click beats stay readable without holding up later actions.
        let requested = min(max(clickCount, 1), 3)
        let beats = duration / sqrt(Double(requested)) < 0.04 ? 1 : requested
        if SoftwareCursorGlyphRenderer.style == .pure, !reducesMotion {
            clickRing = (now, button == .right, button == .right ? 0.82 : 1)
        }
        pulse = ActivePulse(
            point: point,
            startTime: now,
            beatDuration: duration / sqrt(Double(beats)),
            beats: beats,
            strength: button == .right ? 0.82 : 1,
            isSecondary: button == .right,
            reducesMotion: reducesMotion
        )
        startClock()
    }

    private func finishPulse(at now: CFTimeInterval) {
        if let current = pulse, !current.reducesMotion {
            let elapsed = now - current.startTime
            let progress = CGFloat((elapsed / current.beatDuration).clamped(to: 0...1))
            if progress < 1 {
                // Cut short for queued work: the press and ripple finish over a short tail as the cursor moves on.
                releaseTail = ReleaseTail(
                    press: cursorView?.clickProgress ?? 0, rippleProgress: progress,
                    strength: current.strength, isSecondary: current.isSecondary, startTime: now
                )
            }
        }
        pulse = nil
        resumeIdle(at: now)
    }

    private struct ReleaseTail {
        let press: CGFloat
        let rippleProgress: CGFloat
        let strength: CGFloat
        let isSecondary: Bool
        let startTime: CFTimeInterval
        static let duration: CFTimeInterval = 0.09

        func sample(at time: CFTimeInterval) -> (press: CGFloat, ripple: CursorClickRipple?)? {
            let t = CGFloat((time - startTime) / Self.duration)
            guard t < 1 else { return nil }
            let eased = 1 - (1 - t) * (1 - t)
            return (press * (1 - eased), CursorClickRipple(
                progress: rippleProgress + (1 - rippleProgress) * eased,
                strength: strength, reducesMotion: false, isSecondary: isSecondary
            ))
        }
    }

    private var releaseTail: ReleaseTail?

    // MARK: Frame loop

    private var needsFrames: Bool {
        guard panel?.isVisible == true, displayedTipPosition != nil else { return false }
        return glide != nil || pulse != nil || releaseTail != nil || !pose.isAtRest || statusAnimates
            || (SoftwareCursorGlyphRenderer.style == .pure && interactionIndicator?.feedback == .typing)
            || clickRing != nil
    }

    /// Waiting turns, and one-shot marks fade; a hover ring only animates while it appears.
    private var statusAnimates: Bool {
        guard let status, activeSettings.feedbackEnabled else { return false }
        return status.kind == .thinking || status.kind.lifetime != nil
            || CACurrentMediaTime() - status.start < 0.2
    }

    private func startClock() {
        guard panel != nil else { return }
        if !clock.isRunning { lastFrameTime = CACurrentMediaTime() }
        clock.start(on: cursorView)
        stopWatch()
    }

    private func tick(at now: CFTimeInterval) {
        let tickStart = CACurrentMediaTime()
        defer { SoftwareCursorOverlay.tickCostObserverForTesting?(CACurrentMediaTime() - tickStart) }
        guard panel?.isVisible == true || glide != nil || pulse != nil || !timeline.isEmpty else {
            clock.stop()
            return
        }

        // Window bookkeeping is a few window-server round trips. Ten times a second is plenty to
        // stay above a target window that gets raised, and never costs a frame.
        if now >= nextHousekeeping {
            let moving = glide != nil || pulse != nil
            nextHousekeeping = now + (moving ? 0.25 : 0.1)
            if !refreshActiveOrdering(reorder: !moving) { return }
        }
        if now >= nextRetarget {
            nextRetarget = now + 0.05
            followMovedWindow(at: now)
        }

        advanceTimeline(at: now)
        if let current = status, let lifetime = current.kind.lifetime, now - current.start >= lifetime {
            clearStatus()
        }

        guard fadeTimer == nil else { return }
        guard displayedTipPosition != nil else {
            if glide == nil, pulse == nil, timeline.isEmpty { clock.stop() }
            return
        }

        if let glide {
            cursorAlpha = glide.alpha(at: now)
            render(tip: glide.point(at: now), velocity: glide.velocity(at: now), angle: targetAngle(for: glide, at: now), at: now)
        } else {
            render(tip: restingTipPosition ?? displayedTipPosition!, velocity: CGVector(dx: 0, dy: 0), at: now)
        }

        if !needsFrames, timeline.isEmpty {
            clock.stop()
            startWatch()
        }
    }

    /// Draws one frame. Position is exact; the lean comes from the pose spring.
    private func render(tip: CGPoint, velocity: CGVector, angle targetAngle: CGFloat = 0, at now: CFTimeInterval) {
        guard let panel, let cursorView else { return }
        let dt = CGFloat(max(0, now - lastFrameTime))
        lastFrameTime = now

        var state = pose.advance(
            tip: tip,
            velocity: reducesMotion ? CGVector(dx: 0, dy: 0) : velocity,
            targetAngle: reducesMotion ? 0 : targetAngle,
            idleAngleOffset: 0,
            dt: dt,
            baseHeading: renderBaseHeading,
            configuration: .fast(speed: activeSettings.speed.isFinite ? activeSettings.speed : 1)
        )
        if reducesMotion {
            pose = CursorPoseDynamics()
            state = initialRenderState(at: tip)
        }

        var press: CGFloat = 0
        var ripple: CursorClickRipple?
        if let pulse {
            (press, ripple) = pulse.sample(at: now)
            releaseTail = nil
        } else if let tail = releaseTail {
            if let sample = tail.sample(at: now) { (press, ripple) = sample } else { releaseTail = nil }
        }
        if let ring = clickRing {
            let progress = CGFloat((now - ring.start) / PureCursorLook.ringDuration)
            if progress >= 1 {
                clickRing = nil
            } else {
                ripple = CursorClickRipple(progress: progress, strength: ring.strength, reducesMotion: false, isSecondary: ring.secondary)
            }
        }
        if !activeSettings.feedbackEnabled {
            press = 0
            ripple = nil
            releaseTail = nil
            clickRing = nil
        }

        if !SoftwareCursorGlyphRenderer.rotates(lensEnabled: activeSettings.lensEnabled) {
            state = CursorVisualRenderState(
                tipPosition: state.tipPosition, rotation: 0, cursorBodyOffset: .zero, fogOffset: .zero,
                fogOpacity: 0, fogScale: 1
            )
        }
        let origin = artwork.geometry.origin(forTipPosition: state.tipPosition)
        // Whole-pixel steps on a 1x display and half-pixel on Retina keep the glyph crisp at rest
        // without making a slow glide visibly step.
        let display = screen(containing: state.tipPosition) ?? panel.screen
        let scale = display?.backingScaleFactor ?? 2
        let snapped = CGPoint(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale)
        // The panel jumps only when the tip changes display; every other frame moves just the view's layer.
        if let host = display?.frame, panel.frame != host { panel.setFrame(host, display: false) }
        let local = CGPoint(x: snapped.x - panel.frame.minX, y: snapped.y - panel.frame.minY)
        if cursorView.frame.origin != local { cursorView.setFrameOrigin(local) }
        let badgeFrame = cursorView.bounds.insetBy(dx: 4, dy: 0)
        let labelViewport = display.map { screen in
            badgeFrame.intersection(screen.frame.insetBy(dx: 2, dy: 2).offsetBy(dx: -snapped.x, dy: -snapped.y))
        } ?? badgeFrame

        // Keep the internal drag/typing lifecycle even when its visual badge is hidden: drag
        // paths still need their straight-line motion and balanced begin/end boundaries.
        let visibleIndicator = activeSettings.feedbackEnabled ? interactionIndicator : nil
        let changed = cursorView.rotation != state.rotation
            || cursorView.cursorBodyOffset != state.cursorBodyOffset
            || cursorView.fogOffset != state.fogOffset
            || cursorView.fogOpacity != state.fogOpacity
            || cursorView.fogScale != state.fogScale
            || cursorView.clickProgress != press
            || (cursorView.ripple == nil) != (ripple == nil)
            || ripple != nil
            || cursorView.indicator != visibleIndicator
            || cursorView.lensEnabled != activeSettings.lensEnabled
        let statusFrame = activeSettings.feedbackEnabled
            ? status.map { CursorStatusFrame(kind: $0.kind, age: max(0, now - $0.start)) } : nil
        let agentNumber = SoftwareCursorOverlay.agentNumber(for: self)
        let statusChanged = statusFrame != nil || cursorView.status != nil || cursorView.agentNumber != agentNumber
            || (SoftwareCursorGlyphRenderer.style == .pure && visibleIndicator?.feedback == .typing)
        cursorView.status = statusFrame
        cursorView.agentNumber = agentNumber
        let labelMoved = cursorView.labelViewport != labelViewport || statusChanged
        cursorView.rotation = state.rotation
        cursorView.cursorBodyOffset = state.cursorBodyOffset
        cursorView.fogOffset = state.fogOffset
        cursorView.fogOpacity = state.fogOpacity
        cursorView.fogScale = state.fogScale
        cursorView.clickProgress = press
        cursorView.ripple = ripple
        cursorView.indicator = visibleIndicator
        cursorView.lensEnabled = activeSettings.lensEnabled
        cursorView.labelViewport = labelViewport
        // Per frame only the glyph square is redrawn; the wide window's name-tag room is redrawn only when the
        // tag moves (screen edge) or the cursor appears.
        if labelMoved || displayedTipPosition == nil {
            cursorView.needsDisplay = true
        } else if changed {
            cursorView.setNeedsDisplay(SoftwareCursorPanelMetrics.glyphRect)
        }
        displayedTipPosition = state.tipPosition
        if panel.isVisible, cursorAlpha > 0, display?.frame.contains(state.tipPosition) == true {
            lastDrawnTip = state.tipPosition
            lastDrawnWindow = activeTargetWindow?.windowID
        }
        tipVelocity = velocity
        if panel.isVisible, cursorAlpha > 0 {
            writeObservationSnapshot(tipPosition: state.tipPosition, rotation: state.rotation)
        }
        SoftwareCursorOverlay.frameObserverForTesting?(now, state, press)
        updateWindowActivity()
    }

    private func initialRenderState(at tipPosition: CGPoint) -> CursorVisualRenderState {
        CursorVisualRenderState(
            tipPosition: tipPosition,
            rotation: 0,
            cursorBodyOffset: CGVector(dx: 0, dy: 0),
            fogOffset: CGVector(dx: 0, dy: 0),
            fogOpacity: CursorVisualDynamicsConfiguration.officialInspired.fogOpacityBase,
            fogScale: 1
        )
    }

    // MARK: Idle, hide, fade

    private func resumeIdle(at now: CFTimeInterval) {
        guard glide == nil else { return }
        observationPhase = "idle"
        scheduleHide(after: activeSettings.idleHideDelay)
        scheduleRest()
        if let tip = restingTipPosition ?? displayedTipPosition {
            render(tip: tip, velocity: .zero, at: now)
        }
        if needsFrames { startClock() } else { startWatch() }
    }

    /// Rests the parked cursor: it dims softly once nothing has moved for `PureCursorLook.restDelay`. A state with its
    /// own motion (waiting, a key, a click mark) keeps it awake; the next glide or state brings it straight back.
    private func scheduleRest() {
        restTimer?.invalidate()
        let timer = Timer(timeInterval: PureCursorLook.restDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                restTimer = nil
                guard glide == nil, status == nil, interactionIndicator == nil, fadeTimer == nil,
                      panel?.isVisible == true, cursorAlpha > PureCursorLook.restAlpha + 0.01 else { return }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.45
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    cursorView?.animator().alphaValue = PureCursorLook.restAlpha
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        restTimer = timer
    }

    /// Back to full strength at once (a glide, a click, a state).
    private func wakeFromRest() {
        restTimer?.invalidate()
        restTimer = nil
        if fadeTimer == nil, panel?.isVisible == true, cursorAlpha < 1 { cursorAlpha = 1 }
    }

    func scheduleHide(after delay: TimeInterval) {
        hideTimer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                hideTimer = nil
                // Work still queued or playing owns the cursor; it schedules its own hide.
                if isBusy || status?.kind == .thinking {
                    scheduleHide(after: max(0.25, activeSettings.idleHideDelay))
                    return
                }
                hideOverlay()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    private func cancelPendingHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    private func clearStatus() {
        guard status != nil else { return }
        status = nil
        cursorView?.status = nil
        cursorView?.needsDisplay = true
        // A call still running gets its waiting mark back once this motion has played.
        if callsInFlight > 0, thinkingTimer == nil { armThinking() }
    }

    private func clearFeedback() {
        feedbackTimer?.invalidate()
        feedbackTimer = nil
        interactionIndicator = nil
        deliveredDragPhase = nil
        cursorView?.indicator = nil
        cursorView?.needsDisplay = true
    }

    private func endFade() {
        guard let fadeTimer else { return }
        fadeTimer.invalidate()
        self.fadeTimer = nil
        cursorAlpha = 1
    }

    private func hideOverlay() {
        guard let panel, panel.isVisible else { return }
        // A fade already running owns the hide.
        guard fadeTimer == nil else { return }
        timeline.removeAll()
        glide = nil
        pulse = nil
        releaseTail = nil
        cancelPendingHide()
        clearFeedback()
        status = nil
        clickRing = nil
        cursorView?.status = nil
        windowActivity.hide()
        stopWatch()
        clock.stop()
        trace("hide")
        if reducesMotion {
            finishHide(panel)
            return
        }
        // 180 ms smoothstep fade on its own timer; any new action ends it at once (see endFade).
        let start = CACurrentMediaTime()
        let duration: CFTimeInterval = 0.18
        let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                let t = CGFloat(min(1, (CACurrentMediaTime() - start) / duration))
                if t >= 1 {
                    finishHide(panel)
                    return
                }
                cursorAlpha = 1 - t * t * (3 - 2 * t)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    private func finishHide(_ panel: CursorPanel) {
        fadeTimer?.invalidate()
        fadeTimer = nil
        panel.orderOut(nil)
        cursorAlpha = 1
        displayedTipPosition = nil
        restingTipPosition = nil
        activeTargetWindow = nil
        activeWindowBounds = nil
        windowActivity.hide()
        adoptAnchor(nil)
        pose = CursorPoseDynamics()
        tipVelocity = CGVector(dx: 0, dy: 0)
        // The next fresh start reads the glyph's heading; a stale turn from the last session would bend it.
        cursorView?.rotation = 0
        observationPhase = "hidden"
        writeObservationSnapshot(tipPosition: nil, rotation: nil)
    }

    // MARK: Window following and ordering

    /// Between actions, follow the anchor without running a continuous display clock.
    private func startWatch() {
        guard !clock.isRunning, activeTargetWindow != nil || restingAnchor != nil, panel?.isVisible == true,
              fadeTimer == nil else { return }
        guard watchTimer == nil else { return }
        let timer = Timer(timeInterval: restingAnchor == nil ? 0.1 : 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard panel?.isVisible == true, fadeTimer == nil, !clock.isRunning else {
                    stopWatch()
                    return
                }
                let now = CACurrentMediaTime()
                if now >= nextHousekeeping {
                    nextHousekeeping = now + 0.1
                    guard refreshActiveOrdering() else { return }
                }
                followMovedWindow(at: now)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchTimer = timer
    }

    private func stopWatch() {
        watchTimer?.invalidate()
        watchTimer = nil
    }

    /// Keeps a resting or gliding cursor on its window when that window moves: a glide bends toward
    /// the new spot from where it is (velocity kept); a resting cursor follows directly.
    private func followMovedWindow(at now: CFTimeInterval) {
        guard let moved = movedAnchorTarget() else { return }
        observationPhase = glide == nil ? "reanchored" : "retargeted"
        if let tip = glide?.point(at: now) ?? displayedTipPosition,
           !CursorPathPlanner.isVisibleTrip(from: tip, to: moved, displays: NSScreen.screens.map(\.frame)) {
            panel?.orderOut(nil)
            lastDrawnTip = nil
            pulse = nil
            beginGlide(to: moved, window: activeTargetWindow, anchor: restingAnchor, at: now, keepsFeedback: true)
            return
        }
        if let current = glide {
            glide = visualCursorRetargetGlide(current, to: moved, at: now, poseAngle: pose.angle, speed: activeSettings.speed)
        } else {
            render(tip: moved, velocity: CGVector(dx: 0, dy: 0), at: now)
        }
    }

    /// Returns false when the cursor's old target is gone, so the caller stops processing that frame.
    @discardableResult
    private func refreshActiveOrdering(reorder: Bool = true) -> Bool {
        guard let activeTargetWindow else { return true }
        // On screen, not merely listed: a window moved to another Space or minimized is still listed,
        // and the cursor would float over the desktop the user is on.
        let info = windowInfo(activeTargetWindow.windowID)
        let onscreen = info?[kCGWindowIsOnscreen as String] as? Bool
        guard onscreen == true,
              let info,
              let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue else {
            if onscreen != false, !missedVisibilityRead {
                missedVisibilityRead = true
                nextHousekeeping = CACurrentMediaTime()
                return false
            }
            // Hide immediately once confirmed. A fade would leave the cursor over a different app.
            reset(preserveTimeline: true)
            advanceTimeline(at: CACurrentMediaTime())
            if needsFrames { startClock() }
            return false
        }
        missedVisibilityRead = false
        activeWindowBounds = (info[kCGWindowBounds as String] as? NSDictionary)
            .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        activityScreenMappings = currentVisualCursorScreenMappings()
        if let panel, !activeSettings.floats {
            let level = NSWindow.Level(rawValue: layer)
            let layerChanged = panel.level != level
            if layerChanged { panel.level = level }
            if reorder || layerChanged { panel.order(.above, relativeTo: Int(activeTargetWindow.windowID)) }
        }
        updateWindowActivity(reorder: reorder)
        return true
    }

    /// A fresh glide must start inside the destination window on its current display.
    private func windowApproachFrame(target: CGPoint, screenFrame: CGRect?, window: CursorTargetWindow) -> CGRect? {
        let anchoredBounds = restingAnchor?.windowID == window.windowID ? lastAnchorFrame : nil
        let bounds = anchoredBounds ?? windowInfo(window.windowID)
            .flatMap { $0[kCGWindowBounds as String] as? NSDictionary }
            .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        guard let screenFrame, let bounds,
              let mapping = currentVisualCursorScreenMappings().first(where: { $0.appKitFrame == screenFrame }) else {
            return nil
        }
        let visible = bounds.intersection(mapping.screenStateFrame)
        guard !visible.isEmpty else { return nil }
        let frame = CGRect(x: screenFrame.minX + visible.minX - mapping.screenStateFrame.minX,
                           y: screenFrame.maxY - (visible.maxY - mapping.screenStateFrame.minY),
                           width: visible.width, height: visible.height)
        return frame.contains(target) ? frame : nil
    }

    private var canPresentOverlay: Bool {
        !NSScreen.screens.isEmpty
    }

    /// Status comes from the operation lifecycle. Resting cursors have no active-window
    /// bloom; a pending press/release says Waiting and a completed submission says Delivered.
    private func updateWindowActivity(reorder: Bool = false) {
        guard activeSettings.feedbackEnabled, panel?.isVisible == true, fadeTimer == nil,
              let target = activeTargetWindow,
              let bounds = (restingAnchor?.windowID == target.windowID ? lastAnchorFrame : nil) ?? activeWindowBounds,
              let frame = CursorWindowActivityGeometry.appKitFrame(for: bounds, mappings: activityScreenMappings) else {
            windowActivity.hide()
            return
        }
        let activity: CursorWindowActivity?
        if interactionIndicator?.isCompleted == true {
            activity = .delivered
        } else if deliveredDragPhase == .moved || deliveredDragPhase == .released {
            activity = .waiting
        } else if let feedback = interactionIndicator?.feedback {
            switch feedback {
            case .drag: activity = .dragging
            case .typing: activity = .typing
            case .scroll: activity = .scrolling
            }
        } else if glide != nil || pulse != nil {
            activity = .working
        } else { activity = nil }
        guard let activity else { windowActivity.hide(); return }
        if let number = windowActivity.show(frame: frame, target: target, activity: activity,
            tint: activeSettings.color ?? (activeSettings.automaticTint ? assignedTint : nil),
            labelEnabled: activeSettings.labelEnabled, reorder: reorder), !activeSettings.floats {
            panel?.order(.above, relativeTo: number)
        }
    }

    private func prepareWindowIfNeeded() {
        guard panel == nil else { return }
        // The panel covers the cursor's display and stays put; the cursor view moves inside it. Moving a
        // window is a synchronous window-server call that stalled frames by 30 to 240 ms under load (measured
        // 30 Nov 2026); moving a view is a layer change the render server applies on the next frame.
        let hostFrame = NSScreen.main?.frame ?? CGRect(origin: .zero, size: artwork.geometry.windowSize)
        let panel = CursorPanel(
            contentRect: hostFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .normal
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        let host = CursorHostView(frame: CGRect(origin: .zero, size: hostFrame.size))
        panel.contentView = host
        let view = SoftwareCursorView(frame: CGRect(origin: .zero, size: artwork.geometry.windowSize))
        host.addSubview(view)
        self.panel = panel
        cursorView = view
        updateNameTag()
        view.tint = glyphTint(for: activeSettings)
        view.prefersReducedMotion = activeSettings.reducedMotion
    }

    private func configureOrdering(relativeTo targetWindow: CursorTargetWindow?) -> Bool {
        guard let panel else { return false }
        let info = targetWindow.flatMap { windowInfo($0.windowID) }
        let effectiveTargetWindow = targetWindow.flatMap { target -> CursorTargetWindow? in
            guard let info,
                  info[kCGWindowIsOnscreen as String] as? Bool == true,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue else { return nil }
            return CursorTargetWindow(windowID: target.windowID, layer: layer)
        }
        // Avoid flashing a stale point on this Space when a known window was
        // minimized or moved away before the queued animation ran.
        if targetWindow != nil, effectiveTargetWindow == nil {
            reset(preserveTimeline: true)
            return false
        }
        missedVisibilityRead = false
        activeWindowBounds = (info?[kCGWindowBounds as String] as? NSDictionary)
            .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        activityScreenMappings = currentVisualCursorScreenMappings()
        targetAppName = (info?[kCGWindowOwnerName as String] as? String).map { String($0.prefix(15)) }
        updateNameTag()

        // OPEN_COMPUTER_USE_CURSOR_FLOAT=1: draw above every window, so the cursor is visible even when
        // the app it drives sits behind other windows (background control). Click-through either way.
        if activeSettings.floats {
            if panel.level != .floating { panel.level = .floating }
            if !panel.isVisible { panel.orderFrontRegardless() }
            activeTargetWindow = effectiveTargetWindow
            return true
        }

        let desiredLevel = NSWindow.Level(rawValue: effectiveTargetWindow?.layer ?? 0)
        if panel.level != desiredLevel { panel.level = desiredLevel }

        if shouldReorderCursorPanel(
            activeTargetWindow: activeTargetWindow,
            effectiveTargetWindow: effectiveTargetWindow,
            panelIsVisible: panel.isVisible,
            forceReorder: false
        ) {
            if let effectiveTargetWindow {
                panel.order(.above, relativeTo: Int(effectiveTargetWindow.windowID))
            } else if let behind = cursorBehindWindowID(
                windowList: CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [],
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            ) {
                // No window to point at: stay behind the user's frontmost app, never in front of the work they see.
                panel.order(.below, relativeTo: Int(behind))
            } else {
                panel.orderBack(nil)
            }
            activeTargetWindow = effectiveTargetWindow
        }
        return true
    }

    private func windowInfo(_ windowID: CGWindowID) -> [String: Any]? {
        guard windowID != 0,
              let windows = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]] else {
            return nil
        }
        return windows.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID }
    }

    /// Re-derive a target point that was computed from a snapshot taken before
    /// the window moved. Element frames are window-relative, so the anchored
    /// point follows the window instead of staying on the display it just left.
    private func liveTargetPoint(_ targetPoint: CGPoint, anchor: CursorRestingAnchor?) -> CGPoint {
        guard let anchor,
              let liveFrame = CursorWindowFrameTracker.liveFrame(for: anchor.windowID),
              let screenStatePoint = anchor.screenStatePoint(liveFrame: liveFrame)
        else {
            return targetPoint
        }
        return screenStatePointToAppKitGlobalPoint(
            fromScreenStatePoint: screenStatePoint,
            screenMappings: currentVisualCursorScreenMappings()
        )
    }

    private func adoptAnchor(_ anchor: CursorRestingAnchor?) {
        // Register this anchor's own window now, when its animation runs. Registering when the
        // action was queued let a later action in a batch swap the source before this one played.
        if let previous = restingAnchor, previous.windowID != anchor?.windowID {
            CursorWindowFrameTracker.forget(windowID: previous.windowID, owner: client)
        }
        if let anchor {
            CursorWindowFrameTracker.register(windowID: anchor.windowID, element: anchor.frameSource?.element, owner: client)
        }
        if restingAnchor != anchor {
            restingAnchor = anchor
            lastAnchorFrame = anchor?.windowBounds
        }
    }

    /// The anchored target re-derived from the window's live frame, when the window moved since the
    /// last look. Updates the remembered frame and resting tip; does not draw.
    private func movedAnchorTarget() -> CGPoint? {
        guard let anchor = restingAnchor,
              let liveFrame = CursorWindowFrameTracker.liveFrame(for: anchor.windowID),
              !framesNearlyEqual(liveFrame, lastAnchorFrame),
              let screenStatePoint = anchor.screenStatePoint(liveFrame: liveFrame)
        else {
            return nil
        }
        let constrainedTarget = clampTipPosition(
            screenStatePointToAppKitGlobalPoint(
                fromScreenStatePoint: screenStatePoint,
                screenMappings: currentVisualCursorScreenMappings()
            )
        )
        lastAnchorFrame = liveFrame
        restingTipPosition = constrainedTarget
        return constrainedTarget
    }

    /// The arrow's heading (AppKit) when drawn at `renderRotation`.
    private func forwardVector(renderRotation: CGFloat) -> CGVector {
        let angle = visualCursorAppKitForwardHeading(renderRotation: renderRotation)
        return CGVector(dx: cos(angle), dy: sin(angle))
    }

    /// The render rotation that points the arrow along an AppKit direction.
    private func renderRotation(along direction: CGVector) -> CGFloat {
        CursorPoseDynamics.normalize(-renderBaseHeading - atan2(direction.dy, direction.dx))
    }

    /// What the arrow's angle aims for during a glide: the planned path's tangent, or a scoot's tilt.
    private func targetAngle(for glide: CursorGlide, at now: CFTimeInterval) -> CGFloat {
        visualCursorGlideTargetAngle(glide, at: now, baseHeading: renderBaseHeading)
    }

    private func restingForwardVector() -> CGVector {
        let angle = visualCursorAppKitForwardHeading(renderRotation: 0)
        return CGVector(dx: cos(angle), dy: sin(angle))
    }

    // MARK: Debug output

    private func writeObservationSnapshot(tipPosition: CGPoint?, rotation: CGFloat?) {
        // Every frame: the path was captured with the request, no environment lookup here.
        guard let path = activeSettings.observationFilePath else { return }
        let snapshot = VisualCursorObservationSnapshot(
            phase: interactionIndicator?.phase ?? observationPhase,
            tipPosition: tipPosition,
            restingTipPosition: restingTipPosition,
            rotation: rotation,
            timestamp: CACurrentMediaTime()
        )
        CursorObservationWriter.shared.submit(snapshot, at: path)
    }

    /// OPEN_COMPUTER_USE_CURSOR_TRACE_FILE: one line per cursor event (move with its start and end,
    /// pulse, hide, reset), to check what the cursor did without watching the screen.
    private func trace(_ event: String) {
        guard let path = activeSettings.traceFilePath ?? VisualCursorSupport.settings.traceFilePath,
              let data = String(format: "%.3f pid=%d %@\n", CACurrentMediaTime(), ProcessInfo.processInfo.processIdentifier, event).data(using: .utf8)
        else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    // MARK: Geometry

    /// Keeps the tip on a display. Only the tip is clamped, to the display's full frame: keeping the whole
    /// 126 px panel inside the visible frame drew the cursor 40 to 70 px away from targets near an edge
    /// (traffic lights, sidebar toggles). The borderless panel may hang off-screen.
    private func clampTipPosition(_ tipPosition: CGPoint) -> CGPoint {
        guard let screen = screen(containing: tipPosition) ?? nearestScreen(to: tipPosition) else {
            return tipPosition
        }
        let frame = screen.frame.insetBy(dx: 1, dy: 1)
        return CGPoint(
            x: tipPosition.x.clamped(to: frame.minX...frame.maxX),
            y: tipPosition.y.clamped(to: frame.minY...frame.maxY)
        )
    }

    /// The display closest to a point that lies on none (a window partly off-screen, a gap between displays).
    private func nearestScreen(to point: CGPoint) -> NSScreen? {
        func distance(_ frame: CGRect) -> CGFloat {
            let dx = point.x - point.x.clamped(to: frame.minX...frame.maxX)
            let dy = point.y - point.y.clamped(to: frame.minY...frame.maxY)
            return hypot(dx, dy)
        }
        return NSScreen.screens.min { distance($0.frame) < distance($1.frame) } ?? NSScreen.main
    }

    /// Snapshot and live AX frames differ by sub-pixel rounding; that is not a move.
    private func framesNearlyEqual(_ a: CGRect, _ b: CGRect?) -> Bool {
        guard let b else { return false }
        return abs(a.minX - b.minX) < 1.5 && abs(a.minY - b.minY) < 1.5
            && abs(a.width - b.width) < 1.5 && abs(a.height - b.height) < 1.5
    }

    private func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
    }
}



/// Routes cursor work to the calling agent's own cursor (see `CursorStage`) and hands the desktop
/// cursor between Godspeed processes.
@MainActor
enum SoftwareCursorOverlay {
    private static var stages: [String: CursorStage] = [:]
    private static var nextAgentOrdinal = 1

    static func stage(for client: String) -> CursorStage {
        if let stage = stages[client] { return stage }
        // Hidden cursors of agents that went away are dropped before a new one is made.
        if stages.count >= 8 {
            for (name, stage) in stages where name != "main" && !stage.isVisible { stage.shutdown(); stages[name] = nil }
        }
        let ordinal = nextAgentOrdinal
        if client != "main" { nextAgentOrdinal += 1 }
        let stage = CursorStage(client: client, fallbackName: ordinal == 1 ? "Agent" : "Agent \(ordinal)")
        stages[client] = stage
        return stage
    }

    private static var current: CursorStage { stage(for: VisualCursorSupport.cursorClient) }

    /// Creates the first cursor ahead of use (see `CursorStage.prewarm`). Safe to call when the cursor is off.
    static func prewarm() {
        guard VisualCursorSupport.isEnabled, !NSScreen.screens.isEmpty else { return }
        stage(for: "main").prewarm()
    }

    /// True while any agent's cursor has queued or playing work.
    static var isBusy: Bool { stages.values.contains { $0.isBusy } }

    static func moveCursor(to targetPoint: CGPoint, in targetWindow: CursorTargetWindow?, anchor: CursorRestingAnchor? = nil) {
        current.moveCursor(to: targetPoint, in: targetWindow, anchor: anchor)
    }

    static func pulseClick(
        at targetPoint: CGPoint, clickCount: Int, mouseButton: MouseButtonKind,
        in targetWindow: CursorTargetWindow?, anchor: CursorRestingAnchor? = nil
    ) {
        current.pulseClick(at: targetPoint, clickCount: clickCount, mouseButton: mouseButton, in: targetWindow, anchor: anchor)
    }

    static func settle(at targetPoint: CGPoint, in targetWindow: CursorTargetWindow?, anchor: CursorRestingAnchor? = nil) {
        current.settle(at: targetPoint, in: targetWindow, anchor: anchor)
    }

    static func beginFeedback(
        _ feedback: CursorInteractionFeedback, at targetPoint: CGPoint? = nil,
        in targetWindow: CursorTargetWindow? = nil, anchor: CursorRestingAnchor? = nil
    ) {
        current.beginFeedback(feedback, at: targetPoint, in: targetWindow, anchor: anchor)
    }

    static func endFeedback(
        _ feedback: CursorInteractionFeedback, at targetPoint: CGPoint? = nil,
        in targetWindow: CursorTargetWindow? = nil, anchor: CursorRestingAnchor? = nil
    ) {
        current.endFeedback(feedback, at: targetPoint, in: targetWindow, anchor: anchor)
    }

    static func cancelFeedback(_ feedback: CursorInteractionFeedback) {
        current.cancelFeedback(feedback)
    }

    /// The real cursor view drawn once with the given state, for the visual contact sheet test.
    static func snapshotForTesting(
        name: String?, status: CursorStatusFrame?, ripple: CursorClickRipple? = nil,
        indicator: CursorInteractionIndicator? = nil, press: CGFloat = 0, agentNumber: Int? = nil, scale: CGFloat = 2
    ) -> NSBitmapImageRep? {
        let view = SoftwareCursorView(frame: CGRect(origin: .zero, size: SoftwareCursorPanelMetrics.size))
        view.agentNumber = agentNumber
        view.agentName = name
        view.status = status
        view.ripple = ripple
        view.indicator = indicator
        view.clickProgress = press
        view.prefersReducedMotion = true
        view.indicator = indicator
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// This agent's number while more than one agent's cursor is on screen, else nil.
    static func agentNumber(for stage: CursorStage) -> Int? {
        let visible = stages.values.filter { $0.isVisible || $0 === stage }.sorted { $0.order < $1.order }
        guard visible.count > 1, let index = visible.firstIndex(where: { $0 === stage }) else { return nil }
        return index + 1
    }

    static func callStarted() { current.callStarted() }
    static func callEnded(outcome: CursorStatus?) { current.callEnded(outcome: outcome) }
    static func showHover() { current.showHover() }
    static func showKey(_ key: String) { current.showKey(key) }
    static func showLabel(_ label: String) { current.showLabel(label) }
    static var statusForTesting: CursorStatus? { current.statusForTesting }
    static var clickRingProgressForTesting: CGFloat? { current.clickRingProgressForTesting }

    static func presentDeliveredDrag(_ frame: CursorDeliveredDragFrame) {
        current.presentDeliveredDrag(frame)
    }

    static func scheduleHide(after delay: TimeInterval) { current.scheduleHide(after: delay) }

    /// Called with every frame a cursor draws (time, pose, click press). Tests only: records real overlay motion.
    static var frameObserverForTesting: ((CFTimeInterval, CursorVisualRenderState, CGFloat) -> Void)?
    /// Main-thread seconds spent in one frame-clock tick, and in one cursor view draw (live motion test).
    static var tickCostObserverForTesting: ((CFTimeInterval) -> Void)?
    static var drawCostObserverForTesting: ((CFTimeInterval) -> Void)?

    static var hideTimer: Timer? { current.hideTimer }
    static var overlayPanelForTesting: NSWindow? { current.overlayPanelForTesting }
    /// Where the current agent's arrow tip is drawn (AppKit global points), and the arrow's opacity.
    static var drawnTipForTesting: CGPoint? { current.drawnTipForTesting }
    static var overlayAlphaForTesting: CGFloat { current.overlayAlphaForTesting }
    static var activityPanelForTesting: NSWindow? { current.activityPanelForTesting }
    static var currentAgentNameForTesting: String? { current.currentAgentName }

    static func waitUntilIdleForTesting(timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while isBusy, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(1 / 120))
        }
    }

    nonisolated static func flushObservationsForTesting() { CursorObservationWriter.shared.flushForTesting() }

    /// Every cursor, now.
    static func reset() {
        VisualCursorSupport.discardQueuedAnimations()
        for stage in stages.values { stage.reset() }
    }

    /// End of a turn: every cursor fades out once its queued work has played.
    static func resetWhenIdle() {
        if VisualCursorSupport.isDraining {
            VisualCursorSupport.deferredReset = true
            return
        }
        for stage in stages.values { stage.resetWhenIdle() }
    }

    static func nameForCursor(client: String, preferred: String) -> String {
        let taken = Set(stages.values.compactMap { stage -> String? in
            guard stage.client != client else { return nil }
            return stage.currentAgentName?.lowercased()
        })
        return availableCursorAgentName(preferred, taken: taken)
    }

    static func tintForCursor(client: String) -> CursorColor? {
        let palette = ["#F55B79", "#6DABFF", "#AD85F0", "#45CFB2", "#FFAA67", "#F08CD4", "#A5C875", "#7ECDDB"]
            .compactMap { CursorColor(hex: $0) }
        let occupied = stages.values.filter { $0.client != client }.compactMap(\.assignedTint)
        if let free = palette.first(where: { !occupied.contains($0) }) { return free }
        return palette[client.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }]
    }

    // MARK: Cross-process ownership

    private static let claimNotification: Notification.Name = {
        // Isolation is useful for smoke fixtures; normal sessions share one name.
        let namespace = ProcessInfo.processInfo.environment["OPEN_COMPUTER_USE_CURSOR_NAMESPACE"] ?? ""
        return Notification.Name("com.michael.ocufast.cursor.claim" + (namespace.isEmpty ? "" : "." + namespace))
    }()
    private static var claimObserver: NSObjectProtocol?
    private static var latestClaimTime: CFTimeInterval = 0
    static var latestClaimPID: Int32 = 0

    /// Hand the desktop cursors to the latest active Godspeed process. Agents inside one app agent each keep their
    /// own cursor; a separate process (a direct CLI or a second app agent) takes over and this one's cursors go.
    static func claimDesktopCursor() {
        if claimObserver == nil {
            claimObserver = DistributedNotificationCenter.default().addObserver(
                forName: claimNotification, object: nil, queue: .main
            ) { notification in
                guard let time = notification.userInfo?["time"] as? Double,
                      let pid = notification.userInfo?["pid"] as? Int32 else { return }
                MainActor.assumeIsolated {
                    guard pid != ProcessInfo.processInfo.processIdentifier else { return }
                    guard time > latestClaimTime || (time == latestClaimTime && pid > latestClaimPID) else { return }
                    latestClaimTime = time
                    latestClaimPID = pid
                    reset()
                }
            }
        }
        let time = CACurrentMediaTime()
        let pid = ProcessInfo.processInfo.processIdentifier
        latestClaimTime = time
        latestClaimPID = pid
        DistributedNotificationCenter.default().postNotificationName(
            claimNotification, object: nil, userInfo: ["time": time, "pid": pid], deliverImmediately: true
        )
    }

    static func ownsCursor() -> Bool {
        if latestClaimPID == 0 { claimDesktopCursor() }
        return latestClaimPID == ProcessInfo.processInfo.processIdentifier
    }
}

/// The topmost on-screen normal-layer window of the frontmost app, from a window list in front-to-back order.
/// The cursor is ordered just below it when it has no target window of its own.
func cursorBehindWindowID(windowList: [[String: Any]], frontmostPID: pid_t) -> CGWindowID? {
    guard frontmostPID > 0 else { return nil }
    for window in windowList {
        guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == frontmostPID,
              (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let number = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              number != 0
        else {
            continue
        }
        return CGWindowID(number)
    }
    return nil
}

func shouldReorderCursorPanel(
    activeTargetWindow: CursorTargetWindow?,
    effectiveTargetWindow: CursorTargetWindow?,
    panelIsVisible: Bool,
    forceReorder: Bool
) -> Bool {
    forceReorder || activeTargetWindow != effectiveTargetWindow || panelIsVisible == false
}

/// Test runs draw real overlay windows. Under XCTest they are kept fully transparent so a test run never
/// draws cursors over the user's work; `OPEN_COMPUTER_USE_SHOW_TEST_OVERLAYS=1` shows them for debugging.
enum OverlayTestVisibility {
    static let hidden: Bool = {
        let environment = ProcessInfo.processInfo.environment
        guard environment["OPEN_COMPUTER_USE_SHOW_TEST_OVERLAYS"] != "1" else { return false }
        return NSClassFromString("XCTestCase") != nil || environment["XCTestConfigurationFilePath"] != nil
    }()
}

private final class CursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// Under XCTest the overlay works as usual but is never seen (see OverlayTestVisibility).
    private var requestedAlpha: CGFloat = 1
    override var alphaValue: CGFloat {
        get { OverlayTestVisibility.hidden ? requestedAlpha : super.alphaValue }
        set {
            requestedAlpha = newValue
            super.alphaValue = OverlayTestVisibility.hidden ? 0 : newValue
        }
    }
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        if OverlayTestVisibility.hidden { super.alphaValue = 0 }
    }
}

/// The panel's transparent content: holds the cursor view, draws nothing and never takes a click.
private final class CursorHostView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SoftwareCursorView: NSView {
    var rotation: CGFloat = 0
    var cursorBodyOffset: CGVector = CGVector(dx: 0, dy: 0)
    var fogOffset: CGVector = CGVector(dx: 0, dy: 0)
    var fogOpacity: CGFloat = 0.12
    var fogScale: CGFloat = 1
    var clickProgress: CGFloat = 0
    var ripple: CursorClickRipple?
    var indicator: CursorInteractionIndicator? {
        didSet {
            if (oldValue?.feedback == .typing) != (indicator?.feedback == .typing) { updateTypingBlend() }
        }
    }
    private var typingBlend: CGFloat = 0
    private var typingTimer: Timer?
    var prefersReducedMotion = false {
        didSet { if oldValue != prefersReducedMotion { updateTypingBlend() } }
    }

    private func updateTypingBlend() {
        typingTimer?.invalidate()
        typingTimer = nil
        let target: CGFloat = indicator?.feedback == .typing ? 1 : 0
        guard !prefersReducedMotion, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            typingBlend = target
            needsDisplay = true
            return
        }
        let start = typingBlend
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                // PURE's pointer morphs into the I-beam a little slower, so the change of shape reads.
                let span = SoftwareCursorGlyphRenderer.style == .pure ? 0.22 : 0.115
                let t = CGFloat(min(1, (CACurrentMediaTime() - began) / span))
                self.typingBlend = start + (target - start) * t * t * (3 - 2 * t)
                self.needsDisplay = true
                if t == 1 {
                    self.typingTimer?.invalidate()
                    self.typingTimer = nil
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        typingTimer = timer
    }
    var lensEnabled = false
    var status: CursorStatusFrame?
    var agentNumber: Int?
    var labelViewport: CGRect?
    var agentName: String? {
        didSet {
            guard agentName != oldValue else { return }
            label = agentName.map(Self.agentLabel)
            labelWidth = ceil(label?.size().width ?? 0) + 14
            needsDisplay = true
        }
    }
    private var label: NSAttributedString?
    private var labelWidth: CGFloat = 0
    /// This cursor's colour; the glyph renderer's tint is shared, so it is set per draw.
    var tint: CursorColor? {
        didSet { if tint != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool {
        false
    }

    override func draw(_ dirtyRect: NSRect) {
        let drawStart = CACurrentMediaTime()
        defer { MainActor.assumeIsolated { SoftwareCursorOverlay.drawCostObserverForTesting?(CACurrentMediaTime() - drawStart) } }
        super.draw(dirtyRect)

        NSColor.clear.setFill()
        dirtyRect.fill()

        guard let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        // The lens: a recent picture of the screen under this window, refreshed while the cursor is shown.
        SoftwareCursorGlyphRenderer.backdrop = nil
        let glyphRect = SoftwareCursorPanelMetrics.glyphRect
        if let window, window.isVisible, SoftwareCursorGlyphRenderer.usesBackdrop(lensEnabled: lensEnabled) {
            // Only the glyph part of the window is captured; the side room for the name tag never is.
            let frame = window.convertToScreen(convert(glyphRect, to: nil))
            SoftwareCursorGlyphRenderer.backdrop = CursorBackdrop.shared.current(for: frame).map {
                ($0.image, $0.rect.offsetBy(dx: glyphRect.minX, dy: glyphRect.minY))
            }
            CursorBackdrop.shared.refreshIfNeeded(windowFrame: frame, windowNumber: window.windowNumber) { [weak self] in
                DispatchQueue.main.async { self?.needsDisplay = true }
                // Look again a little later, so text that appears under a resting cursor shows through correctly.
                DispatchQueue.main.asyncAfter(deadline: .now() + CursorBackdrop.maxAge * 0.8) {
                    if self?.window?.isVisible == true { self?.needsDisplay = true }
                }
            }
        }

        SoftwareCursorGlyphRenderer.tint = tint
        SoftwareCursorGlyphRenderer.draw(
            in: glyphRect,
            context: context,
            state: SoftwareCursorGlyphRenderState(
                rotation: rotation,
                cursorBodyOffset: cursorBodyOffset,
                fogOffset: fogOffset,
                fogOpacity: fogOpacity,
                fogScale: fogScale,
                clickProgress: clickProgress
            ),
            ripple: ripple,
            indicator: indicator,
            typingBlend: typingBlend,
            status: status,
            // With the name showing, the number on the arrow would say the same thing twice.
            agentNumber: label == nil ? agentNumber : nil
        )
        drawAgentLabel(context: context)
    }

    private static func agentLabel(_ name: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: name, attributes: [
            .font: SoftwareCursorGlyphRenderer.style == .pure ? NSFont.systemFont(ofSize: 11, weight: .semibold) : NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: style,
        ])
    }

    /// The agent's name beside the arrow. For PURE's pointer (30 Nov 2026: "we still need the agent name") it is a
    /// small black pill in Flow's look: near-black, a hairline lit from the top, white text.
    private func drawAgentLabel(context: CGContext) {
        guard let label else { return }
        let pure = SoftwareCursorGlyphRenderer.style == .pure
        let padding: CGFloat = pure ? 9 : 7
        let height: CGFloat = pure ? PureCursorLook.tagHeight : 19
        let available = labelViewport ?? bounds.insetBy(dx: 4, dy: 0)
        let width = min(labelWidth + (pure ? 4 : 0), available.width)
        guard width > padding * 2 else { return }
        let frame = visualCursorNameTagFrame(width: width, height: height, available: available)
        let radius = pure ? PureCursorLook.tagRadius : 5
        let background = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        if pure {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.set()
        }
        NSColor(white: pure ? 0.04 : 0.085, alpha: pure ? 0.94 : 0.93).setFill()
        background.fill()
        NSGraphicsContext.restoreGraphicsState()
        if pure {
            // Lit from the top, like the Flow pill's rim.
            let rim = NSGradient(colors: [NSColor(white: 1, alpha: 0.5), NSColor(white: 1, alpha: 0.12), NSColor(white: 1, alpha: 0.12)],
                                 atLocations: [0, 0.45, 1], colorSpace: .sRGB)
            let inner = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
            NSGraphicsContext.saveGraphicsState()
            inner.lineWidth = 1
            let outline = inner.copy() as! NSBezierPath
            outline.lineWidth = 1
            // Stroke with the gradient by clipping to the stroked outline.
            if let cg = NSGraphicsContext.current?.cgContext {
                cg.addPath(outline.cgPath)
                cg.setLineWidth(1)
                cg.replacePathWithStrokedPath()
                cg.clip()
                rim?.draw(in: frame, angle: -90)
            }
            NSGraphicsContext.restoreGraphicsState()
        } else {
            NSColor(white: 1, alpha: 0.24).setStroke()
            background.lineWidth = 1
            background.stroke()
        }
        label.draw(in: frame.insetBy(dx: padding, dy: pure ? 3 : 2))
    }
}

extension CursorColor {
    /// "#RRGGBB", as the cursor palette spells it.
    var hexString: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }
}
