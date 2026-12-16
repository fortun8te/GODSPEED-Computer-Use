import Darwin
import Foundation
import XCTest
@testable import OpenComputerUse
@testable import OpenComputerUseKit

final class AppAgentProxyTests: XCTestCase {
    private func socketPair(requestTimeout: timeval = timeval(tv_sec: 5, tv_usec: 0)) throws -> (client: AppAgentSocketClient, peer: Int32) {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        var buffer: Int32 = 4096
        setsockopt(descriptors[0], SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        // Bound a broken regression even if cancellation fails to interrupt it.
        var timeout = requestTimeout
        for descriptor in descriptors {
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        let seconds = Double(requestTimeout.tv_sec) + Double(requestTimeout.tv_usec) / 1_000_000
        return (AppAgentSocketClient(owning: descriptors[0], timeout: seconds), descriptors[1])
    }

    private func sendFrame(_ object: [String: Any], to peer: Int32, terminate: Bool = true) throws {
        let data = try JSONSerialization.data(withJSONObject: object) + (terminate ? Data([10]) : Data())
        XCTAssertEqual(data.withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }, data.count)
    }

    func testValidJSONWithoutTheFrameDelimiterIsNotAnAcknowledgement() throws {
        let (client, peer) = try socketPair()
        defer { close(peer) }
        try sendFrame(["ok": true], to: peer, terminate: false)
        shutdown(peer, SHUT_WR)
        XCTAssertThrowsError(try client.request(["kind": "terminate"]))
        XCTAssertTrue(client.needsReconnect)
    }

    func testMalformedIdentityNeverAuthorizesRetiringThePeer() throws {
        for key in ["bundleIdentifier", "bundleURL", "executableURL", "processStartTime", "buildIdentifier"] {
            try localPeer { connector, client, peer, info in
                var invalid = info
                invalid[key] = true
                try sendFrame(invalid, to: peer)
                XCTAssertThrowsError(try client.isCurrentAgent(for: connector.appURL), key)
            }
        }
    }

    func testOnlyMatchingTypedRPCRepliesCanCompleteAnAction() throws {
        let request = ["kind": "mcp", "line": #"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#]
        for response: [String: Any] in [
            [:], ["response": NSNull()],
            ["response": #"{"jsonrpc":"2.0","id":2,"result":{}}"#],
            ["response": #"{"jsonrpc":"2.0","id":"1","result":{}}"#],
            ["response": #"{"jsonrpc":"2.0","id":true,"result":{}}"#],
            ["response": #"{"jsonrpc":"2.0","id":1}"#],
            ["response": #"{"jsonrpc":"2.0","id":1,"error":{},"result":{}}"#],
        ] {
            let (client, peer) = try socketPair()
            defer { close(peer) }
            try sendFrame(response, to: peer)
            XCTAssertThrowsError(try client.request(request, rpcID: 1), "\(response)")
            XCTAssertTrue(client.needsReconnect)
        }
    }

    func testDripFedResponseCannotRenewItsDeadline() throws {
        let (client, peer) = try socketPair(requestTimeout: timeval(tv_sec: 0, tv_usec: 150_000))
        let finished = DispatchSemaphore(value: 0)
        var noSigpipe: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        DispatchQueue.global().async {
            defer { close(peer); finished.signal() }
            for var byte in "{}       \n".utf8 {
                guard send(peer, &byte, 1, 0) == 1 else { break }
                Thread.sleep(forTimeInterval: 0.045)
            }
        }
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentResponseTimeout, "\(error)")
        }
        XCTAssertTrue(client.needsReconnect)
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    }

    func testCancelledSocketRequestSendsNothingAndKeepsConnectionReusable() throws {
        let (client, peer) = try socketPair()
        defer { close(peer) }
        let token = RequestCancellation()
        token.cancel()
        XCTAssertThrowsError(try client.request(["kind": "mcp", "line": "request"], cancellation: token, rpcID: 1)) { error in
            XCTAssertEqual((error as? RequestCancellation.Cancelled)?.deliveryState, .notSent)
        }
        var byte: UInt8 = 0
        XCTAssertEqual(recv(peer, &byte, 1, MSG_DONTWAIT), -1)
        XCTAssertTrue(errno == EAGAIN || errno == EWOULDBLOCK)
        XCTAssertFalse(client.needsReconnect)
    }

    func testCancellationInterruptsRequestWriteToAnAgentThatStoppedReading() throws {
        let (client, peer) = try socketPair()
        defer { close(peer) }
        let token = RequestCancellation()
        let cancelled = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var byte: UInt8 = 0
            // Wait until sending has started, then stop reading. The entire
            // request cannot fit in this socket's small send buffer.
            XCTAssertEqual(recv(peer, &byte, 1, 0), 1)
            token.cancel()
            cancelled.signal()
        }
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try client.request([
            "kind": "mcp", "line": String(repeating: "x", count: 4 * 1024 * 1024),
        ], cancellation: token, rpcID: 17)) { error in
            XCTAssertEqual((error as? RequestCancellation.Cancelled)?.deliveryState, .outcomeUnknown)
        }
        XCTAssertEqual(cancelled.wait(timeout: .now() + 2), .success)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
        XCTAssertTrue(client.needsReconnect)
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentConnectionLost)
        }
    }

    func testClosedAgentConnectionIsNotReusedForLaterRequests() throws {
        let (client, peer) = try socketPair()
        close(peer)
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentConnectionLost, "\(error)")
        }
        XCTAssertTrue(client.needsReconnect)
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentConnectionLost)
        }
    }

    func testMalformedAgentReplyInvalidatesTheConnection() throws {
        let (client, peer) = try socketPair()
        defer { close(peer) }
        let malformed = Data("{broken}\n".utf8)
        XCTAssertEqual(malformed.withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }, malformed.count)
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentConnectionLost, "\(error)")
        }
        XCTAssertTrue(client.needsReconnect)
    }

    func testAgentThatGoesAwayMidCallSaysItRestarted() throws {
        let (client, peer) = try socketPair()
        shutdown(peer, SHUT_WR)
        defer { close(peer) }
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentConnectionClosed, "\(error)")
        }
        XCTAssertTrue(client.needsReconnect)
    }

    func testResponseTimeoutSignalsDisconnectBeforeAnotherRequestArrives() throws {
        let (client, peer) = try socketPair(requestTimeout: timeval(tv_sec: 0, tv_usec: 100_000))
        defer { close(peer) }
        XCTAssertThrowsError(try client.request(["kind": "agentInfo"])) { error in
            XCTAssertTrue(error is AppAgentResponseTimeout, "\(error)")
        }
        let capacity = 1024
        var bytes = [UInt8](repeating: 0, count: capacity)
        // The small request remains buffered at the peer, followed immediately
        // by EOF. There is no need for another MCP call to trigger cleanup.
        XCTAssertGreaterThan(recv(peer, &bytes, capacity, MSG_DONTWAIT), 0)
        XCTAssertEqual(recv(peer, &bytes, capacity, MSG_DONTWAIT), 0)
        XCTAssertTrue(client.needsReconnect)
    }

    func testIntentModeNeverLeaksFromLaunchingClient() {
        let key = "OPEN_COMPUTER_USE_INTENT_MODE"
        let host = [key:"enabled"]
        XCTAssertNil(AppAgentEnvironment.effectiveEnvironment([:],launchEnvironment:host)[key])
        XCTAssertEqual(AppAgentEnvironment.effectiveEnvironment([key:"shadow"],launchEnvironment:host)[key],"shadow")
    }

    func testRequestOptionsNeverChangeTheProcessEnvironment() throws {
        let key = "OPEN_COMPUTER_USE_IMAGE_MAX_DIMENSION"
        let host = ProcessInfo.processInfo.environment[key]
        for dimension in ["321", "654"] {
            try AppAgentEnvironment.withOverrides([key: dimension]) {
                XCTAssertEqual(ImageCaptureConfig.current.maxDimension, Double(dimension).map { CGFloat($0) })
                XCTAssertEqual(ProcessInfo.processInfo.environment[key], host)
            }
        }
        XCTAssertEqual(ProcessInfo.processInfo.environment[key], host)
    }

    func testConcurrentRequestsKeepConflictingOptions() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        finished.enter()
        DispatchQueue.global().async {
            AppAgentEnvironment.withConfiguration([
                "OPEN_COMPUTER_USE_IMAGE_MAX_DIMENSION": "321",
                "OPEN_COMPUTER_USE_DEFAULT_SCREENSHOT": "0",
                "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1",
            ]) {
                entered.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                XCTAssertEqual(ImageCaptureConfig.current.maxDimension, 321)
                XCTAssertFalse(LeanDefaults.includeScreenshot)
                XCTAssertTrue(backgroundOnlyMode())
            }
            finished.leave()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        AppAgentEnvironment.withConfiguration([
            "OPEN_COMPUTER_USE_IMAGE_MAX_DIMENSION": "654",
            "OPEN_COMPUTER_USE_DEFAULT_SCREENSHOT": "1",
            "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "0",
        ]) {
            XCTAssertEqual(ImageCaptureConfig.current.maxDimension, 654)
            XCTAssertTrue(LeanDefaults.includeScreenshot)
            XCTAssertFalse(backgroundOnlyMode())
        }
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
    }

    func testTimeoutReplyCarriesDeliveryEvenWhenMessagesMatch() {
        let before = MacOSAppAgentProxy.mcpFailureReply(id: 17, message: "deadline", delivery: .notSent)
        let after = MacOSAppAgentProxy.mcpFailureReply(id: 17, message: "deadline", delivery: .outcomeUnknown)
        let notSent = (before["error"] as? [String: Any])?["data"] as? [String: String]
        let unknown = (after["error"] as? [String: Any])?["data"] as? [String: String]
        XCTAssertEqual(notSent?["delivery_state"], "not_sent")
        XCTAssertEqual(notSent?["safe_retry"], "after_correction")
        XCTAssertEqual(unknown?["delivery_state"], "outcome_unknown")
        XCTAssertEqual(unknown?["safe_retry"], "reconcile_first")
        XCTAssertNotNil(unknown?["reconcile"])
    }

    func testCursorNameUsesOnlyKnownClientInitializationMetadata() {
        for (raw, name) in [("pure-harness", "PURE"), ("t3-code", "T3")] {
            let line = #"{"method":"initialize","params":{"clientInfo":{"name":"\#(raw)"}}}"#
            XCTAssertEqual(MacOSAppAgentProxy.knownCursorClientName(initializeLine: line), name)
        }
        XCTAssertEqual(
            MacOSAppAgentProxy.knownCursorClientName(initializeLine: #"{"method":"initialize","params":{"clientInfo":{"name":"codex-mcp-client","version":"1.0"}}}"#),
            "Codex"
        )
        XCTAssertNil(MacOSAppAgentProxy.knownCursorClientName(
            initializeLine: #"{"method":"initialize","params":{"clientInfo":{"name":"private-project-owner"}}}"#
        ))
        XCTAssertNil(MacOSAppAgentProxy.knownCursorClientName(
            initializeLine: #"{"method":"tools/call","params":{"clientInfo":{"name":"codex"}}}"#
        ))
    }

    func testInferredCursorNameDoesNotShadowSavedOrExplicitNickname() {
        let line = #"{"method":"initialize","params":{"clientInfo":{"name":"claude-code"}}}"#
        let inferred = MacOSAppAgentProxy.addingCursorClientName(to: [:], initializeLine: line)
        XCTAssertNil(inferred["OPEN_COMPUTER_USE_CURSOR_NAME"])
        XCTAssertEqual(inferred["OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME"], "Claude Code")
        XCTAssertEqual(VisualCursorSettings(environment: GodspeedSettings.merged(inferred, settings: [:])).agentName,
                       "Claude Code")
        XCTAssertEqual(VisualCursorSettings(environment: GodspeedSettings.merged(inferred, settings: ["cursor_name": "Studio"])).agentName,
                       "Studio")
        let explicit = MacOSAppAgentProxy.addingCursorClientName(to: ["OPEN_COMPUTER_USE_CURSOR_NAME": "Editor"], initializeLine: line)
        XCTAssertEqual(VisualCursorSettings(environment: GodspeedSettings.merged(explicit, settings: ["cursor_name": "Studio"])).agentName,
                       "Editor")
        // Returning the preference to automatic reuses the connection's inferred identity.
        XCTAssertEqual(VisualCursorSettings(environment: GodspeedSettings.merged(inferred, settings: [:])).agentName,
                       "Claude Code")
    }

    func testCursorIdentityRejectsInvalidNamesAndDoesNotLeakFromHostToAnotherClient() {
        let invalid = ["OPEN_COMPUTER_USE_CURSOR_NAME": "\u{001B}[31mprivate",
                       "OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME": "Codex"]
        XCTAssertEqual(VisualCursorSettings(environment: invalid).agentName, "Codex")
        XCTAssertNil(VisualCursorSettings(environment: ["OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME": "Project\nSecret"]).agentName)
        let host = ["OPEN_COMPUTER_USE_CURSOR_NAME": "Host", "OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME": "Codex"]
        let clean = AppAgentEnvironment.effectiveEnvironment([:], launchEnvironment: host)
        XCTAssertNil(clean["OPEN_COMPUTER_USE_CURSOR_NAME"])
        XCTAssertNil(clean["OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME"])
        let client = AppAgentEnvironment.effectiveEnvironment(["OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME": "Claude"],
                                                              launchEnvironment: host)
        XCTAssertEqual(VisualCursorSettings(environment: client).agentName, "Claude")
        let unknown = MacOSAppAgentProxy.addingCursorClientName(to: [:], initializeLine:
            #"{"method":"initialize","params":{"clientInfo":{"name":"private-project-owner"}}}"#)
        XCTAssertNil(unknown["OPEN_COMPUTER_USE_CURSOR_CLIENT_NAME"])
    }

    func testAgentLaunchCursorPreferencesCannotLeakBetweenClients() {
        let host = ["OPEN_COMPUTER_USE_VISUAL_CURSOR": "1", "OPEN_COMPUTER_USE_CURSOR_SPEED": "4",
                    "OPEN_COMPUTER_USE_CURSOR_FLOAT": "1", "OPEN_COMPUTER_USE_APP_GLOW": "0"]
        let clean = AppAgentEnvironment.effectiveEnvironment([:], launchEnvironment: host)
        XCTAssertTrue(clean.isEmpty)
        let saved = VisualCursorSettings(environment: GodspeedSettings.merged(clean,
                                          settings: ["cursor_speed": "calm", "cursor_visible": false]))
        XCTAssertFalse(saved.enabled)
        XCTAssertEqual(saved.speed, 0.5)
        XCTAssertFalse(saved.floats)
        XCTAssertTrue(saved.edgeEnabled)
        let client = AppAgentEnvironment.effectiveEnvironment(["OPEN_COMPUTER_USE_CURSOR_SPEED": "8"], launchEnvironment: host)
        XCTAssertEqual(VisualCursorSettings(environment: client).speed, 2)
    }

    func testSharedAdmissionIsOnlyForCanonicalBrowserReads() {
        func accepts(_ name: String = "browser", _ arguments: [String: Any]) -> Bool {
            AppAgentBrowserRead.accepts([
                "method": "tools/call", "params": ["name": name, "arguments": arguments],
            ])
        }
        XCTAssertTrue(accepts("browser", ["action": "peek", "urls": ["https://example.test"]]))
        XCTAssertTrue(accepts("browser", ["action": "read", "tab_id": 1, "find": "heading"]))
        XCTAssertTrue(accepts("browser", ["action": "tabs"]))
        XCTAssertTrue(accepts("browser", ["action": "wait_for", "text": "Ready", "timeout": 3]))
        XCTAssertFalse(accepts("browser", ["action": "wait_for", "label": "Ready", "timeout": 4]))
        XCTAssertFalse(accepts("browser", ["action": "wait_for", "text": "Ready"]))
        XCTAssertFalse(accepts("browser", ["action": "batch", "steps": [["web": false, "tool": "click"]]]))
        XCTAssertFalse(accepts("browser", ["action": "click", "label": "Cancel"]))
        XCTAssertFalse(accepts("browser", ["action": "read", "app": "Calculator"]))
        XCTAssertFalse(accepts("browser", ["action": "read", "operation": "click"]))
        XCTAssertFalse(accepts("browser", ["url": "https://example.test"]))
        XCTAssertFalse(accepts("batch", ["action": "read"]))
    }

    func testMCPProxiesFromTheSameParentHaveSeparateDefaultIdentities() {
        let session = UUID()
        let first = MacOSAppAgentProxy.proxyClientID(explicit: nil, mcpSession: session, parentProcessID: 99)
        let reconnected = MacOSAppAgentProxy.proxyClientID(explicit: nil, mcpSession: session, parentProcessID: 99)
        let second = MacOSAppAgentProxy.proxyClientID(explicit: "", mcpSession: UUID(), parentProcessID: 99)
        XCTAssertEqual(first, reconnected)
        XCTAssertNotEqual(first, second)
    }

    func testCLIUsesParentIdentityAndExplicitIdentityCanShareState() {
        XCTAssertEqual(
            MacOSAppAgentProxy.proxyClientID(explicit: nil, mcpSession: nil, parentProcessID: 99),
            "p99"
        )
        XCTAssertEqual(
            MacOSAppAgentProxy.proxyClientID(explicit: "shared", mcpSession: UUID(), parentProcessID: 99),
            "shared"
        )
    }
}

extension AppAgentProxyTests {
    /// A disposable Info.plist and socket pair exercise the real connector
    /// without running or contacting an installed app.
    private func localPeer(_ body: (AppAgentConnector, AppAgentSocketClient, Int32, [String: Any]) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Agent.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info = ["CFBundleIdentifier": "dev.fixture.agent", "CFBundleExecutable": "Agent",
                    "OpenComputerUseBuildIdentifier": "new"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let executable = contents.appendingPathComponent("MacOS/Agent")
        try Data().write(to: executable)
        let path = root.appendingPathComponent("test.sock")
        try Data("owned".utf8).write(to: path)
        let (client, peer) = try socketPair()
        defer { close(peer) }
        let identity: [String: Any] = [
            "bundleIdentifier": "dev.fixture.agent", "bundleURL": app.path, "executableURL": executable.path,
            "processStartTime": Date().timeIntervalSince1970, "buildIdentifier": "new",
        ]
        let connector = AppAgentConnector(path: path.path, appURL: app, connect: { _ in client },
                                           ownerPresent: { _ in true }, retirementWait: 0)
        try body(connector, client, peer, identity)
        XCTAssertEqual(try Data(contentsOf: path), Data("owned".utf8))
    }

    func testAClientCancelledDuringDiscoveryCannotLaunchAnAgent() throws {
        try localPeer { base, _, _, _ in
            var connector = base
            let token = RequestCancellation()
            connector.cancellation = token
            connector.connect = { _ in token.cancel(); return nil }
            connector.ownerPresent = { _ in false }
            XCTAssertThrowsError(try connector.obtain { XCTFail("Cancelled work must not launch an agent") })
        }
    }

    func testConnectorProbesButNeverRetiresAnOverloadedOrUnidentifiedOwner() throws {
        for response: [String: Any]? in [nil, [:], ["busy": true], ["error": "overloaded"]] {
            try localPeer { connector, _, peer, _ in
                if let response { try sendFrame(response, to: peer) }
                shutdown(peer, SHUT_WR)
                XCTAssertThrowsError(try connector.obtain { XCTFail("Owner still active") })
                let reader = AppAgentFrameReader(peer)
                let line = try XCTUnwrap(reader.readLine(until: AppAgentWire.now + 1))
                XCTAssertEqual(line, #"{"kind":"agentInfo"}"#)
                var byte: UInt8 = 0
                XCTAssertLessThanOrEqual(recv(peer, &byte, 1, MSG_DONTWAIT), 0)
            }
        }
    }

    func testRecognizedCurrentAndLegacyPeersAreReused() throws {
        for legacy in [false, true] {
            try localPeer { connector, client, peer, info in
                var identity = info
                if legacy { identity["buildIdentifier"] = nil }
                try sendFrame(identity, to: peer)
                let connection = try connector.obtain { XCTFail("Should reuse matching build") }
                XCTAssertTrue(connection === client)
            }
        }
    }

    func testBuildReplacementNeedsRetirementAckDisconnectAndReleasedOwnerLock() throws {
        for ack: [String: Any] in [["ok": false, "busy": true], ["ok": 1], ["ok": true], [:]] {
            try localPeer { connector, _, peer, info in
                var old = info
                old["buildIdentifier"] = "old"
                try sendFrame(old, to: peer)
                try sendFrame(ack, to: peer)
                shutdown(peer, SHUT_WR)
                XCTAssertThrowsError(try connector.obtain { XCTFail("Owner still active") })
            }
        }

        try localPeer { base, client, peer, info in
            var old = info
            old["buildIdentifier"] = "old"
            try sendFrame(old, to: peer)
            try sendFrame(["ok": true], to: peer)
            shutdown(peer, SHUT_WR)
            let (fresh, replacement) = try socketPair()
            defer { close(replacement) }
            try sendFrame(info, to: replacement)
            var connector = base
            var launched = 0, ownerChecks = 0
            connector.ownerPresent = { _ in ownerChecks += 1; return ownerChecks == 1 }
            connector.connect = { _ in launched == 0 ? client : fresh }
            let connected = try connector.obtain { launched += 1 }
            XCTAssertTrue(connected === fresh)
            XCTAssertEqual(launched, 1)
            XCTAssertEqual(ownerChecks, 2)
            let reader = AppAgentFrameReader(peer)
            XCTAssertEqual(try reader.readLine(until: AppAgentWire.now + 1), #"{"kind":"agentInfo"}"#)
            XCTAssertEqual(try reader.readLine(until: AppAgentWire.now + 1), #"{"kind":"terminate"}"#)
        }
    }

    func testRetirementCannotRaceAnAdmittedOrQueuedCall() {
        let gate = AppAgentActivity()
        XCTAssertTrue(gate.begin())
        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.retireIfAlone())
        gate.end()
        XCTAssertTrue(gate.retireIfAlone())
        gate.end()
        XCTAssertFalse(gate.begin())
    }

    func testProtocolProbeDisconnectNeedsNoExclusiveCleanup() throws {
        try AppAgentAdmission.shared.withAdmission(.exclusive) {
            let (client, peer) = try socketPair()
            let connection = AppAgentConnection(fileDescriptor: peer, activity: AppAgentActivity())
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { connection.run(); finished.signal() }
            let info = try client.request(["kind": "agentInfo"])
            XCTAssertNotNil(info["processStartTime"])
            let request = #"{"jsonrpc":"2.0","id":"probe","method":"ping"}"#
            let reply = try client.request(["kind": "mcp", "line": request,
                                            "environment": ["OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0"]], rpcID: "probe")
            XCTAssertNotNil(reply["response"])
            client.disconnect()
            XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
            XCTAssertEqual(AppAgentAdmission.shared.waitingCount, 0)
        }
    }

    func testReconnectRefusalAndMismatchedReplyKeepRPCIdentityWithoutReplayingInput() throws {
        let line = #"{"jsonrpc":"2.0","id":"22","method":"tools/call"}"#
        var socket: AppAgentSocketClient?
        var connections = 0
        func send(_ connect: () throws -> AppAgentSocketClient) throws -> [String: Any] {
            let response = try XCTUnwrap(MacOSAppAgentProxy.forward(
                line: line, token: RequestCancellation(), environment: [:], client: &socket,
                connect: { connections += 1; return try connect() }
            ))
            let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
            XCTAssertEqual(rpc["id"] as? String, "22")
            return rpc
        }
        let busy = try send { throw AppAgentUnavailable() }
        let notSent = try XCTUnwrap(busy["error"] as? [String: Any])
        XCTAssertEqual((notSent["data"] as? [String: Any])?["delivery_state"] as? String, "not_sent")
        let (wrong, peer) = try socketPair()
        defer { close(peer) }
        try sendFrame(["response": #"{"jsonrpc":"2.0","id":22,"result":{}}"#], to: peer)
        let lost = try send { wrong }
        let unknown = try XCTUnwrap(lost["error"] as? [String: Any])
        XCTAssertEqual((unknown["data"] as? [String: Any])?["delivery_state"] as? String, "outcome_unknown")
        XCTAssertEqual(connections, 2)
        let reader = AppAgentFrameReader(peer)
        XCTAssertNotNil(try reader.readLine(until: AppAgentWire.now + 1))
        XCTAssertNil(try reader.readLine(until: AppAgentWire.now + 1))
        let (replacement, next) = try socketPair()
        defer { close(next) }
        try sendFrame(["response": #"{"jsonrpc":"2.0","id":"22","result":{}}"#], to: next)
        XCTAssertNotNil(try send { replacement }["result"])
        XCTAssertEqual(connections, 3)
    }

    func testBoundedReaderSeparatesCoalescedFramesAndRejectsOversizeOrTruncatedInput() throws {
        for tail in [Data("123456789\n".utf8), Data("123".utf8), Data([0xff, 10])] {
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
            defer { close(fds[0]); close(fds[1]) }
            let payload = Data("12345678\nabc\n".utf8) + tail
            XCTAssertEqual(payload.withUnsafeBytes { send(fds[0], $0.baseAddress, $0.count, 0) }, payload.count)
            shutdown(fds[0], SHUT_WR)
            let reader = AppAgentFrameReader(fds[1], limit: 8)
            XCTAssertEqual(try reader.readLine(), "12345678")
            XCTAssertEqual(try reader.readLine(), "abc")
            XCTAssertThrowsError(try reader.readLine())
        }
    }
}

extension AppAgentProxyTests {
    func testConnectionLimitRefusesOnlyTheExtraClientAndPreservesTheListener() throws {
        let root = URL(fileURLWithPath: "/tmp/gs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("private.sock").path
        let idle = AgentIdleClock(idleLimit: 0, onExit: {})
        let listener = try AppAgentSocketListener(path: path, idle: idle)
        listener.start()
        defer { listener.stop() }

        var sessions: [AppAgentSocketClient] = []
        defer { sessions.forEach { $0.disconnect() } }
        for _ in 0..<AppAgentAdmission.connectionLimit {
            let client = try XCTUnwrap(AppAgentSocketClient.connect(path: path))
            sessions.append(client)
            XCTAssertNotNil(try client.request(["kind": "agentInfo"], timeout: 2)["processStartTime"])
        }
        let connector = AppAgentConnector(path: path, appURL: root.appendingPathComponent("Fixture.app"))
        XCTAssertThrowsError(try connector.obtain { XCTFail("An overloaded listener was replaced") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertNotNil(try sessions[0].request(["kind": "agentInfo"], timeout: 2)["processStartTime"])
        sessions.removeLast().disconnect()
        let deadline = AppAgentWire.now + 2
        var admitted = false
        while !admitted && AppAgentWire.now < deadline {
            if let client = AppAgentSocketClient.connect(path: path),
               let info = try? client.request(["kind": "agentInfo"], timeout: 1) {
                admitted = info["processStartTime"] != nil
            } else { Thread.sleep(forTimeInterval: 0.01) }
        }
        XCTAssertTrue(admitted)
    }

    func testExpiredRPCDoesNotConnectOrReceiveAnUncertainDelivery() throws {
        var client: AppAgentSocketClient?
        let line = #"{"jsonrpc":"2.0","id":"expired","method":"ping"}"#
        let response = try XCTUnwrap(MacOSAppAgentProxy.forward(
            line: line, token: RequestCancellation(), environment: [:], client: &client, deadline: 0,
            connect: { XCTFail("An expired request must not connect"); throw AppAgentUnavailable() }
        ))
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        XCTAssertEqual(rpc["id"] as? String, "expired")
        let error = try XCTUnwrap(rpc["error"] as? [String: Any])
        XCTAssertEqual((error["data"] as? [String: Any])?["delivery_state"] as? String, "not_sent")
    }

    func testWireDeadlineIncludesQueueTimeAndClampsLegacyOrOversizedBudgets() throws {
        XCTAssertEqual(try AppAgentWire.workDeadline(for: [:], at: 100), 216)
        XCTAssertEqual(try AppAgentWire.workDeadline(for: ["deadlineUptime": 300], at: 100), 216)
        XCTAssertEqual(try AppAgentWire.workDeadline(for: ["deadlineUptime": 131], at: 100), 131)
        for invalid: Any in [true, "125", 99, Double.nan] {
            XCTAssertThrowsError(try AppAgentWire.workDeadline(for: ["deadlineUptime": invalid], at: 100))
        }

        let (client, peer) = try socketPair(requestTimeout: timeval(tv_sec: 120, tv_usec: 0))
        defer { close(peer) }
        try sendFrame(["response": #"{"jsonrpc":"2.0","id":9,"result":{}}"#], to: peer)
        let line = #"{"jsonrpc":"2.0","id":9,"method":"ping"}"#
        var socket: AppAgentSocketClient? = client
        let end = AppAgentWire.now + 80
        let result = MacOSAppAgentProxy.forward(
            line: line, token: RequestCancellation(), environment: [:], client: &socket, deadline: end,
            connect: { XCTFail("Reconnected a healthy socket"); throw AppAgentUnavailable() }
        )
        XCTAssertNotNil(result)
        let raw = try XCTUnwrap(AppAgentFrameReader(peer).readLine(until: AppAgentWire.now + 1))
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(frame["deadlineUptime"] as? Double), end - 4, accuracy: 0.01)
    }

    func testAgentRejectsExpiredWireRequestAndStillServesTheNextOne() throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let client = AppAgentChannel(owning: descriptors[0], readLimit: AppAgentWire.responseLimit)
        defer { client.interrupt() }
        let connection = AppAgentConnection(fileDescriptor: descriptors[1], activity: AppAgentActivity())
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { connection.run(); finished.signal() }
        func request(_ id: Int, deadline: Double) throws -> [String: Any] {
            let line = #"{"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#
            let data = try JSONSerialization.data(withJSONObject: [
                "kind": "mcp", "line": line, "deadlineUptime": deadline,
                "environment": ["OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0"],
            ])
            try client.sendFrame(data, until: AppAgentWire.now + 1)
            let raw = try XCTUnwrap(client.reader.readLine(until: AppAgentWire.now + 2))
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let response = try XCTUnwrap(frame["response"] as? String)
            let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
            XCTAssertEqual(rpc["id"] as? Int, id)
            return rpc
        }
        let expired = try request(77, deadline: AppAgentWire.now - 1)
        let error = try XCTUnwrap(expired["error"] as? [String: Any])
        XCTAssertEqual((error["data"] as? [String: Any])?["delivery_state"] as? String, "not_sent")
        XCTAssertNotNil(try request(78, deadline: AppAgentWire.now + 10)["result"])
        client.interrupt()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    }
}

extension AppAgentProxyTests {
    func testDisconnectCleanupBelongsToTheLastUserOfAnIdentity() {
        let activity = AppAgentActivity()
        activity.openTurn("one")
        activity.openTurn("one")
        activity.openTurn("two")
        XCTAssertFalse(activity.releaseTurn("one"))
        XCTAssertTrue(activity.releaseTurn("two"))
        XCTAssertFalse(activity.hasTurn("two"))
        XCTAssertTrue(activity.hasTurn("one"))
        XCTAssertTrue(activity.releaseTurn("one"))
        // Another connection opens the same turn before the first
        // connection receives exclusive permission to clean up.
        activity.openTurn("one")
        XCTAssertTrue(activity.hasTurn("one"))
        XCTAssertTrue(activity.releaseTurn("one"))
        XCTAssertFalse(activity.hasTurn("one"))
        XCTAssertFalse(activity.releaseTurn("one"))
    }

    func testOneConnectionCannotAdoptAnotherClientsObservations() throws {
        let (client, peer) = try socketPair()
        let connection = AppAgentConnection(fileDescriptor: peer, activity: AppAgentActivity())
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { connection.run(); finished.signal() }
        defer { client.disconnect(); XCTAssertEqual(finished.wait(timeout: .now() + 2), .success) }
        func ping(_ id: Int, as name: String) throws -> [String: Any] {
            let frame = try client.request([
                "kind": "mcp",
                "line": #"{"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#,
                "environment": ["OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0", "OPEN_COMPUTER_USE_CLIENT": name],
            ], rpcID: id)
            let raw = try XCTUnwrap(frame["response"] as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        }
        XCTAssertNotNil(try ping(1, as: "one")["result"])
        let refused = try ping(2, as: "two")
        XCTAssertEqual(refused["id"] as? Int, 2)
        let error = try XCTUnwrap(refused["error"] as? [String: Any])
        XCTAssertEqual((error["data"] as? [String: Any])?["delivery_state"] as? String, "not_sent")
        XCTAssertNotNil(try ping(3, as: "one")["result"])
    }
}
