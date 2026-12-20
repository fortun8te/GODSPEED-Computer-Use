import ApplicationServices
import Foundation

/// Evidence that a background key reached the intended control.
///
/// The pinned press_key route has no state read-back, so it could only say the key was
/// acknowledged. Reading the focused control's value and selection before the key, then the
/// same retained element after, upgrades the reply to verified when that control changed. A
/// focus move to another control can never confirm, because only the retained element is read.
/// No change is not failure: many keys (Escape, Tab, arrows in some views) leave the value alone.
/// Adapted from Cua Driver (MIT, `dispatch_with_ax_oracle` in tools/press_key.rs at eb0f4453).
struct KeyEffectState: Equatable {
    let value: String?
    let selected: Bool?
}

enum KeyEffectOracle {
    /// Longest wait for the control to publish the key's effect, inside the request's deadline.
    static let wait: TimeInterval = 0.06
    static let poll: TimeInterval = 0.005

    static func changed(_ before: KeyEffectState, _ after: KeyEffectState) -> Bool {
        if let a = before.value, let b = after.value, a != b { return true }
        if let a = before.selected, let b = after.selected, a != b { return true }
        return false
    }

    /// Reads `read` until it differs from `before` or `wait` passes.
    static func confirm(before: KeyEffectState, wait: TimeInterval = wait, poll: TimeInterval = poll,
                        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                        read: () -> KeyEffectState?) -> Bool {
        let end = now() + wait
        while true {
            sleep(max(0, min(poll, end - now())))
            if let after = read(), changed(before, after) { return true }
            if now() >= end { return false }
        }
    }

    /// The control's observable key state, or nil when it publishes neither a string value nor a
    /// selection. Secure fields are skipped so their contents are never read, even for comparison.
    static func state(of element: AXUIElement) -> KeyEffectState? {
        if string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole as String { return nil }
        let value = string(element, kAXValueAttribute)
        var selected: Bool?
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedAttribute as CFString, &raw) == .success {
            selected = (raw as? Bool) ?? (raw as? NSNumber)?.boolValue
        }
        guard value != nil || selected != nil else { return nil }
        return KeyEffectState(value: value, selected: selected)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return raw as? String
    }
}
