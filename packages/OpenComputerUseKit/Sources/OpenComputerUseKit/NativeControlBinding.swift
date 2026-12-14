import ApplicationServices
import Foundation

/// A previously observed window is an anchor for a fresh named lookup, never
/// a source of expired element numbers, screenshot coordinates or references.
struct ObservedWindowHistory<Root> {
    private struct Entry {
        let observation: NativeWindowObservation
        let root: Root
        let client: String
        let expires: TimeInterval
    }

    private var entries: [Entry] = []
    private let capacity: Int
    private let lifetime: TimeInterval

    init(capacity: Int = 8, lifetime: TimeInterval = 120) {
        self.capacity = max(1, capacity)
        self.lifetime = max(0, lifetime)
    }

    mutating func observe(_ observation: NativeWindowObservation, root: Root, client: String = ClientScope.current,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        entries.removeAll {
            $0.observation.id == observation.id || $0.expires <= now
                || ($0.observation.app.pid == observation.app.pid && $0.observation.app != observation.app)
        }
        guard observation.app.launchedAt != nil else { return }
        entries.append(Entry(observation: observation, root: root, client: client, expires: now + lifetime))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    func root(for id: CGWindowID, app: TargetedAppIdentity, client: String = ClientScope.current,
              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Root? {
        entries.first {
            $0.expires > now && $0.client == client && $0.observation.matches(windowID: id, app: app)
        }?.root
    }

    mutating func remove(processes: Set<pid_t>) { entries.removeAll { processes.contains($0.observation.app.pid) } }
    mutating func clear() { entries.removeAll() }
}

enum ToggleAssignment {
    static func apply(_ requested: String, role: String?, read: () throws -> Bool?, press: () throws -> AXError,
                      now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                      pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) throws -> DeliveryState {
        let desired: Bool
        switch requested.lowercased() {
        case "yes", "on", "true", "1": desired = true
        case "no", "off", "false", "0": desired = false
        default: throw ComputerUseError.notSent("Choose on or off for this control.")
        }
        try RequestDeadline.check()
        guard let current = try read() else {
            throw ComputerUseError.notSent("Cannot confirm whether this control is on or off. Inspect its state.")
        }
        guard current != desired else { return .notSent }
        guard role != "AXRadioButton" || desired else {
            throw ComputerUseError.notSent("Select another radio option to change this selection.")
        }
        try RequestDeadline.check()
        let result = try press()
        let delivery: DeliveryState = result == .success ? .acknowledged : .outcomeUnknown
        let end = now() + min(0.6, max(0, RequestDeadline.remaining ?? 0.6))
        repeat {
            try RequestDeadline.check(delivery)
            let live = try? read()
            try RequestDeadline.check(delivery)
            if live == desired { return .verified }
            if now() >= end { break }
            pause(min(0.04, max(0, end - now())))
        } while now() <= end
        let reason = "The control did not confirm the requested state. Inspect it before another press."
        if result == .success { throw ComputerUseError.acknowledged(reason) }
        throw ComputerUseError.stateUnavailable(reason)
    }
}
