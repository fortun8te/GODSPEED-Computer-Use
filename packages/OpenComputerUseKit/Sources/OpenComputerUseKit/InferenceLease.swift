import Foundation

/// Queues this process's callers for the local model helper, which admits one inference at a time and
/// answers a second with "busy". Owning a surface and using the model are separate resources: independent
/// jobs may hold different windows while still taking turns here. Requests from other processes can
/// still be answered "busy".
///
/// The lease bounds waiting only. It never extends a deadline, so the body must keep using what is left
/// of the caller's own budget. It is not reentrant: a nested call for the same endpoint waits behind
/// its own holder until it expires.
final class InferenceLease: @unchecked Sendable {
    static let shared = InferenceLease()

    enum Outcome<T> {
        case ran(T, waitedMs: Double), busy, expired, cancelled
    }

    /// A queue longer than this could not be served inside any helper budget, and only hides overload.
    private static let maximumWaiters = 8
    /// Cancellation has no wake-up signal, so waiters poll for it.
    private static let pollInterval: TimeInterval = 0.05

    private let condition = NSCondition()
    private var held: Set<String> = []
    private var queues: [String: [UInt64]] = [:]
    private var lastTicket: UInt64 = 0
    private var counters = InferenceLease.zeroCounters

    private static var zeroCounters: [String: Double] {
        ["granted": 0, "waited": 0, "expired": 0, "cancelled": 0, "rejected": 0, "max_wait_ms": 0]
    }

    func withLease<T>(endpoint: String, deadline: TimeInterval,
                      now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                      cancelled: () -> Bool = { false },
                      _ body: () throws -> T) rethrows -> Outcome<T> {
        let started = now()
        // Written as "not after" so a NaN deadline is refused rather than queued forever.
        guard deadline > started else { count("expired"); return .expired }
        guard !cancelled() else { count("cancelled"); return .cancelled }

        condition.lock()
        var ticket: UInt64?
        if held.contains(endpoint) || queues[endpoint] != nil {
            guard queues[endpoint, default: []].count < Self.maximumWaiters else {
                counters["rejected", default: 0] += 1
                condition.unlock()
                return .busy
            }
            lastTicket += 1
            ticket = lastTicket
            queues[endpoint, default: []].append(lastTicket)
        } else {
            held.insert(endpoint)
            counters["granted", default: 0] += 1
        }
        condition.unlock()

        var waitedMs = 0.0
        while let waiting = ticket {
            // Caller closures run unlocked, so they can never deadlock the queue.
            let stopped = cancelled()
            let time = now()
            condition.lock()
            if stopped || !(deadline > time) {
                leave(endpoint, waiting)
                counters[stopped ? "cancelled" : "expired", default: 0] += 1
                condition.unlock()
                return stopped ? .cancelled : .expired
            }
            if !held.contains(endpoint), queues[endpoint]?.first == waiting {
                leave(endpoint, waiting)
                held.insert(endpoint)
                waitedMs = max(0, (time - started) * 1000)
                counters["granted", default: 0] += 1
                counters["waited", default: 0] += 1
                counters["max_wait_ms"] = max(counters["max_wait_ms", default: 0], waitedMs)
                ticket = nil
            } else {
                // A release between the checks above and here is seen by the test just made under this lock.
                _ = condition.wait(until: Date(timeIntervalSinceNow: min(Self.pollInterval, deadline - time)))
            }
            condition.unlock()
        }

        defer {
            condition.lock()
            held.remove(endpoint)
            condition.broadcast()
            condition.unlock()
        }
        return .ran(try body(), waitedMs: waitedMs)
    }

    func snapshot() -> [String: Double] {
        condition.lock()
        defer { condition.unlock() }
        return counters
    }

    /// Clears counters only: dropping a live holder or waiter would let two requests overlap.
    func resetForTesting() {
        condition.lock()
        defer { condition.unlock() }
        counters = Self.zeroCounters
    }

    /// Lets tests order their callers without sleeping and guessing.
    func waiterCountForTesting(endpoint: String) -> Int {
        condition.lock()
        defer { condition.unlock() }
        return queues[endpoint]?.count ?? 0
    }

    /// One helper process listens per origin, so paths and queries must not split the queue.
    static func key(for url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        var host = url.host?.lowercased() ?? ""
        if host.contains(":") { host = "[\(host)]" }
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : 0)
        return "\(scheme)://\(host):\(port)"
    }

    private func count(_ name: String) {
        condition.lock()
        defer { condition.unlock() }
        counters[name, default: 0] += 1
    }

    /// Caller holds the lock. Waking the rest lets the next in line move up at once.
    private func leave(_ endpoint: String, _ ticket: UInt64) {
        queues[endpoint]?.removeAll { $0 == ticket }
        if queues[endpoint]?.isEmpty == true { queues[endpoint] = nil }
        condition.broadcast()
    }
}

extension InferenceLease.Outcome: Sendable where T: Sendable {}
