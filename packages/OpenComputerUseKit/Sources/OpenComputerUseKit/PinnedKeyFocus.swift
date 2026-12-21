import ApplicationServices

/// Who has the keyboard inside an app, compared with the window a key was pinned to.
///
/// A background app often answers "no focused window": macOS gives it none until one of its windows is made key.
/// That is not a changed window, and reading again never clears it, so a pinned key used to be refused forever.
enum PinnedKeyFocus: Equatable {
    /// The pinned window has the keyboard.
    case confirmed
    /// The app answered that no window of it has the keyboard.
    case unfocused
    /// Another window or sheet of the app has it.
    case elsewhere
    /// The app did not answer, so nothing is known.
    case unreadable

    static func classify(status: AXError, isPinnedWindow: Bool) -> PinnedKeyFocus {
        switch status {
        case .success: return isPinnedWindow ? .confirmed : .elsewhere
        case .noValue: return .unfocused
        default: return .unreadable
        }
    }

    /// The window-addressed route makes the pinned window key for the event itself, so "no window" is enough to
    /// start it. The plain route sends to whatever the app has focused and needs proof. In front, "no window" is
    /// a state the person may be changing right now, so it is refused too.
    static func allowsWindowAddressedKey(_ focus: PinnedKeyFocus, targetPID: pid_t, foregroundPID: pid_t?) -> Bool {
        switch focus {
        case .confirmed: return true
        case .unfocused: return foregroundPID.map { $0 != targetPID } ?? false
        case .elsewhere, .unreadable: return false
        }
    }

    /// What to do instead, when reading the window again cannot help. Nil keeps the general message.
    func advice(windowID: UInt32) -> String? {
        switch self {
        case .elsewhere:
            return "WINDOW_CHANGED. Window \(windowID) is still open, but another window or sheet of this app has the keyboard. Nothing was sent. Reading it again will not change that: act on the window that has the keyboard, or use click, set_value or press_menu."
        case .unfocused:
            return "WINDOW_CHANGED. Window \(windowID) is still open, but no window of this app has the keyboard right now. Nothing was sent. Reading it again will not change that: use click, set_value or press_menu, which do not need the keyboard."
        case .confirmed, .unreadable:
            return nil
        }
    }

    static func minimizedAdvice(windowID: UInt32) -> String {
        "WINDOW_CHANGED. Window \(windowID) is minimized, so this action cannot reach it. Nothing was sent. Click a control by label or index, set_value and press_menu still work there."
    }
}
