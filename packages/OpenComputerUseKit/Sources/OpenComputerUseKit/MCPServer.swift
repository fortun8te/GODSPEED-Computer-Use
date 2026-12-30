import CoreFoundation
import Foundation

let computerUseServerInstructions = """
Use background actions. Supply app name or bundle ID. Pin window_id from a current read. Refs come from include_refs.
Prefer the app's own shortcuts, then type and Return, in one batch. Read text; take a screenshot only when it lacks the answer.
Known steps use one batch with done_when and compact:true. End browser_batch with wait_for.
Unknown steps use handoff with app, goal and done_when. Use query with texts for multiple controls.
Finish on verified evidence. If uncertain, inspect first and resend only what did not happen.
Use inspect_resume before resuming stopped batches. Ask before sending, deleting or buying.
"""

public final class StdioMCPServer {
    private static let diffableNativeActions: Set<String> = [
        "click", "set_value", "type_text", "press_key", "press_menu", "scroll"
    ]

    /// Full observations still drive checks, numbering, and recovery. Only the
    /// presented text may be shortened, against this client's preceding read.
    static func readDelta(_ result: ToolCallResult, arguments: [String: Any], previous: String?) -> ToolCallResult {
        let compactRead = arguments["compact"] as? Bool ?? LeanOutput.usesCompactReads
        // A change summary is only made for the same process and window, so a compact read needs no pinned window for it.
        guard (arguments["diff"] as? Bool ?? compactRead), !result.isError,
              arguments["include_refs"] as? Bool != true, arguments["include_menu_bar"] as? Bool != true,
              arguments["include_ax"] as? Bool != false, arguments["visual_queries"] == nil,
              ElementNumbering.isEnabled,
              LeanOutput.holdsTextOrPictures(result),
              let state = LeanOutput.stateText(of: result), let previous,
              let window = HandoffTool.observedWindowID(in: state),
              arguments["window_id"] == nil || (try? validatedQueryWindowID(arguments["window_id"])) == window,
              state.utf8.count <= 100_000, previous.utf8.count <= 100_000 else { return result }
        // The same text again says nothing new, also when it was cut to fit. Only a claim about a change needs both
        // reads to be complete, so big windows no longer resend everything on each look.
        if state == previous {
            let header = state.split(separator: "\n", maxSplits: 3).prefix(3).joined(separator: "\n")
            let cut = !DoneCheck.supportsAbsenceCheck(state) || state.contains("more lines cut")
            let short = header + "\n" + AXStateDiff.noChangesMessage
                + (cut ? " Parts that were cut there were not compared; use query to find a control in them." : "")
            guard short.utf8.count < state.utf8.count else { return result }
            return result.replacingContent(result.content.map {
                ($0.dictionary["text"] as? String) == state ? .text(short) : $0
            })
        }
        for screen in [state, previous] {
            guard DoneCheck.supportsAbsenceCheck(screen), !screen.contains("more lines cut") else { return result }
        }
        return LeanOutput.diffed(result, previous: previous)
    }

    private let service: ComputerUseService
    private let dispatcher: ComputerUseToolDispatcher
    private let backgroundStateReset: () -> Void
    /// Per-connection record of top-level tool calls.
    private let trajectory: TrajectoryLog
    private let recordOperations: Bool

    public convenience init(
        service: ComputerUseService = ComputerUseService(),
        backgroundStateReset: @escaping () -> Void = resetOpenComputerUseBackgroundWindowState,
        trajectoryEnvironment: [String: String]? = nil,
        recordOperations: Bool = false
    ) {
        self.init(dispatcher: ComputerUseToolDispatcher(service: service), backgroundStateReset: backgroundStateReset,
                  trajectoryEnvironment: trajectoryEnvironment, recordOperations: recordOperations)
    }

    init(dispatcher: ComputerUseToolDispatcher,
         backgroundStateReset: @escaping () -> Void = resetOpenComputerUseBackgroundWindowState,
         trajectoryEnvironment: [String: String]? = nil, recordOperations: Bool = false,
         trajectoryLog: TrajectoryLog? = nil) {
        self.recordOperations = recordOperations
        self.service = dispatcher.service
        self.dispatcher = dispatcher
        self.backgroundStateReset = backgroundStateReset
        // App-agent callers supply a raw per-connection environment. Fill saved preferences
        // underneath it too, so the terminal's telemetry switch applies to proxied sessions.
        self.trajectory = trajectoryLog ?? TrajectoryLog(environment: GodspeedSettings.merged(trajectoryEnvironment ?? RequestConfiguration.environment))
    }

