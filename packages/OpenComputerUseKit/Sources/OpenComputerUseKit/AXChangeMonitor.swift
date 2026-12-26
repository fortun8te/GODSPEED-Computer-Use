import ApplicationServices
import Foundation

/// Reacts to accessibility notifications from the apps Godspeed acts on. A poll
/// may wake on a change instead of sleeping its full interval, and a batch effect
/// check may reuse its last read. A silent app keeps today's polling: the caps and
/// read cadence stay the same, and only a sleep can end early.
final class AXChangeMonitor: @unchecked Sendable {
    /// Handle for one app's observer. Cancelling removes it.
    protocol Subscription: AnyObject {
        func cancel()
    }

    /// Where notifications come from. The real source wraps AXObserver; tests use a fake.
    protocol NotificationSource: AnyObject {
        func subscribe(pid: pid_t, names: [String], handler: @escaping (String) -> Void) -> Subscription?
    }

    /// `unknown` until a notification arrives; `silent` after an action produced none within the grace window.
    enum Support: Equatable {
        case unknown
        case notifying
        case silent
    }

    /// Only an effect check may reuse a quiet read. A done_when proof always reads the app.
    enum Purpose: Equatable {
        case effectCheck
        case doneProof
    }

    struct Snapshot: Equatable {
        let generation: UInt64
        let dirtySince: UInt64?
        let reason: String?
        let support: Support
        let notifications: Int
    }

