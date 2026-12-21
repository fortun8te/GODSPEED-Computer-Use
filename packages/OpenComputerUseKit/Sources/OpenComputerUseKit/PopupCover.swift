import CoreGraphics
import Darwin
import Foundation

/// Finds a menu, dropdown or other popup of the target app lying over the point a pointer click aims at.
///
/// A window-addressed click goes to the window it names even when a popup of the same app covers that spot, so it
/// lands on what the popup hides. Recipe adapted from Cua Driver (MIT, trycua/cua, `same_app_surface_over`,
/// `mouse_hit_in` and `window_at_point_below`). Unlike Cua, an unconfirmed popup does not stop the click.
enum PopupCover {
    struct Surface: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let layer: Int
        let title: String
        let alpha: Double
        let bounds: CGRect
    }

    static let disableEnvironmentKey = "OPEN_COMPUTER_USE_POPUP_GUARD"

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !["0", "false", "off", "no"].contains(environment[disableEnvironmentKey]?.lowercased() ?? "")
    }

    /// Popups carry no title or sit on a raised layer. A titled window on the normal layer is a target of its own.
    static func isCandidate(_ window: Surface, pid: pid_t, point: CGPoint) -> Bool {
        window.pid == pid && window.alpha > 0
            && (window.layer != 0 || window.title.trimmingCharacters(in: .whitespaces).isEmpty)
            && window.bounds.width >= 2 && window.bounds.height >= 2 && window.bounds.contains(point)
    }

    /// `windows` is front to back. `hitBelow` is WindowServer's mouse hit test under a window (0: from the front),
    /// which skips click-through overlays. Nil when nothing covers the point or the hit test cannot say so.
    static func covering(windows: [Surface], pid: pid_t, target: CGWindowID, point: CGPoint,
                         hitBelow: (CGWindowID) -> CGWindowID?) -> CGWindowID? {
        guard let position = windows.firstIndex(where: { $0.id == target }),
              windows[..<position].contains(where: { isCandidate($0, pid: pid, point: point) }) else { return nil }
        var remaining = windows[...position]
        var below = kCGNullWindowID
        while let hit = hitBelow(below), let index = remaining.firstIndex(where: { $0.id == hit }) {
            if hit == target { return nil }
            if isCandidate(remaining[index], pid: pid, point: point) { return hit }
            // Another app's window or an ordinary sibling can hide a real popup below it.
            remaining = remaining[(index + 1)...]
            below = hit
        }
        return nil
    }

    // MARK: - Live lookup

    /// `standardWindows` are the app's own AX windows: an untitled one is a window, not a popup.
    static func find(point: CGPoint, pid: pid_t, target: CGWindowID, standardWindows: () -> Set<CGWindowID>) -> CGWindowID? {
        guard isEnabled(), point.x.isFinite, point.y.isFinite, let hitTest else { return nil }
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = raw.compactMap(surface)
        guard let hit = covering(windows: windows, pid: pid, target: target, point: point, hitBelow: { hitTest(point, $0) }),
              !standardWindows().contains(hit) else { return nil }
        return hit
    }

    private static func surface(_ info: [String: Any]) -> Surface? {
        guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
              let raw = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return nil }
        return Surface(id: id, pid: pid, layer: layer, title: info[kCGWindowName as String] as? String ?? "",
                       alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1, bounds: bounds)
    }

    private typealias ConnectionFunction = @convention(c) () -> UInt32
    private typealias FindFunction = @convention(c) (
        UInt32, UInt32, Int32, UInt32, UnsafePointer<CGPoint>, UnsafeMutablePointer<CGPoint>,
        UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt32>) -> Int32

    /// Nil when this macOS lacks the private symbols: the check is then skipped.
    private static let hitTest: (@Sendable (CGPoint, CGWindowID) -> CGWindowID?)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let connect = dlsym(handle, "SLSMainConnectionID"),
              let find = dlsym(handle, "SLSFindWindowAndOwner") else { return nil }
        let connection = unsafeBitCast(connect, to: ConnectionFunction.self)
        let function = unsafeBitCast(find, to: FindFunction.self)
        return { point, below in
            let id = connection()
            guard id != 0 else { return nil }
            var screen = point, local = CGPoint.zero
            var window: UInt32 = 0, owner: UInt32 = 0
            // Order above (1) with window 0 starts at the front; order below (-1) starts under `below`.
            let status = function(id, below, below == kCGNullWindowID ? 1 : -1, 0, &screen, &local, &window, &owner)
            return status == 0 && window != 0 ? window : nil
        }
    }()
}
