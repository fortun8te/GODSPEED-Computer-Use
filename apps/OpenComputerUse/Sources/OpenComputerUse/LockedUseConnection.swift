import Darwin
import Foundation
import OpenComputerUseKit
import os

/// One authenticated Broker connection per app-agent client. Only GUI requests
/// acquire a lease; inventory, diagnostics and protocol discovery do not unlock.
final class LockedUseConnection: @unchecked Sendable {
    private let mutex = NSLock()
    private let logger = Logger(subsystem: "dev.opencomputeruse.locked-use", category: "AgentRecovery")
    private let clientSocket: Int32
    private var broker: LockedUseIPCClient?
    private var lease: UUID?
    private var guardian: Process?
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var clientDisconnected = false
    private var inFlight = false
    private var validationLease: UUID?
    private var recoveryProbeStarted = false
    private let recoveryDeadline = LockedUseRecoveryDeadline {
        // Exit our own automation agent, not the Guardian/watchdog or a user
        // application. Root still requires observed lock and unlock-work drain
        // before either shield can be released.
        fputs("Locked Use recovery deadline expired; stopping automation agent.\n", stderr)
        _exit(70)
    }

    init(clientSocket: Int32) {
        self.clientSocket = dup(clientSocket)
        if self.clientSocket >= 0 { _ = fcntl(self.clientSocket, F_SETFD, FD_CLOEXEC) }
    }
    deinit { if clientSocket >= 0 { Darwin.close(clientSocket) } }

    func perform<T>(_ body: () throws -> T) throws -> T {
        try RequestCancellation.check(delivery: .notSent)
        let session = LockedUseSession.current()
        guard session.state != .unavailable else {
            throw ComputerUseError.stateUnavailable("No completed GUI session for the current console user is available. Sign in normally before using Godspeed.")
        }
        mutex.lock(); let needsRecovery = stopped && lease == nil; mutex.unlock()
        if session.state == .unlocked, needsRecovery || FileManager.default.fileExists(atPath: LockedUseIPCEndpoint.observer.path) {
            _ = try observeManualUnlock()
        }
        if session.state == .locked {
            try acquire(session: session)
        }
        mutex.lock()
        guard !stopped && !clientDisconnected else { mutex.unlock(); throw ComputerUseError.stateUnavailable("Locked Use stopped. Unlock the Mac normally before starting another session.") }
        let scoped = lease != nil
        // The lease can end between acquire() and here (the poll saw the Mac relock). A locked session must
        // never run unvalidated, so do not fall through to an unscoped run.
        guard scoped || session.state != .locked else { mutex.unlock(); throw ComputerUseError.stateUnavailable("Locked Use stopped before this GUI action.") }
        inFlight = true
        mutex.unlock()
        defer {
            mutex.lock(); inFlight = false; let drain = stopped; mutex.unlock()
            if drain { acknowledgeDrain() }
        }
        if scoped {
            return try LockedUseActionScope.withValidator({ [self] in try validateAction() }) {
                try withBrowserDesktopValidation(body)
            }
        }
        return try withBrowserDesktopValidation(body)
    }

    enum ParallelReadFallback: Error { case needsExclusive }

    /// Shared admission is only for an unlocked session without a lease or recovery.
    /// The shared path never attempts recovery or starts a lease.
    func performParallelBrowserOperation<T>(_ body: () throws -> T) throws -> T {
        guard Self.parallelBrowserReadSessionIsClear() else { throw ParallelReadFallback.needsExclusive }
        let entered = mutex.withLock {
            guard lease == nil, !stopped, !clientDisconnected, !inFlight else { return false }
            inFlight = true
            return true
        }
        guard entered else { throw ParallelReadFallback.needsExclusive }
        defer { mutex.withLock { inFlight = false } }
        try validateParallelBrowserOperation()
        return try body()
    }

