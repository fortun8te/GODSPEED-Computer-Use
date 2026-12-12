import CoreFoundation
import Dispatch
import Foundation
import OpenComputerUseKit

/// One MCP request, with a work slot and independent observation state for each native job.
enum AppAgentNativeGroup {
    static let name = "parallel_batches"
    static let definition = ToolDefinition(
        name: name,
        description: "Use for independent native jobs in different running apps. Each job takes batch arguments with an exact bundle ID, steps and done_when. Jobs run concurrently and return separate receipts.",
        annotations: ["destructiveHint": false, "openWorldHint": false],
        inputSchema: [
            "type": "object", "required": ["jobs"], "additionalProperties": false,
            "properties": ["jobs": ["type": "array", "minItems": 2, "maxItems": 3, "items": ["type": "object"]]],
        ]
    )

    struct Job: Sendable {
        let app: String
        let line: String
    }

    static func prepare(_ arguments: [String: Any]) throws -> [Job] {
        guard Set(arguments.keys) == ["jobs"], let jobs = arguments["jobs"] as? [[String: Any]],
              (2...3).contains(jobs.count) else {
            throw ComputerUseError.invalidArguments("parallel_batches requires 2 or 3 native jobs.")
        }
        let flags = ["parallel", "strict_background", "pin_window"]
        var seen = Set<String>()
        return try jobs.enumerated().map { index, supplied in
            var args = supplied
            for key in flags {
                if let raw = args[key] {
                    guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else {
                        throw ComputerUseError.invalidArguments("Job \(index + 1): \(key) must be true when supplied.")
                    }
                }
                args[key] = true
            }
            if args["compact"] == nil { args["compact"] = true }
            if args["return_state"] == nil { args["return_state"] = false }
            let payload: [String: Any] = [
                "jsonrpc": "2.0", "id": index + 1, "method": "tools/call",
                "params": ["name": "batch", "arguments": args],
            ]
            guard let app = AppAgentNativeBatch.eligibleApp(payload), seen.insert(app.lowercased()).inserted else {
                throw ComputerUseError.invalidArguments("Job \(index + 1) must use a distinct app and named native steps.")
            }
            try StdioMCPServer.preflightParallelBatch(args, app: app)
            let line = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            return Job(app: app, line: line)
        }
    }

    struct Result {
        let app: String
        let content: [[String: Any]]
        let metadata: [String: Any]
        let failed: Bool
        let delivery: DeliveryState
        let started: Double
        let finished: Double

        init(app: String, line: String?, started: Double, finished: Double) {
            self.app = app
            self.started = started
            self.finished = finished
            let rpc = line.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            let result = rpc?["result"] as? [String: Any]
            metadata = result?["_meta"] as? [String: Any] ?? [:]
            let batch = metadata["godspeed/batch"] as? [String: Any]
            delivery = (metadata["godspeed/delivery_state"] as? String).flatMap(DeliveryState.init(rawValue:)) ?? .outcomeUnknown
            // Group preflight requires an explicit completion check in every
            // job. A successful send or an already-present label is not proof.
            let incomplete = batch?["completion"] as? String != "verified" || batch?["not_run"] as? Int != 0
                || delivery != .verified
            failed = result?["isError"] as? Bool != false || batch?["stop"] != nil || incomplete
            var parts = result?["content"] as? [[String: Any]] ?? []
            if failed && (parts.isEmpty || (result?["isError"] as? Bool == false && batch?["stop"] == nil)) {
                parts.append(["type": "text", "text": "Job completion was not confirmed. Inspect this window before retrying."])
            }
            content = parts
        }

        init(app: String, notSent message: String, time: Double) {
            self.app = app
            content = [["type": "text", "text": message]]
            metadata = [:]
            failed = true
            delivery = .notSent
            started = time
            finished = time
        }
    }

    private final class Results: @unchecked Sendable {
        let lock = NSLock()
        var values: [Int: Result] = [:]
    }

