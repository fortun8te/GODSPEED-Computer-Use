import AppKit
import CoreFoundation
import Darwin
import Foundation
import OpenComputerUseKit

private let appAgentCommand = "__open-computer-use-app-agent"
private let appAgentDisableEnvironmentKey = "OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY"
private let appAgentProcessStartDate = Date()
private let appAgentLaunchEnvironment = ProcessInfo.processInfo.environment
private let appAgentBuildIdentifier = Bundle.main.object(forInfoDictionaryKey: "OpenComputerUseBuildIdentifier") as? String ?? ""

enum MacOSAppAgentProxy {
    static func isAgentInvocation(arguments: [String]) -> Bool {
        arguments.first == appAgentCommand
    }

    @MainActor
    static func runAgent(arguments: [String]) throws {
        guard arguments.count == 2 else {
            throw OpenComputerUseCLIError(message: "\(appAgentCommand) requires a socket path")
        }

        // Swift globals initialize lazily. Capture both before the first request
        // so a later agentInfo call cannot mistake an old process for a rebuild.
        _ = appAgentProcessStartDate
        _ = appAgentLaunchEnvironment
        _ = appAgentBuildIdentifier
        try MacOSAppAgentRuntime.run(socketPath: arguments[1])
    }

    static func shouldProxy(command: OpenComputerUseCLICommand) -> Bool {
        shouldUseMacOSAppAgentProxy(
            command: command,
            proxyDisabled: proxyDisabled,
            appBundleAvailable: PermissionSupport.currentAppBundleURL() != nil,
            runningFromLaunchServicesAppInstance: isRunningFromLaunchServicesAppInstance
        )
    }

    @MainActor
    static func runProxy(command: OpenComputerUseCLICommand, arguments: [String]) throws -> Int32 {
        let socketPath = defaultSocketPath()
        switch command {
        case .mcp:
            proxyMCP(socketPath: socketPath)
            return EXIT_SUCCESS
        default:
            let deadline = AppAgentWire.now + AppAgentSocketClient.responseTimeout
            let client = try connectOrLaunchAgent(socketPath: socketPath, deadline: deadline)
            let response = try sendCLIRequest(arguments: arguments, client: client, deadline: deadline)
            if !response.stdout.isEmpty {
                FileHandle.standardOutput.write(Data(response.stdout.utf8))
            }
            if !response.stderr.isEmpty {
                FileHandle.standardError.write(Data(response.stderr.utf8))
            }
            return response.exitCode
        }
    }

    private static var proxyDisabled: Bool {
        let value = ProcessInfo.processInfo.environment[appAgentDisableEnvironmentKey]?.lowercased()
        return value == "1" || value == "true" || value == "yes" || value == "on"
    }

    private static var isRunningFromOpenComputerUseAppBundle: Bool {
        Bundle.main.bundleURL.standardizedFileURL.pathExtension == "app"
            && PermissionSupport.isOpenComputerUseBundleIdentifier(Bundle.main.bundleIdentifier)
    }

    private static var isRunningFromLaunchServicesAppInstance: Bool {
        isRunningFromOpenComputerUseAppBundle && getppid() == 1
    }