    /// Recheck at the transport boundary, including on peek workers. A relock after
    /// admission stops the request and never restarts a partially executed call.
    func validateParallelBrowserOperation() throws {
        guard Self.parallelBrowserReadSessionIsClear(),
              mutex.withLock({ !stopped && !clientDisconnected && lease == nil && inFlight }) else {
            throw ComputerUseError.stateUnavailable("The Mac session changed during this read. Look at the tab or window again before retrying.")
        }
    }

    private static func parallelBrowserReadSessionIsClear() -> Bool {
        LockedUseSession.current().state == .unlocked
            && !FileManager.default.fileExists(atPath: LockedUseIPCEndpoint.observer.path)
    }

    private func acquire(session: LockedUseSession, recoveryProbe: Bool = false) throws {
        guard LockedUseDiagnostics.currentBundlePluginVersion != nil else {
            throw ComputerUseError.stateUnavailable("The Mac is locked. " + LockedUseDiagnostics.unpackagedMessage)
        }
        mutex.lock(); let existing = lease; let denied = stopped || clientDisconnected; mutex.unlock()
        if existing != nil || denied { try validateAction(); return }
        guard let requirement = try? LockedUseSigningIdentity.brokerRequirement() else {
            throw ComputerUseError.stateUnavailable("This app has no approved signing identity for Locked Use. Unlock the Mac normally before using it.")
        }
        let connection: LockedUseIPCClient
        do {
            connection = try LockedUseIPCClient(endpoint: .agent,
                brokerRequirement: requirement, clientSocket: clientSocket)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ECONNREFUSED {
            throw ComputerUseError.stateUnavailable("The Mac is locked and Locked Use is unavailable. Unlock normally or check Locked Use in settings.")
        }
        let reply = try connection.request(.init(operation: recoveryProbe ? .beginRecoveryProbe : .begin, session: session))
        let now = ProcessInfo.processInfo.systemUptime
        let startupDeadline = reply.startupDeadline ?? now + LockedUseStateMachine.unlockTimeout
        guard reply.result != .denied, reply.phase == .preparing,
              startupDeadline.isFinite, startupDeadline > now,
              startupDeadline <= now + LockedUseStateMachine.validationUnlockTimeout,
              let lease = reply.leaseID, let token = reply.token else {
            connection.close()
            throw ComputerUseError.stateUnavailable("Locked Use is unavailable. Enable and validate it in Open Computer Use settings.")
        }
        mutex.lock(); broker = connection; self.lease = lease; let disconnected = clientDisconnected; mutex.unlock()
        if recoveryProbe { mutex.lock(); recoveryProbeStarted = true; mutex.unlock() }
        // Follow the authenticated root's bounded deadline, plus its existing
        // two-second RPC budget for stop/drain. The client cannot extend it.
        recoveryDeadline.arm(after: startupDeadline - now + 2)
        do {
            guard !disconnected else { throw ComputerUseError.stateUnavailable("Computer Use client disconnected during lease acquisition.") }
            let child = Process()
            // The installer fixes this location; caller arguments cannot select
            // another guardian or executable while holding a capability.
            child.executableURL = URL(fileURLWithPath: "/Library/Application Support/OpenComputerUse/LockedUse/OCU Guardian.app/Contents/MacOS/OCUGuardian")
            child.arguments = ["--broker-guardian"]
            let input = Pipe()
            child.standardInput = input
            let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/OpenComputerUse/LockedUse", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let logURL = directory.appendingPathComponent(UUID().uuidString + ".jsonl")
            let logFD = open(logURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard logFD >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let log = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)
            defer { try? log.close() }
            child.standardOutput = log
            child.standardError = FileHandle.nullDevice
            try child.run()
            guardian = child
            try input.fileHandleForWriting.write(contentsOf: LockedUseIPCFrame.encode(LockedUseGuardianBootstrap(leaseID: lease, token: token, startupDeadline: startupDeadline)))
            try input.fileHandleForWriting.close()
            startPolling()
            let deadline = startupDeadline
            while ProcessInfo.processInfo.systemUptime < deadline {
                try RequestCancellation.check(delivery: .notSent)
                let status = try connection.request(.init(operation: .status, leaseID: lease, session: .current()))
                receive(status)
                if status.result == .active { recoveryDeadline.cancel(); return }
                if status.result == .denied || status.phase == .relocking || status.phase == .awaitingManualUnlock || !child.isRunning { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            throw ComputerUseError.stateUnavailable("Locked Use could not observe a protected GUI session becoming unlocked.")
        } catch { end(); throw error }
    }

    private func validateAction() throws {
        mutex.lock(); let connection = broker; let lease = lease; let denied = stopped || clientDisconnected; mutex.unlock()
        guard !denied, let connection, let lease else {
            throw ComputerUseError.stateUnavailable("Locked Use lease is no longer active.")
        }
        let reply = try connection.request(.init(operation: .action, leaseID: lease, session: .current()))
        receive(reply)
        guard reply.result == .active else { throw ComputerUseError.stateUnavailable("Locked Use stopped before this GUI action.") }
    }

    /// Exercise real dual-guard cleanup without allowing a single unlock. The
    /// installed validation Broker rejects this mode in a production profile.
    func validateRecovery() throws -> Bool {
        let session = LockedUseSession.current()
        guard session.state == .locked else { throw ComputerUseError.stateUnavailable("Recovery probe requires a locked session") }
        mutex.lock(); recoveryProbeStarted = false; mutex.unlock()
        do { try acquire(session: session, recoveryProbe: true) }
        catch { logger.notice("recoveryProbeAcquireEnded") }
        mutex.lock(); let started = recoveryProbeStarted; mutex.unlock()
        guard started else { throw ComputerUseError.stateUnavailable("Recovery probe was not admitted") }
        let observer = try LockedUseIPCClient(endpoint: .observer, brokerRequirement: LockedUseSigningIdentity.brokerRequirement())
        defer { observer.close() }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            let reply = try observer.request(.init(operation: .status, session: .current()))
            if reply.phase == .awaitingManualUnlock, reply.guardsReleased == true,
               reply.recoveryProbePrepared == true,
               LockedUseSession.current() == session { return true }
            if reply.phase == .awaitingManualUnlock, reply.guardsReleased == true {
                throw ComputerUseError.stateUnavailable("Recovery probe stopped before both guards became ready")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw ComputerUseError.stateUnavailable("Recovery probe did not observe both guards released")
    }

    /// A fresh CLI connection still has to report an actual normal unlock.
    /// Wall-clock waiting or merely creating a new client cannot reset the
    /// Broker's failed locked episode.
    func observeManualUnlock() throws -> Bool {
        let session = LockedUseSession.current()
        guard session.state == .unlocked else { return false }
        let observer = try LockedUseIPCClient(endpoint: .observer, brokerRequirement: LockedUseSigningIdentity.brokerRequirement())
        defer { observer.close() }
        let reply = try observer.request(.init(operation: .status, session: session))
        if reply.phase == .idle {
            mutex.lock(); if lease == nil { stopped = false }; mutex.unlock()
        }
        return reply.phase == .idle && reply.guardsReleased == true
    }

    func protectionReleased() throws -> Bool {
        let observer = try LockedUseIPCClient(endpoint: .observer, brokerRequirement: LockedUseSigningIdentity.brokerRequirement())
        defer { observer.close() }
        let reply = try observer.request(.init(operation: .status, session: .current()))
        return reply.guardsReleased == true && (reply.phase == .idle || reply.phase == .awaitingManualUnlock)
    }

    func recordValidation(manual: Bool = false) throws {
        mutex.lock(); let lease = manual ? validationLease : lease; mutex.unlock()
        guard let lease else { throw ComputerUseError.stateUnavailable("No native validation lease.") }
        if manual {
            let connection = try LockedUseIPCClient(endpoint: .agent, brokerRequirement: LockedUseSigningIdentity.brokerRequirement(), clientSocket: clientSocket)
            defer { connection.close() }
            let reply = try connection.request(.init(operation: .validationManual, leaseID: lease, session: .current()))
            guard reply.result != .denied else { throw ComputerUseError.stateUnavailable("Validation manual-unlock confirmation denied.") }
        } else {
            try validateAction()
            mutex.lock(); let connection = broker; mutex.unlock()
            let reply = try connection?.request(.init(operation: .validationPassed, leaseID: lease))
            guard reply?.result != .denied, reply != nil else { throw ComputerUseError.stateUnavailable("Validation evidence denied.") }
            mutex.lock(); validationLease = lease; mutex.unlock()
        }
    }

    func end(disconnecting: Bool = false) {
        mutex.lock()
        // Keep a stop that is still pending (the Mac relocked and the user has not unlocked yet).
        stopped = stopped || lease != nil
        clientDisconnected = clientDisconnected || disconnecting
        let connection = broker; let lease = lease; let drain = !inFlight
        mutex.unlock()
        if lease != nil { recoveryDeadline.arm(after: 5) }
        if let connection, let lease {
            if let reply = try? connection.request(.init(operation: .end, leaseID: lease, stopReason: disconnecting ? .disconnected : .turnEnded)) { receive(reply) }
            if drain { acknowledgeDrain() }
        }
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ocu.locked-use.connection"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(200))
        timer.setEventHandler { [self] in
            mutex.lock(); let connection = broker; let lease = lease; mutex.unlock()
            guard let lease else { return }
            do {
                let active: LockedUseIPCClient
                if let connection { active = connection }
                else {
                    let candidate = try LockedUseIPCClient(endpoint: .agent, brokerRequirement: LockedUseSigningIdentity.brokerRequirement(), clientSocket: clientSocket)
                    let hello = try candidate.request(.init(operation: .ownerRecoveryHello, leaseID: lease, session: .current()))
                    guard hello.result != .denied else { candidate.close(); throw ComputerUseError.stateUnavailable("Broker recovery denied") }
                    mutex.lock(); broker = candidate; mutex.unlock()
                    active = candidate
                }
                let reply = try active.request(.init(operation: .status, leaseID: lease, session: .current()))
                receive(reply)
                mutex.lock(); let drain = stopped && !inFlight; mutex.unlock()
                if drain { acknowledgeDrain() }
            } catch {
                logger.error("brokerPollingFailed recoveryDeadlineArmed=true")
                recoveryDeadline.arm(after: 5)
                mutex.lock(); stopped = true; let failed = broker; broker = nil; mutex.unlock()
                failed?.close()
                // Guardian independently observes Broker failure and relocks.
                // Do not kill it, its watchdog, or its shields on IPC failure.
            }
        }
        mutex.lock(); self.timer = timer; mutex.unlock()
        timer.resume()
    }

    private func receive(_ reply: LockedUseIPCReply) {
        mutex.lock(); defer { mutex.unlock() }
        if reply.effects.contains("stopActions") || reply.phase == .relocking {
            stopped = true
            recoveryDeadline.arm(after: 5)
        }
        if reply.phase == .idle || reply.phase == .awaitingManualUnlock {
            recoveryDeadline.cancel()
            timer?.cancel(); timer = nil
            // This acknowledgment follows Guardian's lock observation and drain.
            lease = nil
            if reply.phase == .idle { stopped = false }
            broker?.close(); broker = nil
        }
    }

    private func acknowledgeDrain() {
        mutex.lock(); let connection = broker; let lease = lease; mutex.unlock()
        guard let connection, let lease else {
            logger.notice("actionDrainDeferred brokerAvailable=\(connection != nil, privacy: .public) leaseAvailable=\(lease != nil, privacy: .public)")
            return
        }
        logger.notice("actionDrainSubmitting")
        do {
            let reply = try connection.request(.init(operation: .quiesced, leaseID: lease))
            logger.notice("actionDrainReply phase=\(reply.phase.rawValue, privacy: .public) denied=\(reply.result == .denied, privacy: .public)")
            receive(reply)
        } catch {
            logger.error("actionDrainRPCFailed recoveryDeadlinePending=true")
        }
    }
}