    static let watchedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification, kAXValueChangedNotification,
        kAXUIElementDestroyedNotification, kAXWindowCreatedNotification,
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXTitleChangedNotification, kAXMenuOpenedNotification, kAXSheetCreatedNotification,
    ]
    /// What the real source reports for a created window that is not a dialog or document window
    /// (a tooltip, completion list or popover). It still marks the app dirty, but it is not a new surface.
    static let minorWindowCreated = "GodspeedMinorWindowCreated"
    /// Created-window subroles that can take keyboard input away from the window a batch was typing into.
    static let surfaceSubroles: Set<String> = [kAXDialogSubrole, kAXSystemDialogSubrole, kAXStandardWindowSubrole]

    /// Whether a notification means a sheet, dialog or new document window appeared.
    static func opensSurface(_ name: String) -> Bool {
        name == kAXSheetCreatedNotification || name == kAXWindowCreatedNotification
    }

    /// An action should be followed by a notification within this long, or the app counts as silent.
    static let actionGraceSeconds: TimeInterval = 2
    /// An app with no tracking activity for this long loses its observer.
    static let idleSeconds: TimeInterval = 60

    static let shared = AXChangeMonitor(source: AXObserverSource(), now: TimingLog.now)

    private struct App {
        let identity = UUID()
        var subscription: Subscription?
        var attempted = false
        var lastActivity: TimeInterval
        /// Bumped by notifications and possible action delivery.
        var generation: UInt64
        var lastNotificationGeneration: UInt64?
        /// Bumped only when a sheet, dialog or document window appears.
        var surfaceGeneration: UInt64 = 0
        /// Generation of the first notification since the last clean read, if any.
        var dirtySince: UInt64?
        var reason: String?
        var notifications = 0
        var wakes = 0
        var support: Support = .unknown
        var pendingActionAt: TimeInterval?
        var readGeneration: UInt64?
        var readComplete = false
    }

    /// Guards `apps` and wakes waiters when a generation moves.
    private let lock = NSCondition()
    private var apps: [pid_t: App] = [:]
    // Tokens are never reused when a PID is swept and tracked again. A late read
    // from an old observer must not clean the replacement observer's state.
    private var nextGeneration: UInt64 = 0
    private let source: NotificationSource
    private let now: () -> TimeInterval

    init(source: NotificationSource, now: @escaping () -> TimeInterval) {
        self.source = source
        self.now = now
    }

    // MARK: Tracking

    /// Starts watching `pid` (its observer is created on first use) and returns its current generation.
    @discardableResult
    func track(_ pid: pid_t) -> UInt64 {
        let tracked = locked { apps -> (generation: UInt64, identity: UUID, attempt: Bool) in
            var app = apps[pid] ?? App(lastActivity: now(), generation: takeGenerationLocked())
            app.lastActivity = now()
            let attempt = !app.attempted
            app.attempted = true
            apps[pid] = app
            return (app.generation, app.identity, attempt)
        }
        if tracked.attempt {
            // Subscribe outside the lock: a source may call back synchronously.
            let subscription = source.subscribe(pid: pid, names: Self.watchedNotifications) { [weak self] name in
                self?.receive(pid: pid, identity: tracked.identity, name: name)
            }
            let dropped = locked { apps -> Bool in
                guard apps[pid]?.identity == tracked.identity else { return true }
                apps[pid]?.subscription = subscription
                return false
            }
            if dropped { subscription?.cancel() }
        }
        return tracked.generation
    }

    /// Current generation for `pid`; 0 when the app is not tracked.
    func generation(_ pid: pid_t) -> UInt64 {
        locked { apps in apps[pid]?.generation ?? 0 }
    }

    /// How many sheets, dialogs and document windows `pid` has reported so far, or nil when
    /// nothing is watching it. Comparing two values says whether one appeared in between.
    func surfaceGeneration(_ pid: pid_t) -> UInt64? {
        locked { apps in
            guard let app = apps[pid], app.subscription != nil else { return nil }
            return app.surfaceGeneration
        }
    }

    /// Drops apps idle past `idleSeconds`. Every access sweeps, so no timer thread is needed.
    func sweepIdle() {
        locked { _ in () }
    }

    // MARK: Waiting

    /// Blocks up to `seconds` and returns true as soon as `pid` reports a notification after `token`.
    /// Returns false on timeout, for an untracked app, or on cancellation. The caller keeps its
    /// own cap and its normal read, so a false return is the same as an ordinary sleep.
    @discardableResult
    func awaitChange(pid: pid_t, since token: UInt64, upTo seconds: TimeInterval) -> Bool {
        guard seconds.isFinite, seconds > 0, !RequestCancellation.requested else { return false }
        let identity = locked { apps -> UUID? in
            apps[pid]?.lastActivity = now()
            return apps[pid]?.identity
        }
        guard let identity else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        lock.lock()
        defer { lock.unlock() }
        // Waits use real time. The injected clock only governs activity and grace windows.
        while true {
            guard !RequestCancellation.requested, let app = apps[pid], app.identity == identity else { return false }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            if let notification = app.lastNotificationGeneration, notification > token {
                apps[pid]?.wakes += 1
                if let wakes = apps[pid]?.wakes { TimingLog.count("ax.wakes", wakes) }
                return true
            }
            // Cancellation has no notification on this condition. Bound each sleep
            // without replacing the request token's admission/transport callback.
            _ = lock.wait(until: Date().addingTimeInterval(min(remaining, 0.05)))
        }
    }

    // MARK: Reads

    /// Records that a read which began at `token` has finished. The dirty flag clears only when no
    /// notification arrived during the read, so a change that landed mid-read stays dirty.
    func finishRead(pid: pid_t, startedAt token: UInt64, complete: Bool) {
        locked { apps in
            guard apps[pid]?.generation == token else { return }
            apps[pid]!.dirtySince = nil
            apps[pid]!.reason = nil
            apps[pid]!.readGeneration = token
            apps[pid]!.readComplete = complete
        }
    }

    /// True only when an effect check may reuse its last read: the app has notified before, nothing has
    /// arrived since a complete read, and no action is awaiting its notification. A done_when proof is
    /// never allowed to reuse a read.
    func mayReuseQuietRead(pid: pid_t, purpose: Purpose, generation expected: UInt64? = nil) -> Bool {
        guard purpose == .effectCheck else { return false }
        return locked { apps in
            resolveActions(pid, in: &apps)
            guard let app = apps[pid], app.support == .notifying, app.readComplete,
                  let token = app.readGeneration, app.generation == token, app.dirtySince == nil,
                  expected == nil || expected == token,
                  app.pendingActionAt == nil
            else { return false }
            return true
        }
    }

    // MARK: Action detection

    /// Call after a mutating step that may have reached the app. Acknowledged
    /// delivery also checks whether the app sends notifications after input.
    func noteAction(_ pid: pid_t, startedAt token: UInt64? = nil, deliveryState: DeliveryState = .acknowledged) {
        guard deliveryState != .notSent else { return }
        locked { apps in
            guard apps[pid] != nil else { return }
            // A read started before the action reply can finish after it. Move the
            // generation so that read cannot restore the invalidated observation.
            apps[pid]!.generation = takeGenerationLocked()
            apps[pid]!.readComplete = false
            guard deliveryState != .outcomeUnknown, apps[pid]!.pendingActionAt == nil else { return }
            // The action itself can synchronously trigger an event before dispatch
            // returns. Do not start waiting for a second notification in that case.
            if let token, let notification = apps[pid]!.lastNotificationGeneration, notification > token { return }
            apps[pid]!.pendingActionAt = now()
        }
    }

    func support(_ pid: pid_t) -> Support {
        locked { apps in
            resolveActions(pid, in: &apps)
            return apps[pid]?.support ?? .unknown
        }
    }

    func snapshot(_ pid: pid_t) -> Snapshot? {
        locked { apps in
            resolveActions(pid, in: &apps)
            guard let app = apps[pid] else { return nil }
            return Snapshot(generation: app.generation, dirtySince: app.dirtySince, reason: app.reason,
                            support: app.support, notifications: app.notifications)
        }
    }

    // MARK: Internals

    /// Runs `body` under the lock after sweeping idle apps. Subscriptions dropped by the sweep are
    /// cancelled after the lock is released.
    @discardableResult
    private func locked<T>(_ body: (inout [pid_t: App]) -> T) -> T {
        lock.lock()
        let removed = sweepLocked()
        let result = body(&apps)
        lock.unlock()
        removed.forEach { $0.cancel() }
        return result
    }

    /// Caller holds the lock.
    private func sweepLocked() -> [Subscription] {
        let current = now()
        var removed: [Subscription] = []
        var didRemove = false
        for (pid, app) in apps where current - app.lastActivity > Self.idleSeconds {
            if let subscription = app.subscription { removed.append(subscription) }
            apps[pid] = nil
            didRemove = true
        }
        if didRemove { lock.broadcast() }
        return removed
    }

    /// An action still waiting for its notification after the grace window means the app is silent.
    /// A notification clears `pendingActionAt`, so reaching here means none came.
    private func resolveActions(_ pid: pid_t, in apps: inout [pid_t: App]) {
        guard let at = apps[pid]?.pendingActionAt, now() - at >= Self.actionGraceSeconds else { return }
        apps[pid]?.pendingActionAt = nil
        apps[pid]?.support = .silent
    }

    /// Caller holds the lock.
    private func takeGenerationLocked() -> UInt64 {
        let token = nextGeneration
        nextGeneration &+= 1
        return token
    }

    /// Runs on the observer thread.
    private func receive(pid: pid_t, identity: UUID, name: String) {
        let count: Int? = locked { apps in
            guard apps[pid]?.identity == identity else { return nil }
            apps[pid]!.generation = takeGenerationLocked()
            apps[pid]!.lastNotificationGeneration = apps[pid]!.generation
            if Self.opensSurface(name) { apps[pid]!.surfaceGeneration &+= 1 }
            if apps[pid]!.dirtySince == nil { apps[pid]!.dirtySince = apps[pid]!.generation }
            apps[pid]!.reason = Self.reason(for: name)
            apps[pid]!.notifications += 1
            apps[pid]!.support = .notifying
            apps[pid]!.pendingActionAt = nil
            lock.broadcast()
            return apps[pid]!.notifications
        }
        if let count { TimingLog.count("ax.notifications", count) }
    }

    /// Coarse reason kept with the dirty flag.
    static func reason(for name: String) -> String {
        switch name {
        case kAXFocusedUIElementChangedNotification: return "focus"
        case kAXValueChangedNotification: return "value"
        case kAXUIElementDestroyedNotification: return "destroyed"
        case kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
             minorWindowCreated:
            return "window"
        case kAXTitleChangedNotification: return "title"
        case kAXMenuOpenedNotification: return "menu"
        case kAXSheetCreatedNotification: return "sheet"
        default: return "other"
        }
    }
}

