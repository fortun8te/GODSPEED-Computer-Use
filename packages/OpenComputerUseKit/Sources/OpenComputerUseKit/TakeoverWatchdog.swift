import AppKit
import CoreGraphics
import Foundation

/// Why a physical input lease was broken. The driver normally works beside a person who keeps typing, so this
/// is only asked while a route holds the real pointer or keyboard focus.
enum TakeoverReason: String {
    case pointer, key, doubleEscape
}

/// Pure decision core: whether an input event means "the person has taken over". Value type with injected
/// event times, so every rule is testable without a tap.
struct TakeoverDetector {
    enum Mode: Sendable {
        /// The driver is moving the real pointer or has borrowed focus: any hardware input is a takeover.
        case pointer
        /// The person is expected to keep typing: only a deliberate double Escape counts.
        case escapeOnly
    }

    enum Event: Sendable {
        case pointerMoved(location: CGPoint, time: TimeInterval, sourcePID: Int64)
        case keyDown(keyCode: Int64, time: TimeInterval, sourcePID: Int64, isRepeat: Bool)
    }

    static let escapeKeyCode: Int64 = 53

    let mode: Mode
    var pointerThreshold: CGFloat
    var escapeWindow: TimeInterval
    /// Events posted by these processes are the driver's own synthetic input. Hardware carries pid 0.
    var ownPIDs: Set<Int64>

    private var anchor: CGPoint?
    private var lastEscape: TimeInterval?
    private var latched = false

    init(mode: Mode, ownPIDs: Set<Int64> = [], pointerThreshold: CGFloat = 6, escapeWindow: TimeInterval = 1.0) {
        self.mode = mode
        self.ownPIDs = ownPIDs
        self.pointerThreshold = pointerThreshold
        self.escapeWindow = escapeWindow
    }

    /// The driver reports where it just put the pointer, so its own motion is never mistaken for the person.
    mutating func noteDriverPointer(_ location: CGPoint) { anchor = location }

    mutating func reset() {
        anchor = nil
        lastEscape = nil
        latched = false
    }

    mutating func handle(_ event: Event) -> TakeoverReason? {
        guard !latched, let reason = evaluate(event) else { return nil }
        latched = true
        return reason
    }

    private mutating func evaluate(_ event: Event) -> TakeoverReason? {
        switch event {
        case let .pointerMoved(location, _, sourcePID):
            guard mode == .pointer, !ownPIDs.contains(sourcePID) else { return nil }
            // Measured from a fixed anchor, not event to event, so a slow creep still adds up.
            guard let anchor else {
                self.anchor = location
                return nil
            }
            return hypot(location.x - anchor.x, location.y - anchor.y) > pointerThreshold ? .pointer : nil
        case let .keyDown(keyCode, time, sourcePID, isRepeat):
            // A held key (already down before the lease) is not a fresh decision to take over.
            guard !isRepeat, !ownPIDs.contains(sourcePID) else { return nil }
            if mode == .pointer { return .key }
            guard keyCode == Self.escapeKeyCode else { return nil }
            if let lastEscape, time - lastEscape < escapeWindow { return .doubleEscape }
            lastEscape = time
            return nil
        }
    }
}

/// Where hardware input comes from, so leases are tested with a fake and never a real tap.
protocol PhysicalInputSource: AnyObject {
    /// False when input cannot be observed (for example no permission). Must never prompt.
    func start(_ handler: @escaping @Sendable (TakeoverDetector.Event) -> Void) -> Bool
    func stop()
}

/// On unless switched off. It only watches while Godspeed itself holds the real pointer or keyboard focus, and it
/// does nothing without the Input Monitoring permission.
enum TakeoverWatchdog {
    static let environmentKey = "OPEN_COMPUTER_USE_TAKEOVER_WATCHDOG"

    static func isEnabled(environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }
}

/// Reference-counted hold on the real pointer or keyboard. The input source runs only while at least one
/// lease is open; outside a lease nothing is installed and nothing is watched.
final class PhysicalInputLease: @unchecked Sendable {
    struct Token: Hashable, Sendable {
        fileprivate let id: UInt64
    }

    static let shared = PhysicalInputLease(source: EventTapInputSource(), ownPIDs: [Int64(getpid())])

    private struct Lease {
        var detector: TakeoverDetector
        let started: TimeInterval
        let onTakeover: @Sendable (TakeoverReason) -> Void
    }

    private let source: PhysicalInputSource
    private let ownPIDs: Set<Int64>
    private let clock: @Sendable () -> TimeInterval
    /// Guards the lease table only. Never held across `source` calls or callbacks.
    private let lock = NSLock()
    /// Serializes start and stop, so a lease ending on one thread cannot stop the source another just needed.
    /// Separate from `lock` so starting or stopping a tap never delays event handling.
    private let lifecycle = NSLock()
    private var leases: [UInt64: Lease] = [:]
    private var nextID: UInt64 = 0
    private var running = false
    private var armed = false

    init(source: PhysicalInputSource, ownPIDs: Set<Int64>,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.source = source
        self.ownPIDs = ownPIDs
        self.clock = clock
    }

    /// Whether open leases are really being watched. False with no lease, or when the source could not start.
    var isArmed: Bool { lock.withLock { armed } }

