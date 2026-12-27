import ApplicationServices
import CoreGraphics
import Foundation

/// Background-only work may share the desktop with a person, but must yield
/// mutations that overlap the person's current app/window. This is a dispatch
/// admission check, not an exclusive lease over subsequent human input.
enum SharedWorkspace {
    struct Observation {
        var secondsSinceUserInput: () -> TimeInterval
        var idleThreshold: () -> TimeInterval
        var targetPID: (String) -> pid_t?
        var foregroundPID: () throws -> pid_t
        var focusedWindowID: (pid_t) -> CGWindowID?
        /// How long a step may wait for the person to pause. Zero refuses at once.
        var longestPause: TimeInterval = 0
        var place: (pid_t) -> Place = { _ in Place() }
        var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

        static var system: Observation {
            Observation(
                secondsSinceUserInput: FocusBorrowController.secondsSinceUserInput,
                idleThreshold: { FocusBorrowController.userIdleNeeded },
                targetPID: { (try? AppDiscovery.resolveRunning($0))?.pid },
                foregroundPID: ForegroundApplication.pid,
                focusedWindowID: { UserKeyWindow.focusedWindowID(pid: $0, spi: .shared) },
                longestPause: 20,
                place: { Place(window: UserKeyWindow.focusedWindowID(pid: $0, spi: .shared),
                               focus: ComputerUseService.currentInputFocus(pid: $0)) }
            )
        }
    }

    /// Where the keyboard is in an app, and what that field holds.
    struct Place: Equatable {
        var window: CGWindowID?
        var focus: AXUIElement?
        var value: String?

        init(window: CGWindowID? = nil, focus: AXUIElement? = nil) {
            self.window = window
            self.focus = focus
            var raw: CFTypeRef?
            if let focus, AXUIElementCopyAttributeValue(focus, kAXValueAttribute as CFString, &raw) == .success { value = raw as? String }
        }
    }

    enum Pause: Equatable { case notNeeded, sameAsBefore, changed, stillBusy }

