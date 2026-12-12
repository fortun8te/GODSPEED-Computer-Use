import ApplicationServices
import Foundation

/// A standard AppKit scroll view often has no AXScrollDownByPage action. Its
/// scrollbar instead exposes an AXIncrementPage or AXDecrementPage button.
/// Resolve that specific button inside this area and check the position after
/// each press. An ambiguous AX response must never become another input.
struct NativePageScroll {
    let direction: String
    private var increasing: Bool { direction == "down" || direction == "right" }
    var subrole: String { increasing ? kAXIncrementPageSubrole : kAXDecrementPageSubrole }
    var attribute: String {
        direction == "left" || direction == "right" ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute
    }

    func perform(count: Int, position: () throws -> Double?, press: () throws -> AXError,
                 now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                 pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) throws {
        var sent = 0
        do {
            for _ in 0..<count {
                try RequestCancellation.check(delivery: sent == 0 ? .notSent : .acknowledged)
                guard let before = try position(), before.isFinite, (0...1).contains(before) else {
                    throw ComputerUseError.backgroundUnsupported("The scroll area has no readable position in this window.")
                }
                guard increasing ? before < 1 : before > 0 else {
                    throw ComputerUseError.notSent("Already at the end of the scroll area.")
                }
                guard (BrowserCallBudget.activeRemaining ?? 1) > 0 else {
                    throw ComputerUseError.notSent("The scroll time budget ended.")
                }
                let response = try press()
                // Some AppKit scroll areas move and then return actionUnsupported.
                // Reconcile on this exact scrollbar before deciding, never by pressing again.
                sent += 1
                let end = now() + min(0.55, max(0, BrowserCallBudget.activeRemaining ?? 0.55))
                var previous = before, settled = false
                while now() < end {
                    pause(min(0.035, max(0, end - now())))
                    try RequestCancellation.check(delivery: response == .success ? .acknowledged : .outcomeUnknown)
                    guard let next = try? position(), next.isFinite, (0...1).contains(next) else { break }
                    guard increasing ? next >= previous : next <= previous else { break }
                    if next != before, next == previous {
                        settled = true
                        break
                    }
                    previous = next
                }
                guard settled else {
                    if response != .success {
                        throw ComputerUseError.stateUnavailable("Scroll outcome uncertain on page \(sent) (AX \(response.rawValue)). Inspect the area before trying again.")
                    }
                    throw ComputerUseError.acknowledged("Page \(sent) was accepted but the expected movement did not settle. Inspect the scroll position before continuing.")
                }
            }
        } catch {
            // A later rejection for a changed target cannot make an earlier delivery unsent.
            guard sent > 0, ToolCallResult.delivery(of: error) == .notSent else { throw error }
            throw ComputerUseError.acknowledged("Sent \(sent) of \(count) page actions. The area changed or reached its limit. Check its current position.")
        }
    }
}
