import CoreFoundation
import Darwin
import Foundation
import OpenComputerUseKit

/// Only the listener holding the owner lock may remove its own socket or a
/// stale socket. A failed handshake says nothing about whether that owner is
/// healthy, busy, or already exiting.
struct AppAgentConnector {
    let path: String
    let appURL: URL
    var deadline: TimeInterval = .infinity
    var cancellation: RequestCancellation?
    var connect: (String) -> AppAgentSocketClient? = AppAgentSocketClient.connect(path:)
    var ownerPresent: (String) throws -> Bool = ownerIsRunning
    var retirementWait: TimeInterval = 3

    private static func ownerIsRunning(_ path: String) throws -> Bool {
        let fd = open(path + ".owner", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        if errno == EWOULDBLOCK { return true }
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }

    private func checkPending() throws {
        if cancellation?.isCancelled == true {
            throw AppAgentRefusal(message: "Request cancelled before dispatch. Nothing was sent.")
        }
        guard AppAgentWire.now < deadline else {
            throw AppAgentRefusal(message: "Request expired before dispatch. Nothing was sent.")
        }
    }

    private func acquireLaunchLock() throws -> Int32 {
        let fd = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let waitUntil = min(deadline, AppAgentWire.now + 12)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard (errno == EWOULDBLOCK || errno == EINTR), AppAgentWire.now < waitUntil,
                  cancellation?.isCancelled != true else {
                close(fd)
                throw AppAgentUnavailable()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return fd
    }

    func obtain(launch: () -> Void) throws -> AppAgentSocketClient {
        try checkPending()
        let lock = try acquireLaunchLock()
        defer { close(lock) }
        try checkPending()
        var reachable = connect(path)
        if reachable == nil {
            // The owner binds after acquiring its lock and unlinks before
            // releasing it. Do not start a second listener in either interval.
            let startingUntil = AppAgentWire.now + 5
            while reachable == nil, try ownerPresent(path) {
                try checkPending()
                guard AppAgentWire.now < startingUntil else { throw AppAgentUnavailable() }
                Thread.sleep(forTimeInterval: 0.05)
                reachable = connect(path)
            }
        }
        if let client = reachable {
            if try client.isCurrentAgent(for: appURL, until: deadline, cancellation: cancellation) { return client }
            // Only a positive identity mismatch and an explicit, idle
            // retirement acknowledgement authorize starting a replacement.
            try checkPending()
            guard try ownerPresent(path), client.requestRetirement(until: deadline, cancellation: cancellation)
            else { throw AppAgentUnavailable() }
            let retiringUntil = AppAgentWire.now + retirementWait
            while true {
                if client.peerClosed, try !ownerPresent(path) { break }
                try checkPending()
                guard AppAgentWire.now < retiringUntil else { throw AppAgentUnavailable() }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }

        try checkPending()
        launch()
        let launchUntil = AppAgentWire.now + 10
        var delay = 0.005
        while AppAgentWire.now < launchUntil {
            try checkPending()
            if let client = connect(path) {
                guard try client.isCurrentAgent(for: appURL, until: deadline, cancellation: cancellation)
                else { throw AppAgentUnavailable() }
                return client
            }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 0.05)
        }
        throw AppAgentUnavailable()
    }
}

struct AppAgentUnavailable: LocalizedError {
    var errorDescription: String? { "GODSPEED is busy, restarting, or could not confirm its identity. Nothing was sent." }
}

extension AppAgentSocketClient {
    func requestRetirement(until deadline: TimeInterval, cancellation: RequestCancellation?) -> Bool {
        guard let reply = try? request(["kind": "terminate"], cancellation: cancellation, timeout: 3, until: deadline),
              let ack = reply["ok"] as? NSNumber, CFGetTypeID(ack) == CFBooleanGetTypeID(),
              ack.boolValue, reply["busy"] == nil else { return false }
        return true
    }

    func isCurrentAgent(
        for appURL: URL, until deadline: TimeInterval = .infinity, cancellation: RequestCancellation? = nil
    ) throws -> Bool {
        guard let response = try? request(["kind": "agentInfo"], cancellation: cancellation, timeout: 3, until: deadline)
        else { throw AppAgentUnavailable() }
        // Read the file, not Bundle's cached dictionary. Long-lived stdio
        // proxies outlive an in-place app replacement.
        let expected = appURL.standardizedFileURL
        guard let data = try? Data(contentsOf: expected.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let expectedID = info["CFBundleIdentifier"] as? String, !expectedID.isEmpty,
              let executable = info["CFBundleExecutable"] as? String, !executable.isEmpty,
              response["bundleIdentifier"] as? String == expectedID,
              response["buildIdentifier"] == nil || response["buildIdentifier"] is String,
              let path = response["bundleURL"] as? String, path.hasPrefix("/"), path.hasSuffix(".app"),
              response["executableURL"] as? String == URL(fileURLWithPath: path)
                  .appendingPathComponent("Contents/MacOS").appendingPathComponent(executable).standardizedFileURL.path,
              let start = response["processStartTime"] as? NSNumber, CFGetTypeID(start) != CFBooleanGetTypeID(),
              start.doubleValue.isFinite, start.doubleValue > 0 else { throw AppAgentUnavailable() }
        if path != expected.path,
           URL(fileURLWithPath: path).resolvingSymlinksInPath().path != expected.resolvingSymlinksInPath().path {
            return false
        }
        let build = info["OpenComputerUseBuildIdentifier"] as? String
        if let build, !build.isEmpty, let running = response["buildIdentifier"] as? String, !running.isEmpty {
            return running == build
        }
        // Older agents do not publish a build ID. Only trust a matching
        // bundle and executable with a verifiable launch time.
        let url = expected.appendingPathComponent("Contents/MacOS").appendingPathComponent(executable)
        guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { throw AppAgentUnavailable() }
        return start.doubleValue + 0.5 >= date.timeIntervalSince1970
    }
}

/// A retirement and the beginning of dispatch must be ordered atomically.
/// Keep requests counted through queueing, inference waits and reply writes,
/// even when there is no active ClientScope.
final class AppAgentActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var retiring = false

    // Two sockets can intentionally use the same MCP client name. Register
    // real turns only, so a reconnect cannot lose a tab to the previous
    // connection's delayed disconnect cleanup.
    private var turns: [String: Int] = [:]

    func openTurn(_ client: String?) {
        let name = ClientScope.sanitized(client)
        lock.withLock { turns[name, default: 0] += 1 }
    }

    /// The last connection to surrender this scope owns disconnect cleanup.
    func releaseTurn(_ client: String?) -> Bool {
        let name = ClientScope.sanitized(client)
        return lock.withLock {
            guard let count = turns[name] else { return false }
            turns[name] = count > 1 ? count - 1 : nil
            return count == 1
        }
    }

    func hasTurn(_ client: String?) -> Bool {
        let name = ClientScope.sanitized(client)
        return lock.withLock { turns[name] != nil }
    }

    func begin() -> Bool {
        lock.withLock {
            guard !retiring else { return false }
            running += 1
            return true
        }
    }

    func end() { lock.withLock { running -= 1 } }

    /// The caller itself is the only allowed active request.
    func retireIfAlone() -> Bool {
        lock.withLock {
            guard !retiring, running == 1, ClientScope.requestsInFlight == 0 else { return false }
            retiring = true
            return true
        }
    }
}