// MARK: - Real source

/// AXObserver-backed source. Every observer's run loop source lives on one dedicated thread.
final class AXObserverSource: AXChangeMonitor.NotificationSource, @unchecked Sendable {
    func subscribe(pid: pid_t, names: [String], handler: @escaping (String) -> Void) -> AXChangeMonitor.Subscription? {
        subscribe(pid: pid, element: AXUIElementCreateApplication(pid), names: names, handler: handler)
    }

    func subscribe(pid: pid_t, element: AXUIElement, names: [String],
                   handler: @escaping (String) -> Void) -> AXChangeMonitor.Subscription? {
        let box = HandlerBox(handler: handler)
        var observer: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &observer) == .success, let observer else { return nil }
        let refcon = Unmanaged.passUnretained(box).toOpaque()
        let added = names.filter { AXObserverAddNotification(observer, element, $0 as CFString, refcon) == .success }
        guard !added.isEmpty else { return nil }
        let source = AXObserverGetRunLoopSource(observer)
        let thread = AXRunLoopThread.shared
        thread.perform { CFRunLoopAddSource(thread.loop, source, .defaultMode) }
        return ObserverSubscription(observer: observer, element: element, names: added, source: source,
                                    box: box, thread: thread)
    }
}

private final class HandlerBox {
    let handler: (String) -> Void