    private static func defaultSocketPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(
                openComputerUseAppAgentSocketFileName(
                    namespace: ProcessInfo.processInfo.environment[openComputerUseAppAgentSocketNamespaceEnvironmentKey]
                )
            )
            .standardizedFileURL
            .path
    }

    @MainActor
    private static func connectOrLaunchAgent(
        socketPath: String, deadline: TimeInterval, cancellation: RequestCancellation? = nil
    ) throws -> AppAgentSocketClient {
        guard let appURL = PermissionSupport.currentAppBundleURL() else {
            throw OpenComputerUseCLIError(message: "Unable to locate Open Computer Use.app for app-scoped macOS permissions.")
        }

        let connector = AppAgentConnector(path: socketPath, appURL: appURL, deadline: deadline, cancellation: cancellation)
        return try connector.obtain {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = [appAgentCommand, socketPath]
            configuration.activates = false
            configuration.hides = true
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, _ in }
        }
    }

    @MainActor
    private static func proxyMCP(socketPath: String) {
        var client: AppAgentSocketClient?
        var environment = proxiedEnvironment(mcpSession: UUID())
        var canIdentifyClient = environment[cursorNameEnvironmentKey] == nil
        let requests = MCPRequestStream()
        let output = MCPLineWriter()
        Thread.detachNewThread {
            let input = AppAgentFrameReader(STDIN_FILENO)
            defer { requests.disconnect() }
            while let line = try? input.readLine() {
                let keepReading = autoreleasepool { requests.receiveRPCLine(line, reply: output.writeLine) }
                if !keepReading { break }
            }
        }
        while let request = requests.next() {
            autoreleasepool {
                let line = request.line
                if canIdentifyClient {
                    canIdentifyClient = false
                    environment = addingCursorClientName(to: environment, initializeLine: line)
                }
                let deadline = request.enqueuedAt + AppAgentSocketClient.responseTimeout
                let reply = forward(
                    line: line, token: request.cancellation, environment: environment, client: &client, deadline: deadline
                ) {
                    try connectOrLaunchAgent(socketPath: socketPath, deadline: deadline, cancellation: request.cancellation)
                }
                if let reply { output.writeLine(reply) }
            }
        }
    }

    /// Reconnect only before dispatch. A failure during an action becomes
    /// one correlated error. Never resubmit the action on a new socket.
    static func forward(
        line: String, token: RequestCancellation, environment: [String: String],
        client: inout AppAgentSocketClient?, deadline: TimeInterval = AppAgentWire.now + AppAgentSocketClient.responseTimeout,
        connect: () throws -> AppAgentSocketClient
    ) -> String? {
        let id = jsonRPCRequestID(line)
        func failure(_ message: String, _ delivery: DeliveryState) -> String? {
            guard let id else { return nil }
            let reply = mcpFailureReply(id: id, message: message, delivery: delivery)
            guard let data = try? JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        guard !token.isCancelled else { return failure("Request cancelled before dispatch. No steps ran.", .notSent) }
        guard deadline > AppAgentWire.now else { return failure("Request expired in the queue. Nothing was sent.", .notSent) }
        if client == nil || client?.needsReconnect == true || client?.peerClosed == true {
            client = nil
            do { client = try connect() }
            catch { return failure(error.localizedDescription, .notSent) }
        }
        guard let client else { return failure(AppAgentUnavailable().localizedDescription, .notSent) }
        do {
            let response = try client.request(
                ["kind": "mcp", "line": line, "environment": environment], cancellation: token, rpcID: id,
                until: deadline
            )
            return response["response"] as? String
        } catch let cancelled as RequestCancellation.Cancelled {
            let message = cancelled.deliveryState == .notSent
                ? "Request cancelled before dispatch. No steps ran."
                : "Request cancelled while communicating with the app agent. Inspect the current state before retrying."
            return failure(message, cancelled.deliveryState)
        } catch let refusal as AppAgentRefusal {
            return failure(refusal.localizedDescription, .notSent)
        } catch { return failure(error.localizedDescription, .outcomeUnknown) }
    }

    /// Use a fixed product label for recognized MCP clients. Unknown client
    /// metadata stays private and falls back to a numbered cursor.
    static func knownCursorClientName(initializeLine line: String) -> String? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              message["method"] as? String == "initialize",
              let params = message["params"] as? [String: Any],
              let clientInfo = params["clientInfo"] as? [String: Any],
              let name = clientInfo["name"] as? String else { return nil }
        switch name.lowercased() {
        case "codex", "codex-cli", "codex-mcp-client", "codex-tui": return "Codex"
        case "claude-code": return "Claude Code"
        case "claude-ai", "claude-desktop": return "Claude"
        case "cursor", "cursor-vscode": return "Cursor"
        case "opencode": return "OpenCode"
        case "pure", "pure-harness": return "PURE"
        case "t3", "t3-code": return "T3"
        default: return nil
        }
    }

    /// Inferred client identity is a fallback, not an explicit preference. Keeping it separate
    /// lets a saved nickname take effect on the next request without reconnecting the proxy.
    static func addingCursorClientName(to environment: [String: String], initializeLine: String) -> [String: String] {
        var result = environment
        result[cursorClientNameEnvironmentKey] = knownCursorClientName(initializeLine: initializeLine)
        return result
    }

    static func mcpFailureReply(id: Any, message: String, delivery: DeliveryState) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": message, "data": delivery.metadata]]
    }

    /// The `id` of a JSON-RPC request line; nil for a notification (no id, no reply expected).
    private static func jsonRPCRequestID(_ line: String) -> Any? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let id = object["id"], !(id is NSNull)
        else {
            return nil
        }
        return id
    }

    private static func sendCLIRequest(
        arguments: [String], client: AppAgentSocketClient, deadline: TimeInterval
    ) throws -> CLIProxyResponse {
        let response = try client.request([
            "kind": "cli",
            "arguments": resolvingOpenComputerUseCallFilePaths(arguments),
            "environment": proxiedEnvironment(),
        ], until: deadline)

        return CLIProxyResponse(
            stdout: response["stdout"] as? String ?? "",
            stderr: response["stderr"] as? String ?? "",
            exitCode: Int32(clamping: response["exitCode"] as? Int ?? 1)
        )
    }

    static func proxyClientID(explicit: String?, mcpSession: UUID?, parentProcessID: pid_t) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        if let mcpSession { return "m" + mcpSession.uuidString.lowercased() }
        return "p\(parentProcessID)"
    }

    private static func proxiedEnvironment(mcpSession: UUID? = nil) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            key.hasPrefix("OPEN_COMPUTER_USE_")
        }
        // A proxy keeps its identity across socket reconnects. CLI calls use their
        // parent so a sequence of separate calls can share the observed state.
        environment[clientEnvironmentKey] = proxyClientID(
            explicit: environment[clientEnvironmentKey], mcpSession: mcpSession, parentProcessID: getppid()
        )
        if let url = try? OCUConfiguration.fileURL(environment: OCUConfiguration.environment) {
            environment["OPEN_COMPUTER_USE_CONFIG_FILE"] = url.path
        }
        return environment
    }
}

private struct CLIProxyResponse {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

@MainActor
private final class MacOSAppAgentRuntime: NSObject, NSApplicationDelegate {
    private let socketPath: String
    private var listener: AppAgentSocketListener?
    private var turnEndedObserver: NSObjectProtocol?

    private init(socketPath: String) {
        self.socketPath = socketPath
    }

    static func run(socketPath: String) throws {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        let delegate = MacOSAppAgentRuntime(socketPath: socketPath)
        application.delegate = delegate
        application.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        turnEndedObserver = DistributedNotificationCenter.default().addObserver(
            forName: openComputerUseTurnEndedNotificationName,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                // This legacy notification is unscoped. Let cursors reach their own idle deadlines
                // when several clients are active, so one turn cannot hide another client's work.
                guard ClientScope.activeCount() <= 1 else { return }
                resetOpenComputerUseBackgroundWindowState()
                resetOpenComputerUseVisualCursor()
            }
        }

        // Lazily initialize the visual cursor overlay on first pointer motion rather than
        // prewarming a full-screen Retina IOSurface/CVDisplayLink for text-only sessions.
        let idle = AgentIdleClock(idleLimit: AgentIdlePolicy.configuredIdleExitSeconds()) {
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }

        do {
            let listener = try AppAgentSocketListener(path: socketPath, idle: idle)
            self.listener = listener
            listener.start()
        } catch {
            writeAgentError(error)
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        resetOpenComputerUseBackgroundWindowState()
        if let turnEndedObserver {
            DistributedNotificationCenter.default().removeObserver(turnEndedObserver)
        }
        listener?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func writeAgentError(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

/// Arms one deadline while no clients are connected. The lock orders disarm, rearm and expiry
/// against socket admissions so an expired deadline cannot stop a newly active agent.
final class AgentIdleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: AgentIdleTimer
    private let source = DispatchSource.makeTimerSource(queue: .main)

    init(idleLimit: TimeInterval, onExit: @escaping @Sendable () -> Void) {
        timer = AgentIdleTimer(idleLimit: idleLimit, now: ProcessInfo.processInfo.systemUptime)
        schedule(now: ProcessInfo.processInfo.systemUptime)
        source.setEventHandler { [weak self] in
            if self?.expire() == true { onExit() }
        }
        source.resume()
    }

    deinit { source.cancel() }

    /// False when the agent is exiting; the caller closes the connection.
    func clientConnected() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard timer.connectedClients < AppAgentAdmission.connectionLimit,
              timer.clientConnected() else { return false }
        if timer.connectedClients == 1 { source.schedule(deadline: .distantFuture) }
        return true
    }

    func clientDisconnected() {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        timer.clientDisconnected(now: now)
        if timer.connectedClients == 0 { schedule(now: now) }
    }

    private func expire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if timer.shouldExit(now: now) { return true }
        schedule(now: now)
        return false
    }