    /// The person works in the window this step needs. Their hands come first: wait until they pause, then look
    /// whether the window is still as it was. Nothing is sent or read from the window's contents while waiting.
    static func waitForPerson(tool: String, arguments: [String: Any], backgroundOnly: Bool, pinnedWindowID: CGWindowID?,
                              observation: Observation, now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws -> Pause {
        func busy() -> Bool {
            decide(tool: tool, arguments: arguments, backgroundOnly: backgroundOnly,
                   pinnedWindowID: pinnedWindowID, observation: observation) == .yield(unknownForeground: false)
        }
        guard observation.longestPause > 0, !accessibilityOnly, busy(),
              let app = arguments["app"] as? String, let pid = observation.targetPID(app) else { return .notNeeded }
        let before = observation.place(pid)
        // Two seconds stay for the step itself.
        let end = now() + min(observation.longestPause, (RequestDeadline.remaining ?? .infinity) - 2)
        while now() < end {
            try RequestCancellation.check(delivery: .notSent)
            observation.pause(0.25)
            if !busy() { return observation.place(pid) == before ? .sameAsBefore : .changed }
        }
        return .stillBusy
    }

    /// A step with a visible name or a menu path is looked up again when it runs. Numbers, coordinates and loose
    /// keys mean the window as it was before the person touched it. So does writing into a field, named or not:
    /// the person may just have typed there.
    static func needsUnchangedWindow(tool: String, arguments: [String: Any]) -> Bool {
        if ["set_value", "type_text", "select_text", "press_key"].contains(tool) { return true }
        return !["press_menu", "open", "save_as"].contains(tool)
            && (arguments["label"] == nil && arguments["labels"] == nil || arguments["element_index"] != nil)
    }

    static let changedByPerson = "Nothing was sent: the person used this window in the meantime and has now paused. Read the window again, then continue."

    private static let mutatingTools: Set<String> = [
        "click", "hover", "perform_secondary_action", "scroll", "scroll_into_view", "drag", "gesture",
        "type_text", "press_key", "press_menu", "set_value", "select_text", "save_as", "open",
    ]

    static func guards(tool: String, arguments: [String: Any], backgroundOnly: Bool) -> Bool {
        guard backgroundOnly, mutatingTools.contains(tool) else { return false }
        // Copy reads the selection into Godspeed's private clipboard. Cut and
        // paste still mutate the app and therefore use the ordinary guard.
        if tool == "press_key", let key = arguments["key"] as? String,
           PrivateClipboard.Action(key: key) == .copy { return false }
        if tool == "open", case .url = SmartSteps.openPlan(path: arguments["path"] as? String,
            url: arguments["url"] as? String, app: arguments["app"] as? String, home: NSHomeDirectory()) {
            return false // Browser dispatch has its own tab identity.
        }
        return true
    }

    /// Set for one call admitted as accessibility-only (see `admitsAccessibilityOnly`). The dispatcher runs that
    /// call in strict background mode, so no pointer, key or activation fallback can follow the AX press.
    @TaskLocal static var accessibilityOnly = false

    /// Accessibility-only deliveries may run while the person is active in the target app: they move no
    /// pointer, send no keys and change no focus, so they cannot land in what the person is typing or
    /// pointing at. A plain left click on one element (AXPress, AXConfirm, row selection), a whole-value
    /// field write and a selected-range write qualify. Coordinates, other buttons, double clicks, explicit
    /// pointer methods, keys, scrolling and drags stay refused.
    static func accessibilityOnlyEligible(tool: String, arguments: [String: Any]) -> Bool {
        let namedTarget = ["element_index", "label", "ref"].contains { arguments[$0] != nil }
        switch tool {
        case "click":
            let method = (arguments["click_method"] as? String ?? "auto").lowercased()
            let button = (arguments["mouse_button"] as? String ?? "left").lowercased()
            let count = (arguments["click_count"] as? Int) ?? Int((arguments["click_count"] as? String) ?? "") ?? 1
            return ["", "auto", "accessibility"].contains(method) && button == "left" && count == 1
                && !ActionOptions.usesStrictRoute("click", arguments)
                && !["x", "y"].contains { arguments[$0] != nil }
                && namedTarget
        case "set_value":
            // The write goes through kAXValueAttribute and reads back. A field that refuses the write stays
            // refused (strict background has no typing fallback), and the service refuses a field the person
            // is focused in so the write never lands in what they are typing.
            return namedTarget && arguments["value"] != nil
        case "select_text":
            // The selection goes through kAXSelectedTextRangeAttribute: no pointer, keys or focus change.
            return namedTarget && (arguments["text"] != nil || arguments["start"] != nil)
        case "perform_secondary_action":
            // Runs directly through AXUIElementPerformAction on a named element: no pointer, keys, or focus change.
            return namedTarget && arguments["action"] != nil
        case "scroll_into_view":
            // Runs directly through kAXScrollToVisibleAction on a named element: no pointer, keys, or focus change.
            return namedTarget
        default:
            return false
        }
    }

    /// True when the call would be refused only because the person is active in the target app, and it can run
    /// through accessibility alone instead.
    static func admitsAccessibilityOnly(tool: String, arguments: [String: Any], backgroundOnly: Bool,
                                        pinnedWindowID: CGWindowID?, observation: Observation = .system) -> Bool {
        guard accessibilityOnlyEligible(tool: tool, arguments: arguments) else { return false }
        return decide(tool: tool, arguments: arguments, backgroundOnly: backgroundOnly,
                      pinnedWindowID: pinnedWindowID, observation: observation) == .yield(unknownForeground: false)
    }

    static func requireAvailable(tool: String, arguments: [String: Any], backgroundOnly: Bool,
                                 pinnedWindowID: CGWindowID?, observation: Observation = .system) throws {
        switch decide(tool: tool, arguments: arguments, backgroundOnly: backgroundOnly,
                      pinnedWindowID: pinnedWindowID, observation: observation) {
        case .free:
            return
        case .yield(let unknown):
            if !unknown, accessibilityOnly, accessibilityOnlyEligible(tool: tool, arguments: arguments) { return }
            throw refusal(unknown: unknown)
        }
    }

    enum Decision: Equatable { case free, yield(unknownForeground: Bool) }

    static func decide(tool: String, arguments: [String: Any], backgroundOnly: Bool,
                       pinnedWindowID: CGWindowID?, observation: Observation) -> Decision {
        guard guards(tool: tool, arguments: arguments, backgroundOnly: backgroundOnly) else { return .free }
        let idle = observation.secondsSinceUserInput()
        if idle >= observation.idleThreshold() { return .free }
        guard let app = arguments["app"] as? String, !app.isEmpty,
              let target = observation.targetPID(app) else {
            // Leave unresolved/missing app handling to the existing dispatcher.
            // This also avoids treating headless fixture state as a live app.
            return .free
        }
        let front: pid_t
        do { front = try observation.foregroundPID() }
        catch { return .yield(unknownForeground: true) }
        guard front > 0 else { return .yield(unknownForeground: true) }
        guard front == target else { return .free }

        // Only an enforced native window pin/ref can establish a different
        // destination. An app-wide command or cached label is not a window pin.
        if ArgumentNormalizer.windowBoundTools.contains(tool), let pin = pinnedWindowID, pin != 0,
           let focused = observation.focusedWindowID(target), focused != 0, focused != pin {
            // The AX window read can yield. Do not use a result from an app
            // that stopped being the foreground owner during that read.
            guard let current = try? observation.foregroundPID(), current > 0 else { return .yield(unknownForeground: true) }
            if current != target { return .free }
            if let latest = observation.focusedWindowID(target), latest != 0, latest != pin { return .free }
        }
        return .yield(unknownForeground: false)
    }

    private static func refusal(unknown: Bool) -> ComputerUseError {
        .backgroundUnsupported(unknown
            ? "Nothing was sent: the user is active and the current foreground owner could not be confirmed. Continue unrelated background work or retry after the user pauses."
            : "Nothing was sent: the user is active in the target app or window. Continue work in a different app or an explicitly bound different window, or retry after the user pauses.")
    }
}