    init(handler: @escaping (String) -> Void) {
        self.handler = handler
    }
}

private let axObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    var name = notification as String
    if name == kAXWindowCreatedNotification {
        // Classify here, where the created window is known. A short timeout keeps a busy app
        // from holding the shared observer thread. An unreadable subrole is not counted as a surface.
        AXUIElementSetMessagingTimeout(element, 0.05)
        var value: CFTypeRef?
        let subrole = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) == .success
            ? value as? String : nil
        if subrole.map({ AXChangeMonitor.surfaceSubroles.contains($0) }) != true {
            name = AXChangeMonitor.minorWindowCreated
        }
    }
    Unmanaged<HandlerBox>.fromOpaque(refcon).takeUnretainedValue().handler(name)
}

private final class ObserverSubscription: AXChangeMonitor.Subscription, @unchecked Sendable {
    private let observer: AXObserver
    private let element: AXUIElement
    private let names: [String]
    private let source: CFRunLoopSource
    private let box: HandlerBox
    private let thread: AXRunLoopThread
    private let lock = NSLock()
    private var cancelled = false

    init(observer: AXObserver, element: AXUIElement, names: [String], source: CFRunLoopSource,
         box: HandlerBox, thread: AXRunLoopThread) {
        self.observer = observer
        self.element = element
        self.names = names
        self.source = source
        self.box = box
        self.thread = thread
    }

    func cancel() {
        let shouldCancel = lock.withLock { () -> Bool in
            if cancelled { return false }
            cancelled = true
            return true
        }
        guard shouldCancel else { return }
        for name in names { AXObserverRemoveNotification(observer, element, name as CFString) }
        // The block keeps `box` alive until the run loop has dropped the source.
        let box = box, source = source, thread = thread
        thread.perform {
            CFRunLoopRemoveSource(thread.loop, source, .defaultMode)
            withExtendedLifetime(box) {}
        }
    }
}

/// One background thread that owns every AXObserver run loop source. A timer that never
/// fires keeps the loop alive.
final class AXRunLoopThread: @unchecked Sendable {
    static let shared = AXRunLoopThread()

    private(set) var loop: CFRunLoop!
    private let started = DispatchSemaphore(value: 0)

    private init() {
        let thread = Thread { [self] in
            let current = CFRunLoopGetCurrent()
            var context = CFRunLoopTimerContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
            let keepAlive = CFRunLoopTimerCreate(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0,
                                                 { _, _ in }, &context)
            CFRunLoopAddTimer(current, keepAlive, .defaultMode)
            loop = current
            started.signal()
            CFRunLoopRun()
        }
        thread.name = "godspeed.ax-observers"
        thread.start()
        started.wait()
    }

    func perform(_ block: @escaping () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(loop)
    }
}