    private func schedule(now: TimeInterval) {
        guard let delay = timer.nextExitDelay(now: now) else {
            source.schedule(deadline: .distantFuture)
            return
        }
        source.schedule(deadline: .now() + min(delay, 31_536_000), leeway: .milliseconds(500))
    }
}

final class AppAgentSocketListener: @unchecked Sendable {
    private let path: String
    private let socketFD: Int32
    private let idle: AgentIdleClock
    private let activity = AppAgentActivity()
    private let state = NSLock()
    private var stopped = false
    private var running: Bool { state.withLock { !stopped } }
    /// Exclusive lock on `<socket>.owner`, held until this process exits. Two agents starting together cannot both
    /// bind the path: the second finds the lock taken and exits, instead of replacing the first one's socket.
    private let ownerLock: FileHandle

    init(path: String, idle: AgentIdleClock) throws {
        self.path = path
        self.idle = idle
        let owner = open(path + ".owner", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard owner >= 0, flock(owner, LOCK_EX | LOCK_NB) == 0 else {
            if owner >= 0 { close(owner) }
            throw OpenComputerUseCLIError(message: "An app agent is already running on \(path).")
        }
        var bound = false
        ownerLock = FileHandle(fileDescriptor: owner, closeOnDealloc: true)
        // Never take the socket from an app agent that is alive and answering.
        if let live = AppAgentSocketClient.connect(path: path) {
            _ = live
            throw OpenComputerUseCLIError(message: "An app agent is already running on \(path).")
        }
        // The lifetime lock proves ownership of a stale socket only.
        // Leave any other filesystem entry at this name alone.
        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFSOCK, existing.st_uid == geteuid(), unlink(path) == 0 else {
                throw OpenComputerUseCLIError(message: "Cannot safely replace the existing app agent socket.")
            }
        } else if errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        _ = fcntl(socketFD, F_SETFD, FD_CLOEXEC)
        defer { if !bound { close(socketFD) } }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        try withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            try pointer.withMemoryRebound(to: CChar.self, capacity: pathCapacity) { buffer in
                let bytes = Array(path.utf8)
                guard bytes.count < pathCapacity else {
                    throw OpenComputerUseCLIError(message: "Socket path is too long: \(path)")
                }
                for index in 0..<bytes.count {
                    buffer[index] = CChar(bitPattern: bytes[index])
                }
                buffer[bytes.count] = 0
            }
        }

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        guard chmod(path, mode_t(S_IRUSR | S_IWUSR)) == 0, listen(socketFD, 16) == 0 else {
            let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
            unlink(path)
            throw failure
        }
        var info = stat()
        if lstat(path, &info) == 0 { boundInode = info.st_ino }
        bound = true
    }

    /// The socket file this agent made; `stop` removes the path only while it is still that file.
    private var boundInode: ino_t = 0

    func start() {
        Thread.detachNewThread {
            self.acceptLoop()
        }
    }

    func stop() {
        guard state.withLock({ if stopped { return false }; stopped = true; return true }) else { return }
        shutdown(socketFD, SHUT_RDWR)
        close(socketFD)
        var info = stat()
        if lstat(path, &info) == 0, info.st_ino == boundInode { unlink(path) }
        // Keep the owner lock until process exit, after outstanding clients
        // have seen EOF. Invoked at applicationWillTerminate.
    }

    private func acceptLoop() {
        while running {
            let clientFD = accept(socketFD, nil, nil)
            guard clientFD >= 0 else {
                if running {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                continue
            }

            // Refused while exiting or at capacity. An incomplete handshake
            // never gives the caller permission to retire this listener.
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            guard running, idle.clientConnected() else {
                close(clientFD)
                continue
            }
            Thread.detachNewThread {
                defer { self.idle.clientDisconnected() }
                AppAgentConnection(fileDescriptor: clientFD, activity: self.activity).run()
            }
        }
    }
}

final class AppAgentConnection: @unchecked Sendable {
    private let channel: AppAgentChannel
    private let activity: AppAgentActivity
    private var server: StdioMCPServer?
    private let lockedUse: LockedUseConnection
    private var keychainProbe: LockedUseKeychainProbe?
    private var client: String?
    private var browserEnvironment: [String: String]?
    private var requiresCleanup = false
    private var retiring = false

    init(fileDescriptor: Int32, activity: AppAgentActivity) {
        channel = AppAgentChannel(owning: fileDescriptor, readLimit: AppAgentWire.requestLimit)
        self.activity = activity
        lockedUse = LockedUseConnection(clientSocket: fileDescriptor)
    }

    func run() {
        let requests = MCPRequestStream()
        Thread.detachNewThread { [channel, lockedUse] in
            channel.readRequests(into: requests)
            lockedUse.end(disconnecting: true)
        }
        defer {
            if let probe = keychainProbe { keychainProbe = nil; LockedUseDeferredCleanup.shared.retainIfNeeded(probe) }
            server?.flushTrajectory()
            // CLI, health probes and handshake-only sessions own no turn.
            // They cannot detach tabs or queue a writer behind active work.
            if requiresCleanup, activity.releaseTurn(client), let server, activity.begin() {
                defer { activity.end() }
                try? AppAgentAdmission.shared.withAdmission(.exclusive) {
                    // A reconnect can acquire the same identity while we
                    // wait for another client's desktop action to finish.
                    guard !activity.hasTurn(client) else { return }
                    ClientScope.with(client) {
                        if let browserEnvironment {
                            AppAgentEnvironment.withConfiguration(browserEnvironment) { server.endSession() }
                        } else { server.endSession() }
                    }
                }
            }
        }

        while let request = requests.next() {
            guard activity.begin() else {
                channel.reply(["error": "GODSPEED is restarting. Nothing was sent.", "notSent": true])
                break
            }
            defer { activity.end() }
            autoreleasepool {
                let response = RequestCancellation.$current.withValue(request.cancellation) {
                    handle(requestLine: request.line)
                }
                channel.reply(OperationRestartNotice.attach(to: response, requestLine: request.line))
            }
            if retiring {
                // Commit the acknowledgement before the main thread exits.
                Task { @MainActor in NSApp.terminate(nil) }
                break
            }
        }
    }

