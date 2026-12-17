import Foundation

/// Numeric measurements scoped to one synchronous MCP request, including nested batch steps.
final class ToolTelemetry: @unchecked Sendable {
    @TaskLocal static var current: ToolTelemetry?
    private let lock = NSLock()
    private var counters: [String: Double] = [:]
    private var timeoutOriginValue: TimeoutOrigin?
    private var handoffCategoryValue: HandoffCategory?
    private let clock: () -> TimeInterval
    private let startedAt: TimeInterval

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
        startedAt = clock()
    }

    func add(_ key: String, _ value: Double = 1) {
        guard value.isFinite, value >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        counters[key, default: 0] += value
    }

    /// Where a call spent time it did not spend acting. Wall time, summed across nested steps.
    enum Stage: String {
        /// Waiting for a window or page to settle, or for a wait condition.
        case settle = "settle_ms"
        /// Reading state back to confirm a postcondition.
        case verify = "verify_ms"
    }

    /// The budget that ran out. Closed set, shared with the evidence index.
    enum TimeoutOrigin: String {
        case queue, model, action, settle, verify, host
    }

    static func measure<T>(_ stage: Stage, _ body: () throws -> T) rethrows -> T {
        guard let telemetry = current else { return try body() }
        let started = telemetry.clock()
        defer { telemetry.add(stage.rawValue, (telemetry.clock() - started) * 1_000) }
        return try body()
    }

    /// The first origin wins: later timeouts in the same call are usually consequences of it.
    func noteTimeout(_ origin: TimeoutOrigin) {
        lock.withLock { if timeoutOriginValue == nil { timeoutOriginValue = origin } }
    }

    func noteHandoff(_ category: HandoffCategory) {
        lock.withLock { handoffCategoryValue = category }
    }

    var timeoutOrigin: TimeoutOrigin? { lock.withLock { timeoutOriginValue } }
    var handoffCategory: HandoffCategory? { lock.withLock { handoffCategoryValue } }

    /// Per-stage milliseconds for one call. A stage that did not happen is absent, not zero.
    /// The load time comes from the helper's own report; inference is the rest of its wall time.
    func stages(admissionMs: Double?) -> [String: Double] {
        let values = snapshot()
        var stages: [String: Double] = [:]
        func set(_ key: String, _ value: Double?) {
            guard let value, value.isFinite, value >= 0 else { return }
            stages[key] = (value * 10).rounded() / 10
        }
        set("queue_ms", admissionMs)
        if let wall = values["helper_wall_ms"] {
            let load = min(values["helper_load_ms"] ?? 0, wall)
            if load > 0 { set("model_load_ms", load) }
            set("infer_ms", wall - load)
        }
        set("settle_ms", values[Stage.settle.rawValue])
        set("verify_ms", values[Stage.verify.rawValue])
        return stages
    }

    func recordHelper(_ route: String, startedAt: TimeInterval, image: Bool, reply: [String: Any]?) {
        add("\(route)_requests")
        let wallMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        add("helper_wall_ms", wallMs)
        add("\(route)_wall_ms", wallMs)
        if image { add("helper_image_requests") }
        if reply == nil {
            add("helper_no_response")
            // No answer inside the helper budget while the request was still wanted.
            if !RequestCancellation.requested { noteTimeout(.model) }
        }
        if let load = (reply?["load_ms"] as? NSNumber)?.doubleValue, load.isFinite, load > 0 { add("helper_load_ms", load) }
        if reply?[HelperHTTP.busyResponseKey] as? Bool == true { add("helper_busy_responses") }
        if let ms = reply?["ms"] as? Double, ms.isFinite, ms >= 0 {
            add("helper_inference_ms", ms)
            add("\(route)_inference_ms", ms)
            add("helper_inference_samples")
        }
    }

    /// The content-free part of a call that the trajectory row and the reply share.
    struct Summary {
        let stages: [String: Double]
        let timeoutOrigin: String?
        let handoffCategory: String?
    }

    func summary(admissionMs: Double?) -> Summary {
        Summary(stages: stages(admissionMs: admissionMs), timeoutOrigin: timeoutOrigin?.rawValue,
                handoffCategory: handoffCategory?.rawValue)
    }

    func snapshot() -> [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        return counters
    }

    func reply(_ result: ToolCallResult) -> [String: Any] {
        reply(result, floorMs: nil, admissionMs: nil)
    }

    /// Same reply, for callers whose own start (for example before admission) precedes this
    /// telemetry's creation. The monotonic measurement stays the floor if the wall clock moved back.
    func reply(_ result: ToolCallResult, startedAt callerStart: Date, admissionMs: Double? = nil) -> [String: Any] {
        reply(result, floorMs: Date().timeIntervalSince(callerStart) * 1_000, admissionMs: admissionMs)
    }

    private func reply(_ result: ToolCallResult, floorMs: Double?, admissionMs: Double?) -> [String: Any] {
        // Elapsed execution must survive a system-clock adjustment. Finalize before the
        // trajectory is written so a measured zero-helper call is distinguishable from
        // legacy rows that did not collect telemetry.
        var elapsed = (clock() - startedAt) * 1_000
        if let floorMs, floorMs.isFinite, floorMs > elapsed { elapsed = floorMs }
        lock.lock()
        if elapsed.isFinite { counters["wall_ms"] = max(0, elapsed) }
        let measurements = counters
        lock.unlock()
        var reply = result.asDictionary
        var metadata = reply["_meta"] as? [String: Any] ?? [:]
        metadata["godspeed/telemetry"] = measurements
        let stages = stages(admissionMs: admissionMs)
        if !stages.isEmpty { metadata["godspeed/stages"] = stages }
        metadata["godspeed/timeout_origin"] = timeoutOrigin?.rawValue
        metadata["godspeed/handoff_category"] = handoffCategory?.rawValue
        reply["_meta"] = metadata
        return reply
    }
}
