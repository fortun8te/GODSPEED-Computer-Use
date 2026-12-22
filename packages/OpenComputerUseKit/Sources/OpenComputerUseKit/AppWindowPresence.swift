import ApplicationServices
import Foundation

/// Whether an app has a window that can be read, without showing or raising anything.
enum AppWindowPresence: Equatable {
    case visible, minimized, none, unknown

    /// `windows` is nil when the app did not answer. True means minimized.
    static func classify(windows: [Bool]?) -> AppWindowPresence {
        guard let windows else { return .unknown }
        if windows.isEmpty { return .none }
        return windows.contains(false) ? .visible : .minimized
    }

    static func read(pid: pid_t) -> AppWindowPresence {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if status == .noValue { return .none }
        guard status == .success, let windows = value as? [AXUIElement] else { return .unknown }
        return classify(windows: windows.map(isMinimized))
    }

    static func isMinimized(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success
            && value as? Bool == true
    }

    /// Reads until a window shows up or the time is over.
    static func wait(upTo limit: TimeInterval, read: () -> AppWindowPresence,
                     now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                     pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> AppWindowPresence {
        let end = now() + limit
        while true {
            let presence = read()
            if presence == .visible || presence == .minimized || now() >= end { return presence }
            pause(0.1)
        }
    }

    /// Looks again for a window after one missed read. A busy Mac can miss a single short accessibility answer while the
    /// window is right there. An app that answers that it has no window is not waited for.
    static func reread<Window>(upTo limit: TimeInterval = 0.6, presence: () -> AppWindowPresence, find: () -> Window?,
                               now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                               pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Window? {
        let end = now() + limit
        guard presence() != .none else { return nil }
        while true {
            if let window = find() { return window }
            guard now() < end else { return nil }
            pause(0.1)
        }
    }

    /// Asking a document app for a window makes it show the system Open dialog, which freezes it until someone
    /// clicks Cancel. Such an app names a document class.
    static func isDocumentApp(info: [String: Any]?) -> Bool {
        (info?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).contains { $0["NSDocumentClass"] != nil }
    }

    static let minimizedNote = "Note: this window is minimized, so there is no picture of it. Clicking a control by label or index, set_value, select_text and press_menu work here; keys, scrolling and coordinates do not. A web-based app may stop updating while it is minimized."

    static func refusal(tool: String) -> String {
        "The window is minimized, so \(tool) cannot reach it. Nothing was sent. Click a control by label or index, set_value, select_text and press_menu still work there."
    }

    /// Tools that need the window itself on screen. Menus, files and app launches do not.
    static let windowInputTools: Set<String> = [
        "click", "hover", "perform_secondary_action", "scroll", "scroll_into_view", "drag", "gesture",
        "type_text", "press_key", "set_value", "select_text",
    ]
}