    private func handle(requestLine: String) -> [String: Any] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        func admissionMs() -> Double { (ProcessInfo.processInfo.systemUptime - startedAt) * 1000 }
        func dispatch(_ request: [String: Any], kind: String) throws -> [String: Any] {
            switch kind {
            case "agentInfo":
                return [
                    "bundleIdentifier": Bundle.main.bundleIdentifier ?? "",
                    "bundleURL": Bundle.main.bundleURL.standardizedFileURL.path,
                    "executableURL": Bundle.main.executableURL?.standardizedFileURL.path ?? "",
                    "processStartTime": appAgentProcessStartDate.timeIntervalSince1970,
                    "buildIdentifier": appAgentBuildIdentifier,
                ]
            case "terminate":
                guard activity.retireIfAlone() else { return ["ok": false, "busy": true] }
                retiring = true
                return ["ok": true]
            case "mcp":
                let line = request["line"] as? String ?? ""
                let environment = request["environment"] as? [String: String] ?? [:]
                let offered = environment[clientEnvironmentKey] ?? client
                if server != nil, ClientScope.sanitized(offered) != ClientScope.sanitized(client) {
                    throw AppAgentRefusal(message: "This connection belongs to another client. Nothing was sent.")
                }
                client = offered
                let browserEnvironment = AppAgentEnvironment.effectiveEnvironment(environment)
                // Record settings belong to this MCP connection, not to the shared agent's launch environment.
                let server = self.server ?? StdioMCPServer(trajectoryEnvironment: environment, recordOperations: true)
                self.server = server
                // Handshake and listing never wait behind another agent's running tool call: a slow call
                // used to hold the lock, so the next session's initialize timed out and it started with no tools.
                let payload = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                if let method = payload?["method"] as? String,
                   ["initialize", "notifications/initialized", "tools/list", "ping", "resources/list", "prompts/list"].contains(method) {
                    let response = server.handle(line: line, toolListingEnvironment: browserEnvironment,
                                                 additionalTools: [AppAgentNativeGroup.definition])
                    return ["response": response ?? NSNull()]
                }
                // list_apps only reads running apps and Spotlight. It must not queue behind a long desktop or
                // browser call: a wedged exclusive holder used to make it fail with "app agent is busy" after 45 s.
                if let payload, AppAgentDiscovery.accepts(payload) {
                    let response = ClientScope.with(client) {
                        server.handle(line: line, admissionMs: admissionMs())
                    }
                    return ["response": response ?? NSNull()]
                }
                if !requiresCleanup {
                    activity.openTurn(client)
                    requiresCleanup = true
                }
                self.browserEnvironment = browserEnvironment
                if payload?["method"] as? String == "tools/call",
                   let params = payload?["params"] as? [String: Any],
                   params["name"] as? String == AppAgentNativeGroup.name {
                    let id = payload?["id"] ?? NSNull()
                    do {
                        let response = try AppAgentNativeGroup.run(
                            arguments: params["arguments"] as? [String: Any] ?? [:], id: id,
                            client: client, environment: browserEnvironment, lockedUse: lockedUse
                        )
                        return ["response": response]
                    } catch {
                        let message = error is LockedUseConnection.ParallelReadFallback
                            ? "Parallel batches require an unlocked Mac session without Locked Use."
                            : error.localizedDescription
                        let reply = MacOSAppAgentProxy.mcpFailureReply(id: id, message: message, delivery: .notSent)
                        let data = try JSONSerialization.data(withJSONObject: reply)
                        return ["response": String(decoding: data, as: UTF8.self)]
                    }
                }
                let admission = AppAgentAdmission.shared
                let nativeTarget = payload.flatMap(AppAgentNativeBatch.target)
                if let payload, let client, !client.isEmpty,
                   let mode = AppAgentBrowserRead.mode(payload, client: ClientScope.sanitized(client),
                                                       allowWrites: admission.parallelTabWrites)
                    ?? AppAgentNativeRead.mode(payload, client: ClientScope.sanitized(client))
                    ?? nativeTarget.map({ .nativeBatch(client: ClientScope.sanitized(client), pid: $0.pid) }) {
                    do {
                        let response = try admission.withAdmission(mode) {
                            try ClientScope.with(client) { [lockedUse] in
                                try lockedUse.performParallelBrowserOperation {
                                    try AppAgentEnvironment.withConfiguration(
                                        browserEnvironment,
                                        validate: { try lockedUse.validateParallelBrowserOperation() }
                                    ) {
                                        if let tab = mode.tabWrite {
                                            return try withOwnedBrowserTabWrite(tab) {
                                                server.handle(line: line, admissionMs: admissionMs())
                                            }
                                        }
                                        if let nativeTarget {
                                            return nativeTarget.withScope {
                                                server.handle(line: line, admissionMs: admissionMs())
                                            }
                                        }
                                        return server.handle(line: line, admissionMs: admissionMs())
                                    }
                                }
                            }
                        }
                        return ["response": response ?? NSNull()]
                    } catch LockedUseConnection.ParallelReadFallback.needsExclusive {
                        // Nothing was sent. Let the normal serialized path handle the session.
                    } catch BrowserTabWriteNeedsExclusive.unconfirmedOwnership {
                        // Only ownership preflight can take this fallback.
                    }
                }
                let response: String? = try AppAgentEnvironment.withOverrides(environment, client: client) {
                    if payload?["method"] as? String == "notifications/turn-ended" { lockedUse.end() }
                    if let method = payload?["method"] as? String, method.hasPrefix("ocu/locked-use/keychain/") || ["ocu/locked-use/validate", "ocu/locked-use/validate-unlocked", "ocu/locked-use/validate-recovery", "ocu/locked-use/validate-unlock", "ocu/locked-use/ready", "ocu/locked-use/protection-released"].contains(method) {
                        var passed = false
                        switch method {
                        case "ocu/locked-use/ready":
                            passed = try lockedUse.observeManualUnlock()
                        case "ocu/locked-use/protection-released":
                            passed = try lockedUse.protectionReleased()
                        case "ocu/locked-use/validate-recovery":
                            passed = try lockedUse.validateRecovery()
                        case "ocu/locked-use/validate-unlock":
                            guard LockedUseSession.current().state == .locked else {
                                throw ComputerUseError.stateUnavailable("Begin unlock validation in a locked session")
                            }
                            // acquire() returns only after Root has observed
                            // the original session unlocked with fresh guards.
                            // No application, input, capture or Keychain access.
                            try lockedUse.perform {
                                guard LockedUseSession.current().state == .unlocked else {
                                    throw ComputerUseError.stateUnavailable("Protected session did not remain unlocked")
                                }
                            }
                            passed = true
                        case "ocu/locked-use/keychain/prepare", "ocu/locked-use/keychain/prepare-legacy":
                            guard LockedUseSession.current().state == .unlocked, keychainProbe == nil else { throw ComputerUseError.stateUnavailable("Prepare validation items in a normally unlocked session.") }
                            keychainProbe = try LockedUseKeychainProbe(includeDataProtection: method != "ocu/locked-use/keychain/prepare-legacy"); passed = true
                        case "ocu/locked-use/keychain/verify":
                            guard let probe = keychainProbe else { throw ComputerUseError.stateUnavailable("Prepare validation items first.") }
                            try lockedUse.perform { try probe.verify() }; passed = true
                        case "ocu/locked-use/validate-unlocked":
                            guard LockedUseSession.current().state == .unlocked, let probe = keychainProbe else {
                                throw ComputerUseError.stateUnavailable("Unshielded native fixture preflight requires a normally unlocked session.")
                            }
                            try lockedUse.perform { try LockedUseNativeValidation.run(probe: probe) }
                            passed = true
                        case "ocu/locked-use/validate":
                            guard LockedUseSession.current().state == .locked, let probe = keychainProbe else {
                                throw ComputerUseError.stateUnavailable("Begin fixed native validation from a locked session with prepared isolated Keychain items.")
                            }
                            try lockedUse.perform {
                                try LockedUseNativeValidation.run(probe: probe)
                                if probe.includesDataProtection { try lockedUse.recordValidation() }
                            }
                            passed = true
                        case "ocu/locked-use/keychain/verify-manual":
                            guard LockedUseSession.current().state == .unlocked, let probe = keychainProbe else {
                                throw ComputerUseError.stateUnavailable("Unlock normally before the final isolated Keychain check.")
                            }
                            try probe.verify()
                            if probe.includesDataProtection { try lockedUse.recordValidation(manual: true) }
                            passed = true
                        case "ocu/locked-use/keychain/cleanup":
                            passed = keychainProbe?.cleanup() ?? true
                            if passed { keychainProbe = nil }
                        default: throw ComputerUseError.message("Unknown Keychain validation operation.")
                        }
                        let result: [String: Any] = ["jsonrpc": "2.0", "id": payload?["id"] ?? NSNull(), "result": ["passed": passed, "existingItemsRead": false, "dataProtectionIncluded": keychainProbe?.includesDataProtection ?? false]]
                        return String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
                    }
                    let parameters = payload?["params"] as? [String: Any]
                    if payload?["method"] as? String == "tools/call",
                       let name = parameters?["name"] as? String,
                       name != "list_apps", ToolDefinitions.isKnown(name) {
                        return try lockedUse.perform { server.handle(line: line, admissionMs: admissionMs()) }
                    }
                    return server.handle(line: line, admissionMs: admissionMs())
                }
                if payload?["method"] as? String == "notifications/turn-ended" {
                    _ = activity.releaseTurn(client)
                    requiresCleanup = false
                }
                if let response {
                    return ["response": response]
                }
                return ["response": NSNull()]
            case "cli":
                let arguments = request["arguments"] as? [String] ?? []
                let environment = request["environment"] as? [String: String] ?? [:]
                let command = try parseOpenComputerUseCLI(arguments: arguments)
                if case let .call(.single(name, json, file)) = command, name == AppAgentNativeGroup.name {
                    // This scheduler reserves the native slots itself, before any input is sent.
                    let groupArguments = try readOpenComputerUseToolArguments(json: json, file: file)
                    let line = try AppAgentNativeGroup.run(
                        arguments: groupArguments, id: 1, client: environment[clientEnvironmentKey],
                        environment: AppAgentEnvironment.effectiveEnvironment(environment), lockedUse: lockedUse
                    )
                    let rpc = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                    guard let result = rpc?["result"] as? [String: Any] else {
                        let error = rpc?["error"] as? [String: Any]
                        throw ComputerUseError.message(error?["message"] as? String
                            ?? "No parallel batch receipt. Inspect each window before retrying.")
                    }
                    let output = OpenComputerUseCallOutput(jsonObject: result, hasToolError: result["isError"] as? Bool != false)
                    return [
                        "stdout": try output.jsonText() + "\n",
                        "stderr": "",
                        "exitCode": Int(output.hasToolError ? EXIT_FAILURE : EXIT_SUCCESS),
                    ]
                }
                let response = try AppAgentEnvironment.withOverrides(environment) {
                    switch command {
                    case .snapshot, .call:
                        return try lockedUse.perform { runCLI(command: command) }
                    default: return runCLI(command: command)
                    }
                }
                return [
                    "stdout": response.stdout,
                    "stderr": response.stderr,
                    "exitCode": Int(response.exitCode),
                ]
            default:
                return ["error": "Unknown app-agent request kind: \(kind)"]
            }
        }