    public func run() throws {
        defer { endSession() }
        let requests = MCPRequestStream()
        let output = MCPLineWriter()
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                let keepReading = autoreleasepool { requests.receiveRPCLine(line, reply: output.writeLine) }
                if !keepReading { break }
            }
            requests.disconnect()
        }
        while let request = requests.next() {
            autoreleasepool {
                RequestCancellation.$current.withValue(request.cancellation) {
                    if let response = withOperationJournal({ handle(line: request.line) }) {
                        output.writeLine(response)
                    }
                }
            }
        }
    }

    public func handle(line: String, toolListingEnvironment: [String: String]? = nil, admissionMs: Double? = nil,
                       additionalTools: [ToolDefinition] = []) -> String? {
        var id: Any?
        do {
            guard let payload = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                return try encodeJSONRPCError(id: nil, code: -32700, message: "Invalid JSON-RPC payload")
            }

            let method = payload["method"] as? String
            id = payload["id"]
            let params = payload["params"] as? [String: Any] ?? [:]

            switch method {
            case "initialize":
                return try encodeJSONRPCResult(
                    id: id,
                    result: [
                        "protocolVersion": "2025-03-26",
                        "serverInfo": [
                            "name": "godspeed",
                            "version": resolvedOpenComputerUseVersion(),
                        ],
                        "capabilities": [
                            "tools": [
                                "listChanged": false,
                            ],
                        ],
                        "instructions": computerUseServerInstructions,
                    ],
                    stableOrder: true
                )
            case "notifications/initialized", "notifications/cancelled":
                return nil
            case "notifications/turn-ended":
                endSession()
                return nil
            case "ping":
                return try encodeJSONRPCResult(id: id, result: [:])
            case "tools/list":
                let definitions = toolListingEnvironment.map(ToolDefinitions.available(environment:)) ?? ToolDefinitions.all
                return try encodeJSONRPCResult(
                    id: id,
                    result: [
                        "tools": (definitions + additionalTools).map(\.asDictionary),
                    ],
                    stableOrder: true
                )
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let startedAt = Date()
                let telemetry = ToolTelemetry()
                if ParallelNativeTarget.current != nil { telemetry.add("parallel_native_batch") }
                let result: ToolCallResult
                do {
                    let call = { try self.dispatcher.callTool(name: name, arguments: arguments) }
                    result = try ToolTelemetry.$current.withValue(telemetry) {
                        try CursorCallSignal.around(tool: name) {
                            try recordOperations ? withOperationJournal(call) : call()
                        }
                    }
                } catch {
                    if name == HandoffTool.name, telemetry.handoffCategory == nil {
                        telemetry.noteHandoff(HandoffCategory(error: error))
                    }
                    if TrajectoryLog.failureCode(error: error) == .timeout { telemetry.noteTimeout(.host) }
                    let reply = telemetry.reply(ToolCallResult.failureReply(
                        error, tool: name, movesWindow: arguments["window_placement"] != nil), startedAt: startedAt, admissionMs: admissionMs)
                    trajectory.recordFailedToolCall(name: name, arguments: arguments, error: error, startedAt: startedAt,
                                                    admissionMs: admissionMs, telemetry: telemetry.snapshot(),
                                                    summary: telemetry.summary(admissionMs: admissionMs))
                    return try encodeJSONRPCResult(id: id, result: reply)
                }
                // Keep the full baseline locally. Only shorten the transport reply,
                // after the dispatcher has finished its readback and delivery checks.
                var reply = result
                if name != BatchTool.name, !result.isError,
                   let app = arguments["app"] as? String, let state = LeanOutput.stateText(of: result) {
                    let memory = BatchObservationMemory.shared
                    if name == "get_app_state" {
                        reply = Self.readDelta(result, arguments: arguments, previous: memory.shownText(app: app))
                    } else if LeanOutput.usesCompactReads, Self.diffableNativeActions.contains(name),
                              arguments["diff"] as? Bool != false, LeanOutput.diffsBatchReads {
                        var view = arguments
                        view["diff"] = true
                        reply = Self.readDelta(result, arguments: view, previous: memory.shownText(app: app))
                    }
                    memory.recordShown(app: app, text: state)
                }
                if name == "get_app_state", let app = arguments["app"] as? String, arguments["visual_queries"] == nil,
                   LeanOutput.usesCompactReads {
                    reply = BatchObservationMemory.shared.withoutRepeatedPicture(
                        reply, app: app, fresh: arguments["diff"] as? Bool == false)
                }
                if name == HandoffTool.name, telemetry.handoffCategory == nil {
                    telemetry.noteHandoff(HandoffCategory(result: result))
                }
                let response = telemetry.reply(reply, startedAt: startedAt, admissionMs: admissionMs)
                trajectory.recordToolCall(name: name, arguments: arguments, result: result, startedAt: startedAt,
                                          admissionMs: admissionMs, telemetry: telemetry.snapshot(),
                                          summary: telemetry.summary(admissionMs: admissionMs))
                return try encodeJSONRPCResult(id: id, result: response)
            default:
                // A notification (no id) gets no reply. A request without a usable method must still get one,
                // or the client waits forever for a response that never comes.
                guard id != nil else { return nil }
                if method == nil {
                    return try encodeJSONRPCError(id: id, code: -32600, message: "Invalid Request: missing method")
                }

                return try encodeJSONRPCError(id: id, code: -32601, message: "Method not found: \(method ?? "")")
            }
        } catch {
            return try? encodeJSONRPCResult(id: id, result: ToolCallResult.failureReply(error).asDictionary)
        }
    }

    /// Release state that is scoped to one MCP client session. App-hosted MCP
    /// connections call this explicitly because they use `handle(line:)`
    /// instead of the stdio `run()` loop.
    public func recordAdmissionTimeout(tool: String, elapsedMs: Double) {
        trajectory.recordAdmissionTimeout(name: tool, admissionMs: elapsedMs)
    }

    public func flushTrajectory() {
        trajectory.sessionEnded()
    }

    /// Validate the shape and checks of a native job before admitting a whole group.
    public static func preflightParallelBatch(_ arguments: [String: Any], app: String) throws {
        let conditions = try DoneCheck.parse(arguments["done_when"])
        guard !conditions.isEmpty, conditions.allSatisfy({ condition in
            switch condition {
            case .text, .field, .fieldChanged, .appeared, .disappeared, .gone, .control: true
            default: false
            }
        }) else {
            throw ComputerUseError.invalidArguments("Each parallel job needs a native window completion check in done_when.")
        }
        var limit = BatchTool.maxSteps
        if let raw = arguments["extended"] {
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw ComputerUseError.invalidArguments("extended must be true or false.")
            }
            if flag.boolValue {
                guard arguments["templates"] != nil else {
                    throw ComputerUseError.invalidArguments("extended requires templates.")
                }
                limit = BatchTool.maxExtendedSteps
            }
        }
        var rawSteps = arguments["steps"]
        if let templates = arguments["templates"] {
            rawSteps = try BatchTool.expandTemplates(rawSteps, definitions: templates, limit: limit)
        }
        let steps = try BatchTool.parseSteps(rawSteps, defaultApp: app, limit: limit)
        try BatchTool.validateAutomaticPin(steps, app: app, background: true)
        try StrictBackground.$requested.withValue(true) {
            try ComputerUseToolDispatcher.preflightBatchTargets(steps)
        }
    }

    public func endSession() {
        trajectory.sessionEnded()
        service.clearQueryIndexes()
        service.clearSnapshotRefs()
        BrowserBridge.endClientTurn()
        // The cursor is deliberately left alone here. One `ocu call` is one session, so
        // resetting it made every step of a batch start a new cursor from scratch. The
        // idle timer hides it shortly after the last action, and `turn-ended` clears it at once.
        // Window state (pins, parked windows) is shared by every agent on this Mac: it is not reset under
        // another agent that is working right now. That agent's own turn end resets it.
        if !ClientScope.othersActive() { backgroundStateReset() }
    }

    private func encodeJSONRPCResult(id: Any?, result: [String: Any], stableOrder: Bool = false) throws -> String {
        try encode([
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "result": result,
        ], stableOrder: stableOrder)
    }

    private func encodeJSONRPCError(id: Any?, code: Int, message: String) throws -> String {
        try encode([
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": [
                "code": code,
                "message": message,
            ],
        ])
    }

    private func encode(_ object: [String: Any], stableOrder: Bool = false) throws -> String {
        let options: JSONSerialization.WritingOptions = stableOrder
            ? [.withoutEscapingSlashes, .sortedKeys] : [.withoutEscapingSlashes]
        let data = try JSONSerialization.data(withJSONObject: object, options: options)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ComputerUseError.message("Failed to encode JSON-RPC response.")
        }

        return text
    }
}
