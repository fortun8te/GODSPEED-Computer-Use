import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct BackgroundDragTarget {
    let start: CGPoint
    let end: CGPoint
    let windowBounds: CGRect
    let windowID: CGWindowID
    let pid: pid_t

    func validateGeometry() throws {
        let b = windowBounds
        guard windowID != 0, pid > 0,
              [start.x, start.y, end.x, end.y, b.origin.x, b.origin.y, b.width, b.height, b.maxX, b.maxY].allSatisfy(\.isFinite),
              b.width > 0, b.height > 0,
              b.contains(start), b.contains(end) else {
            throw ComputerUseError.invalidArguments("drag requires finite coordinates inside the observed target window")
        }
    }
}

/// Check the actual window, not another window selected by title or PID. A move
/// invalidates screenshot coordinates: fail instead of dragging at stale points.
func validateBackgroundDragWindow(_ target: BackgroundDragTarget, windowInfo: [[String: Any]]) throws {
    guard let info = windowInfo.first(where: {
        ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == target.windowID
            && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid
    }), let rawBounds = info[kCGWindowBounds as String] as? [String: Any],
       let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary) else {
        throw ComputerUseError.stateUnavailable("drag target window disappeared or changed owner; run get_app_state again")
    }
    guard bounds == target.windowBounds else {
        throw ComputerUseError.stateUnavailable("drag target window moved: expected \(target.windowBounds), found \(bounds); run get_app_state again")
    }
}

/// A small I/O seam for failure tests. Production still uses the existing SPI
/// bridge; no fixture command, global-pointer fallback, or second delivery route.
struct BackgroundDragIO {
    let windowLocationCapability: SkyLightSPICapability
    let focusCapability: SkyLightSPICapability
    var validateWindow: (BackgroundDragTarget) throws -> Void
    var needsFocus: (pid_t) throws -> Bool
    var beginFocus: (BackgroundDragTarget) throws -> SkyLightSyntheticFocusContext
    var makeKey: (SkyLightSyntheticFocusContext) throws -> Void
    var endFocus: (SkyLightSyntheticFocusContext) throws -> Void
    var setWindowLocation: (CGEvent, CGPoint) throws -> Void
    var post: (CGEvent, pid_t) -> Void
    /// False means cleanup was intentionally not posted because the original
    /// target no longer exists. Presentation must not invent a delivered release.
    var release: (CGEvent, BackgroundDragTarget) -> Bool
    var pause: (TimeInterval) -> Void
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    static func system(spi: SkyLightSPI = .shared) -> BackgroundDragIO {
        func windows() -> [[String: Any]] {
            CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        }
        return BackgroundDragIO(
            windowLocationCapability: spi.dragWindowLocationCapability,
            focusCapability: spi.dragFocusCapability,
            validateWindow: { target in
                guard let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated, !app.isHidden else {
                    throw ComputerUseError.stateUnavailable("drag target app is unavailable or hidden; run get_app_state again")
                }
                try validateBackgroundDragWindow(target, windowInfo: windows())
            },
            needsFocus: { pid in
                try ForegroundApplication.pid() != pid
            },
            beginFocus: {
                SkyKeyboardDispatcher.endFocusSession()
                return try spi.beginSyntheticTargetFocus(targetPID: $0.pid, targetWindowID: $0.windowID)
            },
            makeKey: { try spi.makeSyntheticTargetWindowKey($0) },
            endFocus: { try spi.endSyntheticTargetFocus($0) },
            setWindowLocation: { try spi.setWindowLocation($0, point: $1) },
            post: { $0.postToPid($1) },
            release: { event, target in
                // Release is cleanup, not a new action. Do not recheck a revoked
                // session lease, but never post to an unrelated/reused window.
                if skyKeyWindowMatchesTarget(windowInfo: windows(), windowID: target.windowID, pid: target.pid) {
                    event.postToPid(target.pid)
                    return true
                }
                return false
            },
            pause: { Thread.sleep(forTimeInterval: $0) }
        )
    }
}