        do {
            guard let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any],
                  let kind = request["kind"] as? String
            else {
                return ["error": "Invalid app-agent request"]
            }

            let deadline = try AppAgentWire.workDeadline(for: request, at: startedAt)
            return try RequestDeadline.withDeadline(deadline) {
                try dispatch(request, kind: kind)
            }
        } catch {
            let message = (error as? RequestCancellation.Cancelled)?.deliveryState == .notSent
                ? "Request cancelled before dispatch. No steps ran."
                : (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            // Preserve the native RPC id even when lease acquisition fails
            // before the MCP server runs. The stdio proxy forwards responses,
            // not the app-agent envelope's error field.
            if let envelope = try? JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any] {
                if envelope["kind"] as? String == "mcp",
                   let line = envelope["line"] as? String,
                   let rpc = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   let id = rpc["id"] {
                    if error is AppAgentAdmission.Timeout, rpc["method"] as? String == "tools/call",
                       let params = rpc["params"] as? [String: Any], let tool = params["name"] as? String {
                        server?.recordAdmissionTimeout(tool: tool, elapsedMs: admissionMs())
                    }
                    let failure = MacOSAppAgentProxy.mcpFailureReply(
                        id: id, message: message, delivery: error is AppAgentAdmission.Timeout || error is AppAgentRefusal
                            ? .notSent : (error as? RequestCancellation.Cancelled)?.deliveryState ?? .outcomeUnknown
                    )
                    if let data = try? JSONSerialization.data(withJSONObject: failure) {
                        return ["response": String(decoding: data, as: UTF8.self)]
                    }
                }
                if envelope["kind"] as? String == "cli" {
                    return ["stdout": "", "stderr": message + "\n", "exitCode": Int(EXIT_FAILURE)]
                }
            }
            return ["error": message]
        }
    }

    private func runCLI(command: OpenComputerUseCLICommand) -> CLIProxyResponse {
        do {
            switch command {
            case .launchOnboarding:
                let permissions = PermissionDiagnostics.current()
                if !permissions.allGranted {
                    Task { @MainActor in
                        PermissionOnboardingApp.present()
                    }
                }
                return CLIProxyResponse(stdout: "", stderr: "", exitCode: EXIT_SUCCESS)

            case let .doctor(json):
                // Report only. Agents run `doctor` after a permission error; it must never open
                // onboarding windows mid-task. The user grants permissions by opening GODSPEED.app.
                let permissions = PermissionDiagnostics.current()
                var text = try json ? permissions.jsonText() : permissions.summary + "\n" + LockedUseDiagnostics.current().summary
                if !json && !permissions.allGranted {
                    text += "\nOpen GODSPEED.app yourself to grant the missing permissions."
                }
                return CLIProxyResponse(stdout: text + "\n", stderr: "", exitCode: EXIT_SUCCESS)

            case let .lockedUseStatus(json):
                let diagnostics = LockedUseDiagnostics.current()
                return CLIProxyResponse(stdout: (try json ? diagnostics.jsonText() : diagnostics.summary) + "\n", stderr: "", exitCode: EXIT_SUCCESS)

            case .listApps:
                let service = ComputerUseService()
                return CLIProxyResponse(stdout: (service.listApps().primaryText ?? "") + "\n", stderr: "", exitCode: EXIT_SUCCESS)

            case let .snapshot(app, textLimit, treeLimits, observation):
                let service = ComputerUseService()
                let text = try service.getAppState(app: app, textLimit: textLimit, treeLimits: treeLimits, observation: observation).textContent
                return CLIProxyResponse(stdout: text + "\n", stderr: "", exitCode: EXIT_SUCCESS)

            case let .call(invocation):
                let output = try withOperationJournal { try runOpenComputerUseCall(invocation) }
                return CLIProxyResponse(
                    stdout: try output.jsonText() + "\n",
                    stderr: "",
                    exitCode: output.hasToolError ? EXIT_FAILURE : EXIT_SUCCESS
                )

            default:
                return CLIProxyResponse(stdout: "", stderr: "Unsupported proxied command.\n", exitCode: EXIT_FAILURE)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return CLIProxyResponse(stdout: "", stderr: message + "\n", exitCode: EXIT_FAILURE)
        }
    }
}

