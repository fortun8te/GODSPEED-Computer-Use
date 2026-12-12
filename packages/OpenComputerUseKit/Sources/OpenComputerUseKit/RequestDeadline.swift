import Foundation

/// A request's monotonic end time in seconds of system uptime. The native
/// and browser paths share the same clock, including nested work. A worker
/// starting on a different thread must reinstall the captured end time.
public enum RequestDeadline {
    public static var current: TimeInterval? { BrowserCallBudget.activeDeadline }
    public static var remaining: TimeInterval? { BrowserCallBudget.activeRemaining }

    /// Check again at the point of delivery. A slow accessibility read or
    /// drawing a first cursor can use up the budget after earlier admission.
    static func check(_ delivery: DeliveryState = .notSent) throws {
        try RequestCancellation.check(delivery: delivery)
        guard remaining.map({ $0 > 0 }) ?? true else {
            throw ComputerUseError.timedOut("Request deadline reached.", delivery: delivery)
        }
    }

    public static func withDeadline<T>(_ deadline: TimeInterval?, _ body: () throws -> T) rethrows -> T {
        guard let deadline else { return try body() }
        return try BrowserCallBudget.withDeadline(deadline.isFinite ? deadline : 0, body)
    }
}
