import CoreGraphics
import Foundation

/// The event source for background input. macOS ignores the person's own mouse and keyboard for 0.25 s after an event
/// from an ordinary source; background work must not take that from them. Adapted from Cua Driver.
/// Foreground clicks keep the default, because that short pause protects the click from a moving mouse.
enum BackgroundEventSource {
    static let disableEnvironmentKey = "OPEN_COMPUTER_USE_FREE_USER_INPUT"

    static func make(_ state: CGEventSourceStateID,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> CGEventSource? {
        guard let source = CGEventSource(stateID: state) else { return nil }
        if environment[disableEnvironmentKey] != "0" { source.localEventsSuppressionInterval = 0 }
        return source
    }
}