/// The environment key that names the agent a proxy works for.
private let clientEnvironmentKey = "OPEN_COMPUTER_USE_CLIENT"
private let cursorNameEnvironmentKey = "OPEN_COMPUTER_USE_CURSOR_NAME"
private let cursorClientNameEnvironmentKey = "OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME"

/// Match only canonical requests. Batches and actions with shared side
/// effects use exclusive admission.
enum AppAgentDiscovery {
    /// A plain `list_apps` call: no arguments to act on, nothing to serialize against.
    static func accepts(_ payload: [String: Any]) -> Bool {
        guard payload["method"] as? String == "tools/call",
              let params = payload["params"] as? [String: Any], params["name"] as? String == "list_apps"
        else { return false }
        return ((params["arguments"] as? [String: Any]) ?? [:]).isEmpty
    }
}

/// Mac reads that can share admission: they only read accessibility (and, when asked, a window picture) of a
/// window the caller already names. Anything that could launch, activate, wait on a model or move a window
/// keeps exclusive admission. Unknown or aliased argument names also stay exclusive.
enum AppAgentNativeRead {
    static let getAppStateArguments: Set<String> = [
        "app", "window_id", "compact", "max_tree_nodes", "max_tree_depth", "text_limit",
        "include_ax", "include_screenshot", "include_refs", "include_menu_bar",
    ]
    static let queryArguments: Set<String> = ["app", "window_id", "text", "role", "exact", "limit", "max_nodes"]

    static func mode(_ payload: [String: Any], client: String) -> AppAgentAdmission.Mode? {
        guard payload["method"] as? String == "tools/call",
              let params = payload["params"] as? [String: Any], let name = params["name"] as? String,
              let args = params["arguments"] as? [String: Any],
              let app = args["app"] as? String, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let keys = Set(args.keys)
        switch name {
        case "get_app_state":
            // Window-bound reads take the read-only route: no launch, no activation, no settle wait.
            guard keys.isSubset(of: getAppStateArguments), positiveWindowID(args["window_id"]) else { return nil }
        case "query":
            guard keys.isSubset(of: queryArguments) else { return nil }
            if args["window_id"] != nil, !positiveWindowID(args["window_id"]) { return nil }
        default:
            return nil
        }
        return .nativeRead(client: client)
    }

    private static func positiveWindowID(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue > 0 && number.doubleValue == number.doubleValue.rounded()
    }
}

enum AppAgentNativeBatch {
    private static let arguments: Set<String> = [
        "app", "parallel", "strict_background", "pin_window", "steps", "templates", "extended",
        "done_when", "compact", "effects", "return_state", "goal",
    ]

    static func target(_ payload: [String: Any]) -> ParallelNativeTarget? {
        guard let app = eligibleApp(payload) else { return nil }
        return ParallelNativeTarget.resolve(app)
    }

    static func eligibleApp(_ payload: [String: Any]) -> String? {
        guard payload["method"] as? String == "tools/call",
              let params = payload["params"] as? [String: Any], params["name"] as? String == "batch",
              let args = params["arguments"] as? [String: Any], Set(args.keys).isSubset(of: arguments),
              ["parallel", "strict_background", "pin_window"].allSatisfy({ key in
                  guard let value = args[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
                  return value.boolValue
              }),
              let app = args["app"] as? String, let steps = args["steps"] as? [[String: Any]],
              !steps.isEmpty, steps.allSatisfy(isNativeStep) else { return nil }
        if let rawGoal = args["goal"] {
            guard let goal = rawGoal as? String else { return nil }
            if !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // A goal without explicit completion evidence can invoke the referee.
                let single = args["done_when"] as? [String: Any]
                let multiple = args["done_when"] as? [[String: Any]]
                guard single?.isEmpty == false || multiple?.isEmpty == false else { return nil }
            }
        }
        return app
    }

