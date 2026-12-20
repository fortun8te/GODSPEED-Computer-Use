import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Where keys for an Open or Save panel really go.
///
/// A non-sandboxed app's Open and Save panel is drawn by AppKit's
/// `com.apple.appkit.xpc.openAndSavePanelService` over a frame window the app
/// owns. Its fields take keys in the service process, so a key posted to the
/// app's pid leaves the field unchanged. WindowServer reports the service's
/// windows as not on screen while the panel shows, so the lookup must read the
/// full window list. Recipe adapted from Cua Driver (MIT, trycua/cua PRs 9631
/// and 9607, `panel_key_recipient` and `PanelRoute`).
struct OpenSavePanelRoute: Equatable {
    /// The service process that receives the keys.
    let recipient: pid_t
    /// The app-owned frame window of the panel, which must stay focused.
    let panelWindowID: CGWindowID

    static let disableEnvironmentKey = "OPEN_COMPUTER_USE_PANEL_KEY_ROUTE"

    /// The kill switch: `0`, `false` or `off` keeps keys on the app's pid.
    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[disableEnvironmentKey]?.lowercased() else { return true }
        return !["0", "false", "off", "no"].contains(raw)
    }

    /// Pure matching over an enumerated window list, so the decision is testable
    /// without WindowServer. The recipient must draw a window on the same layer
    /// with the same bounds as the panel's frame, and every such window must
    /// belong to one process. Any ambiguity keeps the keys on the app.
    static func recipient(
        windows: [[String: Any]],
        pid: pid_t,
        panelWindowID: CGWindowID,
        isPanelServiceForApp: (pid_t) -> Bool
    ) -> pid_t? {
        guard pid > 0, panelWindowID != kCGNullWindowID,
              let host = windows.first(where: { number($0) == panelWindowID && owner($0) == pid }),
              let hostLayer = layer(host), let hostBounds = bounds(host)
        else { return nil }
        var found: pid_t?
        for window in windows {
            guard let candidate = owner(window), candidate != pid,
                  layer(window) == hostLayer, bounds(window) == hostBounds,
                  isPanelServiceForApp(candidate)
            else { continue }
            if let found, found != candidate { return nil }
            found = candidate
        }
        return found
    }

    /// Whether the focused window may route at all: it must be the addressed
    /// window, or a sheet attached to it. A focused window elsewhere in the app
    /// never redirects keys meant for the addressed one.
    static func focusedWindowQualifies(
        focusedWindowID: CGWindowID?,
        focusedParentWindowID: CGWindowID?,
        focusedIsSheet: Bool,
        targetWindowID: CGWindowID
    ) -> Bool {
        guard let focusedWindowID, focusedWindowID != kCGNullWindowID else { return false }
        if focusedWindowID == targetWindowID { return true }
        return focusedIsSheet && focusedParentWindowID == targetWindowID
    }

    /// Whether `path` is the system's Open and Save Panel Service executable.
    static func isPanelServiceExecutable(_ path: String) -> Bool {
        path.hasPrefix("/System/Library/")
            && path.contains("/com.apple.appkit.xpc.openAndSavePanelService.xpc/")
    }

    // MARK: - Live lookup

    /// Live route for the app's focused panel, or nil for an ordinary window.
    /// Reads AX first and only pays for a full window-list read when the focused
    /// window is a sheet or a separate window bound to the target.
    static func find(target: SkyKeyboardTarget, spi: SkyLightSPI,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> OpenSavePanelRoute? {
        guard isEnabled(environment: environment) else { return nil }
        guard let focused = focusedWindow(pid: target.pid) else { return nil }
        let focusedID = spi.windowID(for: focused)
        let isSheet = role(of: focused) == kAXSheetRole as String
        var parentID: CGWindowID?
        if isSheet, let parent = parentWindow(of: focused) { parentID = spi.windowID(for: parent) }
        guard focusedWindowQualifies(focusedWindowID: focusedID, focusedParentWindowID: parentID,
                                     focusedIsSheet: isSheet, targetWindowID: target.windowID),
              let focusedID
        else { return nil }
        // An ordinary focused window that is the target itself and not a sheet
        // is only a panel when the service overlays it; the window list decides.
        let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let recipient = recipient(windows: windows, pid: target.pid, panelWindowID: focusedID,
                                        isPanelServiceForApp: { isPanelService($0, forApp: target.pid) })
        else { return nil }
        return OpenSavePanelRoute(recipient: recipient, panelWindowID: focusedID)
    }

    /// The same panel frame is still the app's focused window. Checked right
    /// before the keys go out, so a panel that closed sends nothing.
    func holds(pid: pid_t, spi: SkyLightSPI) -> Bool {
        guard let focused = Self.focusedWindow(pid: pid) else { return false }
        return spi.windowID(for: focused) == panelWindowID
    }

    private static func isPanelService(_ candidate: pid_t, forApp pid: pid_t) -> Bool {
        guard responsiblePID(for: candidate) == pid else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(candidate, &buffer, UInt32(buffer.count))
        guard length > 0 else { return false }
        return isPanelServiceExecutable(String(cString: buffer))
    }

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t
    private static let responsibleFunction: ResponsibleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    /// The process macOS holds responsible for `pid`. An XPC service started for
    /// an app reports that app. Without the symbol nothing routes.
    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        responsibleFunction.map { $0(pid) }
    }

    private static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, AppTiming.messagingTimeout(pid: pid, fixed: 0.2))
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    private static func parentWindow(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    // MARK: - Window-list fields

    private static func number(_ info: [String: Any]) -> CGWindowID? {
        (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
    }

    private static func owner(_ info: [String: Any]) -> pid_t? {
        (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
    }

    private static func layer(_ info: [String: Any]) -> Int? {
        (info[kCGWindowLayer as String] as? NSNumber)?.intValue
    }

    private static func bounds(_ info: [String: Any]) -> CGRect? {
        guard let dictionary = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dictionary as CFDictionary)
    }
}