    static func run(
        arguments: [String: Any], id: Any, client: String?, environment: [String: String], lockedUse: LockedUseConnection
    ) throws -> String {
        let jobs = try prepare(arguments)
        let targets = try jobs.map { job in
            guard let target = ParallelNativeTarget.resolve(job.app) else {
                throw ComputerUseError.invalidArguments("Parallel job app must identify one running process: \(job.app).")
            }
            return target
        }
        let pids = Set(targets.map(\.pid))
        guard pids.count == targets.count else {
            throw ComputerUseError.invalidArguments("Parallel jobs must target different app processes.")
        }
        var config = environment
        config["OPEN_COMPUTER_USE_BACKGROUND_ONLY"] = "1"
        config["OPEN_COMPUTER_USE_FOCUS_BORROW"] = "0"
        let workerConfig = config
        let cancellation = RequestCancellation.current
        let deadline = RequestDeadline.current
        let collected = Results()
        let origin = ProcessInfo.processInfo.systemUptime
        try ClientScope.with(client) {
            try AppAgentAdmission.shared.withAdmission(.nativeGroup(client: ClientScope.current, pids: pids), timeout: 30) {
                try lockedUse.performParallelBrowserOperation {
                    DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                        let job = jobs[i]
                        func now() -> Double { (ProcessInfo.processInfo.systemUptime - origin) * 1000 }
                        let result: Result
                        do {
                            let started = now()
                            let line: String? = try withWorker(deadline: deadline, cancellation: cancellation) {
                                try lockedUse.validateParallelBrowserOperation()
                                let server = StdioMCPServer(trajectoryEnvironment: workerConfig, recordOperations: true)
                                defer { server.flushTrajectory() }
                                return try AppAgentEnvironment.withConfiguration(workerConfig, validate: {
                                    try lockedUse.validateParallelBrowserOperation()
                                }) {
                                    targets[i].withScope { server.handle(line: job.line, admissionMs: started) }
                                }
                            }
                            result = Result(app: job.app, line: line, started: started, finished: now())
                        } catch {
                            result = Result(app: job.app, notSent: error.localizedDescription + " Nothing was sent.", time: now())
                        }
                        collected.lock.withLock { collected.values[i] = result }
                    }
                }
            }
        }
        let results = collected.lock.withLock {
            jobs.indices.map { index in
                collected.values[index] ?? Result(app: jobs[index].app, line: nil, started: 0,
                                                   finished: (ProcessInfo.processInfo.systemUptime - origin) * 1000)
            }
        }
        return try reply(id: id, results: results)
    }

    static func withWorker<T>(
        deadline: TimeInterval?, cancellation: RequestCancellation?, _ body: () throws -> T
    ) throws -> T {
        try RequestCancellation.$current.withValue(cancellation) {
            try RequestDeadline.withDeadline(deadline) {
                try RequestCancellation.check(delivery: .notSent)
                guard (RequestDeadline.remaining ?? .infinity) > 0 else { throw AppAgentAdmission.Timeout() }
                return try ClientScope.withWorker(body)
            }
        }
    }

    static func reply(id: Any, results: [Result]) throws -> String {
        let delivery: DeliveryState =
            results.contains { $0.delivery == .outcomeUnknown } ? .outcomeUnknown
            : results.allSatisfy { !$0.failed && $0.delivery == .verified } ? .verified
            : results.allSatisfy { $0.delivery == .notSent } ? .notSent : .acknowledged
        let content = results.flatMap { result -> [[String: Any]] in
            [["type": "text", "text": "App \(result.app)"]] + result.content
        }
        let receipts: [[String: Any]] = results.map {
            ["app": $0.app, "is_error": $0.failed, "delivery_state": $0.delivery.rawValue,
             "started_ms": $0.started, "finished_ms": $0.finished, "metadata": $0.metadata]
        }
        let reply: [String: Any] = [
            "jsonrpc": "2.0", "id": id, "result": [
                "content": content,
                "isError": results.contains(where: \.failed),
                "structuredContent": ["jobs": receipts],
                "_meta": Dictionary(uniqueKeysWithValues: delivery.metadata.map { ("godspeed/\($0.key)", $0.value) }),
            ],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: reply) {
            return String(decoding: data, as: UTF8.self)
        }
        let failure = MacOSAppAgentProxy.mcpFailureReply(
            id: id, message: "Could not encode the parallel job receipts. Inspect each window before retrying.", delivery: .outcomeUnknown
        )
        return String(decoding: try JSONSerialization.data(withJSONObject: failure), as: UTF8.self)
    }
}