    private static func isNativeStep(_ step: [String: Any]) -> Bool {
        let keys = Set(step.keys)
        if step["use"] is String, step["values"] is [String],
           keys.isSubset(of: ["use", "values", "range", "checkpoint"]) { return true }
        switch step["tool"] as? String {
        case "click": return keys == ["tool", "label"] && step["label"] is String
        case "set_value": return keys == ["tool", "label", "value"] && step["label"] is String && step["value"] is String
        case "wait": return keys.isSubset(of: ["tool", "text", "timeout_ms"]) && step["text"] is String
        case "wait_for":
            return keys.isSubset(of: ["tool", "label", "condition", "timeout", "from_value", "equals"])
                && step["label"] is String && step["condition"] is String
        case "scroll":
            return keys.isSubset(of: ["tool", "label", "direction", "unit", "max_steps", "until_visible", "pages"])
                && step["label"] is String && step["direction"] is String
                && (step["unit"] == nil || step["unit"] as? String == "pages")
        default: return false
        }
    }
}

enum AppAgentBrowserRead {
    private static let common: Set<String> = ["action", "tab_id"]
    private static let arguments: [String: Set<String>] = [
        "read": common.union(["find", "full", "interactive", "diff", "include_link_urls"]),
        "screenshot": common.union(["if_changed"]),
        "location": common,
        "info": common,
        "outline": common,
        "frames": common,
        "read_text": common.union(["label", "index", "element_index"]),
        "link_destination": common.union(["label", "index", "element_index"]),
        "control_state": common.union(["label", "index", "element_index"]),
        "value": common.union(["label", "index", "element_index"]),
        "wait_for": common.union(["text", "label", "url_contains", "condition", "timeout"]),
        "tabs": ["action"],
        "peek": ["action", "urls"],
    ]

    static func mode(_ payload: [String: Any], client: String, allowWrites: Bool) -> AppAgentAdmission.Mode? {
        guard payload["method"] as? String == "tools/call",
              let params = payload["params"] as? [String: Any], params["name"] as? String == "browser",
              let args = params["arguments"] as? [String: Any], let action = args["action"] as? String else { return nil }
        if accepts(payload) {
            return action == "peek" ? .browserPeek(client: client) : .browserRead(client: client)
        }
        guard allowWrites, let tab = args["tab_id"] as? NSNumber,
              CFGetTypeID(tab) != CFBooleanGetTypeID(), tab.intValue > 0,
              tab.compare(NSNumber(value: tab.intValue)) == .orderedSame else { return nil }
        switch action {
        case "scroll":
            guard Set(args.keys).isSubset(of: common.union(["direction", "amount", "label", "index", "element_index"])) else { return nil }
        case "fill_field":
            guard Set(args.keys).isSubset(of: common.union(["label", "text"])),
                  let text = args["text"] as? String, !text.isEmpty,
                  let label = args["label"] as? String, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
        default: return nil
        }
        return .browserTabWrite(client: client, tabID: tab.intValue)
    }

    static func accepts(_ payload: [String: Any]) -> Bool {
        guard payload["method"] as? String == "tools/call",
              let params = payload["params"] as? [String: Any], params["name"] as? String == "browser",
              let requested = params["arguments"] as? [String: Any], let action = requested["action"] as? String,
              let allowed = arguments[action] else { return false }
        guard requested.keys.allSatisfy(allowed.contains) else { return false }
        if action == "wait_for" {
            // A long wait would hold an admission slot ahead of desktop work.
            guard let seconds = requested["timeout"] as? Int, (1...3).contains(seconds) else { return false }
        }
        return true
    }
}

enum AppAgentEnvironment {
    private static let requestEnvironmentKeys = OCUConfiguration.environmentKeys.union([
        "OPEN_COMPUTER_USE_INTENT_MODE",
        "OPEN_COMPUTER_USE_HANDOFF_INFERENCE",
        // A shared agent inherits its launcher's environment. Per-request cursor controls
        // must never leak to a different harness or outrank that harness's saved preferences.
        "OPEN_COMPUTER_USE_VISUAL_CURSOR", "OPEN_COMPUTER_USE_CURSOR_SPEED", "OPEN_COMPUTER_USE_APP_GLOW",
        "OPEN_COMPUTER_USE_CURSOR_COLOR", "OPEN_COMPUTER_USE_CURSOR_FEEDBACK", "OPEN_COMPUTER_USE_CURSOR_MOTION",
        "OPEN_COMPUTER_USE_CURSOR_LENS", "OPEN_COMPUTER_USE_CURSOR_LABEL", "OPEN_COMPUTER_USE_CURSOR_FLOAT",
        "OPEN_COMPUTER_USE_CURSOR_IDLE_HIDE_SECONDS", "OPEN_COMPUTER_USE_CURSOR_ASYNC",
        "OPEN_COMPUTER_USE_CURSOR_TRACE_FILE", "OPEN_COMPUTER_USE_VISUAL_CURSOR_OBSERVATION_FILE",
        "OPEN_COMPUTER_USE_BROWSER", "OPEN_COMPUTER_USE_OBU_BIN",
        "OPEN_COMPUTER_USE_BROWSER_SESSION", "OPEN_COMPUTER_USE_BROWSER_PROFILE",
        "OPEN_COMPUTER_USE_BROWSER_APP", "OPEN_COMPUTER_USE_BROWSER_TRACE",
    ])

    static func withOverrides<T>(_ overrides: [String: String], client: String? = nil, _ body: () throws -> T) throws -> T {
        try AppAgentAdmission.shared.withAdmission(.exclusive) {
            try ClientScope.with(client ?? overrides[clientEnvironmentKey]) {
                try withConfiguration(effectiveEnvironment(overrides), body)
            }
        }
    }

    static func withConfiguration<T>(
        _ environment: [String: String],
        validate: (@Sendable () throws -> Void)? = nil,
        _ body: () throws -> T
    ) rethrows -> T {
        try RequestConfiguration.withEnvironment(environment) {
            try withBrowserRequestEnvironment(environment, validate: validate, body)
        }
    }

    static func effectiveEnvironment(_ overrides: [String: String]) -> [String: String] {
        effectiveEnvironment(overrides, launchEnvironment: appAgentLaunchEnvironment)
    }

    static func effectiveEnvironment(_ overrides: [String: String], launchEnvironment: [String: String]) -> [String: String] {
        var environment = launchEnvironment
        for key in requestEnvironmentKeys { environment[key] = nil }
        return environment.merging(overrides.filter { $0.key.hasPrefix("OPEN_COMPUTER_USE_") }) { _, request in request }
    }

}

struct AppAgentRefusal: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The app agent went away mid-call (reinstall, crash or quit). The request was written, so it may have run.
struct AppAgentConnectionClosed: LocalizedError {
    var errorDescription: String? {
        "GODSPEED restarted during this call. It may have acted: read the current state before retrying."
    }
}

struct AppAgentResponseTimeout: LocalizedError {
    var errorDescription: String? {
        "Open Computer Use.app did not answer within \(Int(AppAgentSocketClient.responseTimeout)) seconds. The action may have taken effect. Inspect the current state before retrying."
    }
}