    /// Nil when the watchdog is disabled. An unarmed source still yields a token that does nothing.
    /// `onTakeover` runs at most once, on the source's thread.
    func begin(mode: TakeoverDetector.Mode, enabled: Bool,
               onTakeover: @escaping @Sendable (TakeoverReason) -> Void) -> Token? {
        guard enabled else { return nil }
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let token: Token = lock.withLock {
            nextID += 1
            leases[nextID] = Lease(detector: TakeoverDetector(mode: mode, ownPIDs: ownPIDs),
                                   started: clock(), onTakeover: onTakeover)
            return Token(id: nextID)
        }
        if !running {
            // A failed start is retried by the next lease: permission can be granted while we run.
            let started = source.start { [weak self] event in self?.receive(event) }
            running = started
            lock.withLock { armed = started }
        }
        return token
    }

    func end(_ token: Token) {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let idle: Bool = lock.withLock {
            guard leases.removeValue(forKey: token.id) != nil else { return false }
            guard leases.isEmpty else { return false }
            armed = false
            return true
        }
        guard idle, running else { return }
        running = false
        source.stop()
    }

    func noteDriverPointer(_ location: CGPoint) {
        lock.withLock {
            for id in Array(leases.keys) where leases[id]?.detector.mode == .pointer {
                leases[id]?.detector.noteDriverPointer(location)
            }
        }
    }

    private func receive(_ event: TakeoverDetector.Event) {
        let time: TimeInterval
        switch event {
        case let .pointerMoved(_, at, _), let .keyDown(_, at, _, _): time = at
        }
        let fired: [(UInt64, TakeoverReason, @Sendable (TakeoverReason) -> Void)] = lock.withLock {
            var fired: [(UInt64, TakeoverReason, @Sendable (TakeoverReason) -> Void)] = []
            for id in Array(leases.keys) {
                // An event stamped before the lease began is not a takeover of it.
                guard var lease = leases[id], time >= lease.started else { continue }
                let reason = lease.detector.handle(event)
                leases[id] = lease
                if let reason { fired.append((id, reason, lease.onTakeover)) }
            }
            return fired
        }
        for (_, reason, callback) in fired.sorted(by: { $0.0 < $1.0 }) { callback(reason) }
    }
}

private let takeoverTapCallback: CGEventTapCallBack = { _, type, event, refcon in
    if let refcon {
        Unmanaged<EventTapInputSource>.fromOpaque(refcon).takeUnretainedValue().tapEvent(type, event)
    }
    // Listen-only: the event is passed on unchanged.
    return Unmanaged.passUnretained(event)
}

/// The live source: a listen-only session tap on its own thread, so a busy driver thread cannot delay the
/// stop. `start` and `stop` are serialized by `PhysicalInputLease`.
final class EventTapInputSource: PhysicalInputSource, @unchecked Sendable {
    /// One tap's worth of state. The thread owns the run loop; `ready` publishes it to `stop`.
    private final class Host: @unchecked Sendable {
        let tap: CFMachPort
        let source: CFRunLoopSource
        let ready = DispatchSemaphore(value: 0)
        var loop: CFRunLoop?

        init(tap: CFMachPort, source: CFRunLoopSource) {
            self.tap = tap
            self.source = source
        }

        func run() {
            let current = CFRunLoopGetCurrent()
            CFRunLoopAddSource(current, source, .defaultMode)
            loop = current
            // Signalled from inside the loop, so a stop right after start cannot be lost.
            CFRunLoopPerformBlock(current, CFRunLoopMode.defaultMode.rawValue) { [ready] in ready.signal() }
            CFRunLoopRun()
        }
    }

    private let lock = NSLock()
    private var handler: (@Sendable (TakeoverDetector.Event) -> Void)?
    private var tap: CFMachPort?
    private var host: Host?

    func start(_ handler: @escaping @Sendable (TakeoverDetector.Event) -> Void) -> Bool {
        stop()
        // Creating a tap without the permission can raise the system prompt, so ask quietly first.
        guard CGPreflightListenEventAccess() else { return false }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: takeoverTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        lock.withLock {
            self.handler = handler
            self.tap = tap
        }
        let host = Host(tap: tap, source: runLoopSource)
        self.host = host
        // The thread retains this object, so the tap's unretained pointer to it outlives every callback.
        let thread = Thread { [self] in withExtendedLifetime(self) { host.run() } }
        thread.name = "TakeoverWatchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
        host.ready.wait()
        return true
    }

    func stop() {
        lock.withLock {
            handler = nil
            tap = nil
        }
        guard let host else { return }
        self.host = nil
        CGEvent.tapEnable(tap: host.tap, enable: false)
        CFMachPortInvalidate(host.tap)
        // No join: a callback in flight may be waiting for the lease's lifecycle lock, which our caller holds.
        if let loop = host.loop { CFRunLoopStop(loop) }
    }

    /// Runs on the tap thread.
    fileprivate func tapEvent(_ type: CGEventType, _ event: CGEvent) {
        let (handler, tap) = lock.withLock { (self.handler, self.tap) }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // A disabled tap would leave a lease silently unwatched.
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard let handler else { return }
        let time = ProcessInfo.processInfo.systemUptime
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            handler(.pointerMoved(location: event.location, time: time, sourcePID: pid))
        case .keyDown:
            handler(.keyDown(keyCode: event.getIntegerValueField(.keyboardEventKeycode), time: time, sourcePID: pid,
                             isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0))
        default:
            break
        }
    }
}