/// Normal `drag` background delivery. AppKit needs both a routable NSWindow and
/// its synthetic key state; a plain PID event has neither. Keep one public PID
/// post per event: click's out-of-window primer / double-post recipe is not a
/// drag recipe and can create extra presses or move selected annotations.
enum BackgroundDragDispatcher {
    private static let dispatchLock = NSLock()
    private static let targetPIDField = CGEventField(rawValue: 40)!
    private static let windowNumberField = CGEventField(rawValue: 51)!
    private static let eventDelay: TimeInterval = 0.03

    /// Deliver a move addressed to one observed window, without raising it or moving the user's pointer.
    static func hover(
        target: BackgroundDragTarget,
        io: BackgroundDragIO = .system(),
        delivery: NativeInputDelivery = NativeInputDelivery(),
        validateSession: () throws -> Void = { try requireUsableComputerUseSession() }
    ) throws {
        try delivery.check()
        try validateSession()
        try target.validateGeometry()
        guard io.windowLocationCapability.isAvailable else {
            throw ComputerUseError.backgroundUnsupported("This Mac cannot address hover to the target window.")
        }
        dispatchLock.lock()
        defer { dispatchLock.unlock() }
        try delivery.check()
        try io.validateWindow(target)

        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: target.start, mouseButton: .left) else {
            throw ComputerUseError.stateUnavailable("Could not prepare a window-targeted hover.")
        }
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: 0)
        event.setIntegerValueField(windowNumberField, value: Int64(target.windowID))
        let local = CGPoint(x: target.start.x - target.windowBounds.minX, y: target.start.y - target.windowBounds.minY)
        try io.setWindowLocation(event, local)
        try validateSession()
        try io.validateWindow(target)
        try delivery.check()
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        io.post(event, target.pid)
        delivery.didPost()
    }

    static func click(target: BackgroundDragTarget, button: MouseButtonKind, count: Int, flags: CGEventFlags,
                      io: BackgroundDragIO = .system(),
                      delivery: NativeInputDelivery = NativeInputDelivery(),
                      validateSession: () throws -> Void = { try requireUsableComputerUseSession() },
                      validateHit: () throws -> Void) throws {
        try delivery.check()
        try validateSession()
        try target.validateGeometry()
        guard (1...3).contains(count), button == .left || count == 1 else {
            throw ComputerUseError.invalidArguments("Multiple clicks need the left button and a count of 1 to 3.")
        }
        guard io.windowLocationCapability.isAvailable else {
            throw ComputerUseError.backgroundUnsupported("This Mac cannot address click events to the target window.")
        }
        dispatchLock.lock()
        defer { dispatchLock.unlock() }
        try delivery.check()
        try io.validateWindow(target)
        func prepare(_ type: CGEventType, beat: Int, group: Int64?) throws -> CGEvent {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: target.start, mouseButton: button.cgButton) else {
                throw ComputerUseError.stateUnavailable("Could not prepare a window-addressed click.")
            }
            event.flags = flags
            event.setIntegerValueField(.mouseEventClickState, value: Int64(beat))
            if let group { event.setIntegerValueField(.mouseEventNumber, value: group) }
            event.setIntegerValueField(windowNumberField, value: Int64(target.windowID))
            try io.setWindowLocation(event, CGPoint(x: target.start.x - target.windowBounds.minX,
                                                    y: target.start.y - target.windowBounds.minY))
            return event
        }
        let pairs = try (1...count).map { beat in
            let group = InputSimulation.dragGestureEventNumber()
            return try (prepare(button.downEvent, beat: beat, group: group), prepare(button.upEvent, beat: beat, group: group))
        }
        var sent = 0
        do {
            for (press, release) in pairs {
                try delivery.check()
                try validateSession()
                try io.validateWindow(target)
                try validateHit()
                try validateSession()
                try io.validateWindow(target)
                try delivery.check()
                press.timestamp = DispatchTime.now().uptimeNanoseconds
                io.post(press, target.pid)
                delivery.didPost()
                release.timestamp = DispatchTime.now().uptimeNanoseconds
                guard io.release(release, target) else {
                    throw ComputerUseError.message("The click release could not be posted to the original target. Inspect the app before repeating the action.")
                }
                sent += 1
                try delivery.check()
                if sent < count { io.pause(0.05) }
            }
        } catch let error as RequestCancellation.Cancelled {
            throw delivery.failure(error)
        } catch ComputerUseError.timedOut(let message, _) {
            throw ComputerUseError.timedOut(message, delivery: delivery.state)
        } catch {
            if sent > 0 {
                throw ComputerUseError.stateUnavailable("Sent \(sent) of \(count) clicks. Inspect the window before repeating.")
            }
            throw delivery.failure(error)
        }
    }

    static func scroll(target: BackgroundDragTarget, direction: String, unit: ScrollChunks.Unit, size: Int,
                       io: BackgroundDragIO = .system(),
                       delivery: NativeInputDelivery = NativeInputDelivery(),
                       validateSession: () throws -> Void = { try requireUsableComputerUseSession() }) throws {
        try delivery.check()
        try validateSession()
        try target.validateGeometry()
        guard io.windowLocationCapability.isAvailable else {
            throw ComputerUseError.backgroundUnsupported("Window-addressed scroll events are unavailable.")
        }
        let event = try scrollEvent(direction: direction, unit: unit, size: size)
        event.location = target.start
        event.setIntegerValueField(targetPIDField, value: Int64(target.pid))
        event.setIntegerValueField(windowNumberField, value: Int64(target.windowID))
        try io.setWindowLocation(event, CGPoint(x: target.start.x - target.windowBounds.minX,
                                                y: target.start.y - target.windowBounds.minY))
        try validateSession()
        try io.validateWindow(target)
        try delivery.check()
        try RequestDeadline.check()
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        io.post(event, target.pid)
        delivery.didPost()
    }

    static func scrollEvent(direction: String, unit: ScrollChunks.Unit, size: Int) throws -> CGEvent {
        guard unit != .pages, (1...10_000).contains(size),
              ["up", "down", "left", "right"].contains(direction) else {
            throw ComputerUseError.invalidArguments("Wheel events require a positive line or point count and a direction.")
        }
        let amount = Int32(size)
        let y = direction == "up" ? amount : direction == "down" ? -amount : 0
        let x = direction == "left" ? amount : direction == "right" ? -amount : 0
        guard let source = BackgroundEventSource.make(.hidSystemState),
              let event = CGEvent(scrollWheelEvent2Source: source, units: unit == .lines ? .line : .pixel,
                                  wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) else {
            throw ComputerUseError.stateUnavailable("Could not create a scroll event.")
        }
        return event
    }

    static func drag(
        target: BackgroundDragTarget,
        flags: CGEventFlags = [],
        steps stepCount: Int = 10,
        hold: TimeInterval = 0,
        io: BackgroundDragIO = .system(),
        delivery: NativeInputDelivery = NativeInputDelivery(),
        onProgress: (NativeDragProgress) -> Void = { _ in },
        validateSession: () throws -> Void = { try requireUsableComputerUseSession() },
        validateEndpoints: () throws -> Void = {}
    ) throws {
        try delivery.check()
        try validateSession()
        try target.validateGeometry()
        guard (2...30).contains(stepCount), (0...1).contains(hold) else {
            throw ComputerUseError.invalidArguments("Drag timing is out of bounds.")
        }
        guard io.windowLocationCapability.isAvailable else {
            throw ComputerUseError.backgroundUnsupported("Window-addressed drag is unavailable.")
        }
        dispatchLock.lock()
        defer { dispatchLock.unlock() }
        try delivery.check()
        try io.validateWindow(target)

        guard let source = BackgroundEventSource.make(.combinedSessionState) else {
            throw ComputerUseError.message("Failed to create targeted drag event source")
        }
        // Allocate and stamp every event (including release at every possible
        // stopping point) before taking focus or pressing. Cleanup cannot fail
        // because a later allocation or private stamping call failed.
        let gesture = InputSimulation.dragGestureEventNumber()
        func prepare(_ type: CGEventType, at point: CGPoint, delta: CGSize? = nil) throws -> CGEvent {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
                throw ComputerUseError.message("Failed to prepare background drag event")
            }
            InputSimulation.applyDragMotionFields(to: event, delta: delta, eventNumber: type == .mouseMoved ? nil : gesture)
            event.flags = flags
            event.setIntegerValueField(.mouseEventClickState, value: type == .mouseMoved ? 0 : 1)
            event.setIntegerValueField(windowNumberField, value: Int64(target.windowID))
            try io.setWindowLocation(event, CGPoint(x: point.x - target.windowBounds.minX, y: point.y - target.windowBounds.minY))
            return event
        }
        let move = try prepare(.mouseMoved, at: target.start)
        let down = try prepare(.leftMouseDown, at: target.start)
        var release = try prepare(.leftMouseUp, at: target.start)
        var previous = target.start
        let steps = try (1...stepCount).map { step -> (drag: CGEvent, up: CGEvent) in
            let t = CGFloat(step) / CGFloat(stepCount)
            let point = CGPoint(x: target.start.x + (target.end.x - target.start.x) * t,
                                y: target.start.y + (target.end.y - target.start.y) * t)
            let delta = CGSize(width: point.x - previous.x, height: point.y - previous.y)
            previous = point
            return (try prepare(.leftMouseDragged, at: point, delta: delta), try prepare(.leftMouseUp, at: point))
        }
        func send(_ event: CGEvent) throws {
            // The deferred release still runs if cancellation interrupts a press.
            try delivery.check()
            try validateSession()
            try io.validateWindow(target)
            try delivery.check()
            // Events were prepared earlier; AppKit must see delivery time, not
            // allocation time. The entire sequence remains process-addressed.
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            io.post(event, target.pid)
            delivery.didPost()
            if let progress = NativeDragProgress(event: event) { onProgress(progress) }
        }

        // If the user genuinely activates the target during a gesture, it now
        // owns real foreground focus. Do not synthetically deactivate it.
        func endFocus(_ context: SkyLightSyntheticFocusContext) throws {
            if try io.needsFocus(target.pid) { try io.endFocus(context) }
        }
        var focus: SkyLightSyntheticFocusContext?
        do {
            try delivery.check()
            if try io.needsFocus(target.pid) {
                try validateSession()
                guard io.focusCapability.isAvailable else {
                    throw ComputerUseError.backgroundUnsupported("background drag is unavailable: \(io.focusCapability.unavailableReason)")
                }
                try delivery.check()
                let context = try io.beginFocus(target)
                focus = context
                try validateSession()
                try delivery.check()
                try io.makeKey(context)
                try delivery.check()
                io.pause(0.01)
            }
            try send(move)
            try delivery.check()
            io.pause(eventDelay)
            try validateEndpoints()
            var releasePosted = false
            try InputSimulation.withPressedMouseButton(press: {
                try send(down)
            }, release: {
                release.timestamp = DispatchTime.now().uptimeNanoseconds
                releasePosted = io.release(release, target)
                if releasePosted, let progress = NativeDragProgress(event: release) { onProgress(progress) }
                io.pause(eventDelay)
            }) {
                try delivery.wait(max(eventDelay, hold), validate: {
                    try validateSession()
                    try io.validateWindow(target)
                }, clock: io.clock, pause: io.pause)
                for step in steps {
                    try send(step.drag)
                    release = step.up
                    try delivery.check()
                    io.pause(eventDelay)
                }
            }
            guard releasePosted else {
                throw ComputerUseError.message("The drag release could not be posted to the original target. Inspect the app before repeating the action.")
            }
            try delivery.check()
        } catch {
            if let focus {
                do { try endFocus(focus) }
                catch let cleanupError {
                    let failure = delivery.failure(error)
                    if failure is RequestCancellation.Cancelled { throw failure }
                    let text = "\(error); background drag focus cleanup also failed: \(cleanupError)"
                    // Whether input went out is a separate fact from the cleanup; keep it.
                    if case ComputerUseError.timedOut(_, let sent) = failure { throw ComputerUseError.timedOut(text, delivery: sent) }
                    throw ToolCallResult.delivery(of: failure) == .notSent ? ComputerUseError.notSent(text) : .message(text)
                }
            }
            throw delivery.failure(error)
        }
        if let focus { try SyntheticFocusTeardown.endAfterDelivery { try endFocus(focus) } }
    }
}