struct AppAgentConnectionLost: LocalizedError {
    var errorDescription: String? {
        "Open Computer Use.app agent closed the connection. The action may have taken effect. Inspect the current state before retrying."
    }
}

/// A cancellation can arrive while the socket is still sending the request. Sending
/// a cancellation frame then would splice it into the request, so interrupt
/// that connection instead. After a complete flush the normal RPC cancellation
/// can use the same connection without discarding later queued work.
private final class AppAgentSocketCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: Int32
    private let envelope: Data?
    private var frameSent = false
    private var interrupted = false

    init(descriptor: Int32, envelope: Data?) {
        self.descriptor = descriptor
        self.envelope = envelope
    }

    var interruptedConnection: Bool { lock.withLock { interrupted } }

    func didSendFrame() { lock.withLock { frameSent = true } }

    func cancel(disconnected: Bool) {
        lock.withLock {
            if !disconnected, frameSent, let envelope {
                let count = envelope.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT | MSG_NOSIGNAL) }
                if count == envelope.count { return }
            }
            interrupted = true
            shutdown(descriptor, SHUT_RDWR)
        }
    }
}

final class AppAgentSocketClient: @unchecked Sendable {
    private let channel: AppAgentChannel
    private var descriptor: Int32 { channel.descriptor }
    private let requestTimeout: TimeInterval

    init(owning descriptor: Int32, timeout: TimeInterval = AppAgentSocketClient.responseTimeout) {
        channel = AppAgentChannel(owning: descriptor, readLimit: AppAgentWire.responseLimit)
        requestTimeout = timeout
    }

    static func connect(path: String) -> AppAgentSocketClient? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return nil
        }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        let copied = withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: pathCapacity) { buffer -> Bool in
                let bytes = Array(path.utf8)
                guard bytes.count < pathCapacity else {
                    return false
                }
                for index in 0..<bytes.count {
                    buffer[index] = CChar(bitPattern: bytes[index])
                }
                buffer[bytes.count] = 0
                return true
            }
        }

        guard copied else {
            close(fd)
            return nil
        }

        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { close(fd); return nil }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            var code: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: code))
            guard errno == EINPROGRESS,
                  (try? AppAgentWire.wait(fd, event: POLLOUT, until: AppAgentWire.now + 1)) != nil,
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0, code == 0 else {
                close(fd)
                return nil
            }
        }
        guard fcntl(fd, F_SETFL, flags) == 0 else { close(fd); return nil }
        return AppAgentSocketClient(owning: fd)
    }

    /// Seconds one request waits for an answer before its connection is closed.
    /// Other clients of the shared agent remain connected.
    static let responseTimeout: TimeInterval = 120

    /// An interrupted/closed stream cannot be reused: a late or partial reply
    /// must never become the answer to a later request.
    private(set) var needsReconnect = false

    func disconnect() {
        needsReconnect = true
        // Signal the reader immediately, so its active worker is cancelled
        // even when no later MCP request arrives to replace this client.
        shutdown(descriptor, SHUT_RDWR)
    }

    func request(
        _ object: [String: Any], cancellation: RequestCancellation? = nil, rpcID: Any? = nil,
        timeout: TimeInterval? = nil, until limit: TimeInterval = .infinity
    ) throws -> [String: Any] {
        if needsReconnect { throw AppAgentConnectionLost() }
        if cancellation?.isCancelled == true { throw RequestCancellation.Cancelled(deliveryState: .notSent) }
        let start = AppAgentWire.now
        let deadline = min(limit, start + min(timeout ?? requestTimeout, requestTimeout))
        let duration = deadline - start
        guard duration.isFinite, duration > 0 else { throw AppAgentRefusal(message: "Request deadline elapsed. Nothing was sent.") }
        var envelope = object
        if let kind = object["kind"] as? String, kind == "mcp" || kind == "cli" {
            envelope[AppAgentWire.deadlineKey] = deadline - min(AppAgentWire.drainMargin, duration * 0.1)
        }
        let data = try JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes])
        guard data.count <= AppAgentWire.requestLimit else {
            throw AppAgentRefusal(message: "Request exceeds the app agent frame limit. Nothing was sent.")
        }
        if cancellation?.isCancelled == true { throw RequestCancellation.Cancelled(deliveryState: .notSent) }

        let cancellationState = AppAgentSocketCancellation(descriptor: descriptor, envelope: Self.cancellationEnvelope(id: rpcID))
        cancellation?.onCancel { disconnected in cancellationState.cancel(disconnected: disconnected) }
        defer {
            // onCancel(nil) waits for an in-flight callback before the file can
            // be reused or closed, then exposes its final transport state.
            cancellation?.onCancel(nil)
            if cancellationState.interruptedConnection { disconnect() }
        }
        if cancellation?.isCancelled == true { throw RequestCancellation.Cancelled(deliveryState: .notSent) }
        guard AppAgentWire.now < deadline else { throw AppAgentRefusal(message: "Request expired during encoding. Nothing was sent.") }
        do {
            try channel.sendFrame(data, until: deadline)
            cancellationState.didSendFrame()
            guard let line = try channel.reader.readLine(until: deadline) else { throw AppAgentConnectionClosed() }
            guard let response = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                throw AppAgentConnectionLost()
            }
            if let error = response["error"] as? String {
                if response["notSent"] as? Bool == true { throw AppAgentRefusal(message: error) }
                throw ComputerUseError.message(error)
            }
            if let rpcID, !AppAgentWire.matches(response, id: rpcID) { throw AppAgentConnectionLost() }
            return response
        } catch {
            disconnect()
            if cancellation?.isCancelled == true { throw RequestCancellation.Cancelled(deliveryState: .outcomeUnknown) }
            throw error
        }
    }

    private static func cancellationEnvelope(id: Any?) -> Data? {
        guard let id,
              let rpc = try? JSONSerialization.data(withJSONObject: [
                  "jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id],
              ]),
              let envelope = try? JSONSerialization.data(withJSONObject: [
                  "kind": "mcp", "line": String(decoding: rpc, as: UTF8.self),
              ]) else { return nil }
        return envelope + Data([10])
    }

    /// True when the agent has closed this connection (it exited between calls). Never blocks.
    var peerClosed: Bool {
        var byte: UInt8 = 0
        let count = recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if count == 0 { return true }
        return count < 0 && ![EAGAIN, EWOULDBLOCK, EINTR].contains(errno)
    }
}
