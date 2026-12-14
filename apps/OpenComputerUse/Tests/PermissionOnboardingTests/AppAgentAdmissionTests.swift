import Dispatch
import Foundation
import OpenComputerUseKit
import XCTest
@testable import OpenComputerUse

final class AppAgentAdmissionTests: XCTestCase {
    func testAdmissionSharesTheCallerDeadlineWithoutExtendingIt() throws {
        let clock = Clock()
        let gate = AppAgentAdmission(environment: [:], now: { clock.read() })
        let finished = DispatchSemaphore(value: 0)
        try gate.withAdmission(.exclusive) {
            DispatchQueue.global().async {
                defer { finished.signal() }
                do {
                    try RequestDeadline.withDeadline(101) {
                        try RequestDeadline.withDeadline(140) {
                            XCTAssertEqual(RequestDeadline.current, 101)
                            try gate.withAdmission(.nativeRead(client: "waiting"), timeout: 15) {
                                XCTFail("Dispatch exceeded the outer deadline")
                            }
                        }
                    }
                } catch { XCTAssertTrue(error is AppAgentAdmission.Timeout) }
                XCTAssertNil(RequestDeadline.current)
            }
            XCTAssertTrue(waitForQueue(gate, count: 1))
            clock.advance(2)
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        try RequestDeadline.withDeadline(101) {
            XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
        }
        try gate.withAdmission(.exclusive, timeout: 0) {}
    }

    func testParallelWorkersReinstallTheDeadlineAndCancellationForThisJobOnly() throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        let token = RequestCancellation()
        DispatchQueue.concurrentPerform(iterations: 3) { _ in
            let previous = ClientScope.current
            do {
                try AppAgentNativeGroup.withWorker(deadline: deadline, cancellation: token) {
                    XCTAssertEqual(RequestDeadline.current, deadline)
                    XCTAssertTrue(RequestCancellation.current === token)
                    XCTAssertNotEqual(previous, ClientScope.current)
                }
            } catch { XCTFail("Worker ran out of budget") }
            XCTAssertEqual(previous, ClientScope.current)
            XCTAssertNil(RequestDeadline.current)
        }
        XCTAssertThrowsError(try AppAgentNativeGroup.withWorker(deadline: 0, cancellation: token) {
            XCTFail("Expired worker was dispatched")
        })
        token.cancel()
        XCTAssertThrowsError(try AppAgentNativeGroup.withWorker(deadline: deadline, cancellation: token) {
            XCTFail("Cancelled worker was dispatched")
        })
    }

    func testQueuedGroupEventuallyReservesTheSlotsItNeeds() throws {
        let gate = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_READS": "3"])
        let group = DispatchSemaphore(value: 0)
        try gate.withAdmission(.nativeBatch(client: "first", pid: 10)) {
            DispatchQueue.global().async {
                do {
                    try gate.withAdmission(.nativeGroup(client: "all", pids: [20, 30, 40]), timeout: 5) { _ = group.signal() }
                } catch { XCTFail("Waiting group lost admission: \(error)") }
            }
            XCTAssertTrue(waitForQueue(gate, count: 1))
            for _ in 0..<2 {
                try gate.withAdmission(.nativeBatch(client: "small", pid: 50), timeout: 0) {}
            }
            XCTAssertThrowsError(try gate.withAdmission(.nativeBatch(client: "small", pid: 50), timeout: 0) {})
        }
        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
    }

    func testParallelCompletionRequiresEvidenceFromEveryJobEvenAfterAcknowledgedWrites() throws {
        func worker(_ check: String?, _ delivery: DeliveryState) throws -> AppAgentNativeGroup.Result {
            var batch: [String: Any] = ["not_run": 0, "total_steps": 1, "step_summary": ["completed": 1]]
            batch["completion"] = check
            let metadata: [String: Any] = ["godspeed/batch": batch, "godspeed/delivery_state": delivery.rawValue]
            let result: [String: Any] = ["_meta": metadata, "isError": false,
                                        "content": [["type": "text", "text": "Action returned"]]]
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "result": result])
            return AppAgentNativeGroup.Result(app: "dev.fixture", line: String(decoding: data, as: UTF8.self),
                                              started: 0, finished: 1)
        }
        let good = try worker("verified", .verified)
        XCTAssertFalse(good.failed)
        for status: String? in [nil, "skipped", "weak_evidence", "unmet", "not_requested"] {
            let weak = try worker(status, .acknowledged)
            let line = try AppAgentNativeGroup.reply(id: "group", results: [good, weak])
            let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let result = try XCTUnwrap(rpc["result"] as? [String: Any])
            let metadata = try XCTUnwrap(result["_meta"] as? [String: Any])
            let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            let jobs = try XCTUnwrap(structured["jobs"] as? [[String: Any]])
            XCTAssertEqual(result["isError"] as? Bool, true, "\(String(describing: status))")
            XCTAssertEqual(jobs.compactMap { $0["is_error"] as? Bool }, [false, true])
            XCTAssertEqual(jobs.compactMap { $0["delivery_state"] as? String }, ["verified", "acknowledged"])
            XCTAssertEqual(metadata["godspeed/safe_retry"] as? String, "do_not_retry")
        }
        let unknown = try worker("verified", .outcomeUnknown)
        XCTAssertTrue(unknown.failed)
        XCTAssertEqual(unknown.delivery, .outcomeUnknown)
    }

    func testNativeGroupReservesEveryProcessAndWorkerSlot() throws {
        let gate = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_READS": "3"])
        try gate.withAdmission(.nativeGroup(client: "group", pids: [100, 200])) {
            XCTAssertThrowsError(try gate.withAdmission(.nativeBatch(client: "other", pid: 200), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.nativeGroup(client: "other", pids: [300, 400]), timeout: 0) {})
            XCTAssertNoThrow(try gate.withAdmission(.nativeBatch(client: "other", pid: 300), timeout: 0) {})
        }
        XCTAssertNoThrow(try gate.withAdmission(.nativeBatch(client: "other", pid: 200), timeout: 0) {})
    }

    func testNativeGroupPreflightsEveryJobBeforeDispatch() throws {
        let first: [String: Any] = ["app": "dev.fixture.first", "steps": [["tool": "click", "label": "Save"]],
                                    "done_when": ["text": "Saved"]]
        var second = first
        second["app"] = "dev.fixture.second"
        XCTAssertEqual(try AppAgentNativeGroup.prepare(["jobs": [first, second]]).map(\.app),
                       ["dev.fixture.first", "dev.fixture.second"])
        XCTAssertThrowsError(try AppAgentNativeGroup.prepare(["jobs": [first, first]]))
        var malformed = second
        malformed["steps"] = [["tool": "wait", "text": "Saved", "timeout_ms": true]]
        XCTAssertThrowsError(try AppAgentNativeGroup.prepare(["jobs": [first, malformed]]))
        malformed = second
        malformed["done_when"] = ["file_exists": "/tmp/out"]
        XCTAssertThrowsError(try AppAgentNativeGroup.prepare(["jobs": [first, malformed]]))
        malformed = second
        malformed["foreground"] = true
        XCTAssertThrowsError(try AppAgentNativeGroup.prepare(["jobs": [first, malformed]]))
    }

    func testGroupAllowsBoundControlWaitAndAccessiblePageOnlyAndChecksEveryLane() throws {
        let first: [String: Any] = [
            "app": "dev.fixture.studio", "done_when": ["control":"Week","state":"checked"],
            "steps": [["tool":"wait_for", "label":"Week", "condition":"enabled"], ["tool":"click","label":"Week"]]
        ]
        let second: [String: Any] = [
            "app":"dev.fixture.dispatch", "done_when":["appeared":"Filed"],
            "steps":[["tool":"scroll", "label":"Records", "direction":"down", "unit":"pages"]]
        ]
        XCTAssertEqual(try AppAgentNativeGroup.prepare(["jobs":[first,second]]).count, 2)
        for step in [
            ["tool":"wait_for","label":"Confirm","condition":"maybe"],
            ["tool":"wait_for","label":"Confirm","condition":"value_equals"],
            ["tool":"scroll","label":"Records","direction":"wrong"],
            ["tool":"scroll","label":"Records","direction":"down","unit":"points"],
            ["tool":"scroll","label":"Records","direction":"down","unit":"pages","app":"other"]
        ] {
            var broken = second
            broken["steps"] = [step]
            XCTAssertThrowsError(try AppAgentNativeGroup.prepare(["jobs":[first,broken]]))
        }
    }

    func testNativeBatchAdmissionIsExclusiveWithinOneProcess() throws {
        let gate = AppAgentAdmission(environment: [:])
        try gate.withAdmission(.nativeBatch(client: "first", pid: 101)) {
            XCTAssertNoThrow(try gate.withAdmission(.nativeBatch(client: "second", pid: 202), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.nativeBatch(client: "second", pid: 101), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.nativeBatch(client: "first", pid: 202), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.nativeRead(client: "second"), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
        }
    }

    func testNativeParallelEligibilityRefusesUnpinnedAndNonAccessibilityInput() {
        let parameters: [String: Any] = [
            "app": "dev.fixture.editor", "parallel": true, "strict_background": true, "pin_window": true,
            "steps": [["tool": "click", "label": "Save"]],
        ]
        func eligible(_ changes: [String: Any]) -> String? {
            AppAgentNativeBatch.eligibleApp([
                "method": "tools/call",
                "params": ["name": "batch", "arguments": parameters.merging(changes) { _, last in last }],
            ])
        }
        XCTAssertEqual(eligible([:]), "dev.fixture.editor")
        XCTAssertEqual(eligible(["goal": "Save the draft", "done_when": ["appeared": "Saved"]]),
                       "dev.fixture.editor")
        XCTAssertEqual(eligible(["goal": "Save the draft", "done_when": [["appeared": "Saved"]]]),
                       "dev.fixture.editor")
        for changes: [String: Any] in [
            ["pin_window": false], ["strict_background": 1], ["screenshot": true],
            ["goal": "Save the draft"], ["goal": "Save the draft", "done_when": []],
            ["steps": [["tool": "press_key", "key": "Return"]]],
            ["steps": [["tool": "click", "label": "Save", "app": "Finder"]]],
            ["steps": [["tool": "click", "label": "Save", "click_method": "sky_click"]]],
        ] {
            XCTAssertNil(eligible(changes), "\(changes)")
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 100
        func read() -> TimeInterval { lock.withLock { value } }
        func advance(_ amount: TimeInterval) { lock.withLock { value += amount } }
    }

    func testExpiredQueuedWorkDoesNotRunWhenAdmissionBecomesAvailable() throws {
        let clock = Clock()
        let gate = AppAgentAdmission(environment: [:], now: { clock.read() })
        let finished = DispatchSemaphore(value: 0)
        try gate.withAdmission(.exclusive) {
            DispatchQueue.global().async {
                defer { finished.signal() }
                do {
                    try gate.withAdmission(.exclusive, timeout: 1) {
                        XCTFail("Expired queued work reached dispatch")
                    }
                } catch {
                    XCTAssertTrue(error is AppAgentAdmission.Timeout, "\(error)")
                }
            }
            XCTAssertTrue(waitForQueue(gate, count: 1))
            clock.advance(2)
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(gate.waitingCount, 0)
        // An expired ticket must not retain or poison the released gate.
        try gate.withAdmission(.exclusive, timeout: 0) {}
    }

    func testInvalidAdmissionBudgetsNeverRunEvenWhenGateIsFree() {
        let gate = AppAgentAdmission(environment: [:])
        for timeout in [TimeInterval.nan, .infinity, -.infinity, -1] {
            XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: timeout) {
                XCTFail("Invalid admission budget reached dispatch")
            }) { error in XCTAssertTrue(error is AppAgentAdmission.Timeout) }
            XCTAssertEqual(gate.waitingCount, 0)
        }
        XCTAssertNoThrow(try gate.withAdmission(.exclusive, timeout: 0) {})
    }

    func testListAppsBypassesTheGateButNothingElseDoes() {
        func call(_ name: String, _ arguments: [String: Any] = [:]) -> [String: Any] {
            ["method": "tools/call", "params": ["name": name, "arguments": arguments]]
        }
        XCTAssertTrue(AppAgentDiscovery.accepts(call("list_apps")))
        XCTAssertFalse(AppAgentDiscovery.accepts(call("list_apps", ["x": 1])))
        XCTAssertFalse(AppAgentDiscovery.accepts(call("click", ["app": "Calculator"])))
        XCTAssertFalse(AppAgentDiscovery.accepts(["method": "tools/list"]))
        // The gate itself stays exclusive: a held desktop call still refuses a second desktop call.
        let gate = AppAgentAdmission()
        XCTAssertNoThrow(try gate.withAdmission(.exclusive) {
            XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
        })
    }

    func testWindowBoundMacReadsShareAdmissionButAnythingElseStaysExclusive() {
        func call(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
            ["method": "tools/call", "params": ["name": name, "arguments": arguments]]
        }
        let read = AppAgentAdmission.Mode.nativeRead(client: "a")
        XCTAssertEqual(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder", "window_id": 42, "compact": true]), client: "a"), read)
        XCTAssertEqual(AppAgentNativeRead.mode(call("query", ["app": "Finder", "text": "Save"]), client: "a"), read)
        XCTAssertEqual(AppAgentNativeRead.mode(call("query", ["app": "Finder", "role": "button", "window_id": 7]), client: "a"), read)
        // No window: the read may launch or activate the app.
        XCTAssertNil(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder"]), client: "a"))
        XCTAssertNil(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder", "window_id": true]), client: "a"))
        XCTAssertNil(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder", "window_id": 0]), client: "a"))
        // Moves windows, waits or asks a model.
        XCTAssertNil(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder", "window_id": 42, "window_placement": "agent_display"]), client: "a"))
        XCTAssertNil(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder", "window_id": 42, "settle_ms": 500]), client: "a"))
        XCTAssertNil(AppAgentNativeRead.mode(call("get_app_state", ["app": "Finder", "window_id": 42, "visual_queries": ["x"]]), client: "a"))
        // Aliased or unknown keys and actions stay exclusive.
        XCTAssertNil(AppAgentNativeRead.mode(call("query", ["application": "Finder", "text": "Save"]), client: "a"))
        XCTAssertNil(AppAgentNativeRead.mode(call("click", ["app": "Finder", "window_id": 42]), client: "a"))
        XCTAssertNil(AppAgentNativeRead.mode(call("query", ["app": " ", "text": "Save"]), client: "a"))

        let gate = AppAgentAdmission(environment: [:])
        XCTAssertFalse(read.canChangeObservedState)
        // Two agents read two apps at once; one agent still reads one thing at a time; desktop input waits.
        XCTAssertNoThrow(try gate.withAdmission(.nativeRead(client: "a")) {
            try gate.withAdmission(.nativeRead(client: "b"), timeout: 0) {
                try gate.withAdmission(.browserRead(client: "c"), timeout: 0) {}
            }
            XCTAssertThrowsError(try gate.withAdmission(.nativeRead(client: "a"), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
        })
        // Switched off: native reads queue like any desktop call.
        let off = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_NATIVE_READS": "0"])
        XCTAssertNoThrow(try off.withAdmission(.nativeRead(client: "a")) {
            XCTAssertThrowsError(try off.withAdmission(.nativeRead(client: "b"), timeout: 0) {})
        })
    }

    func testAllowsThreeDistinctReadersAndOnlyOnePerClient() throws {
        let gate = AppAgentAdmission()

        try gate.withAdmission(.browserRead(client: "a")) {
            XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: "a"), timeout: 0) {})
            XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: ""), timeout: 0) {})
            try gate.withAdmission(.browserRead(client: "b"), timeout: 0) {
                try gate.withAdmission(.browserRead(client: "c"), timeout: 0) {
                    XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: "d"), timeout: 0) {})
                    XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
                }
                try gate.withAdmission(.browserRead(client: "d"), timeout: 0) {}
            }
        }
    }

    func testTwoReadersOverlapThroughSeparateBrowserHelpers() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("godspeed-overlap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let executable = fixture.appendingPathComponent("obu-fixture")
        try """
        #!/usr/bin/python3
        import json, os, pathlib, sys, time

        root = pathlib.Path(os.environ["OBU_OVERLAP_DIR"])
        session = sys.argv[sys.argv.index("--session-id") + 1]
        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req:
                continue
            name = req.get("params", {}).get("name")
            result = {}
            if name == "tabs":
                (root / (session + ".ready")).touch()
                deadline = time.monotonic() + 5
                while len(list(root.glob("*.ready"))) < 2 and time.monotonic() < deadline:
                    time.sleep(0.01)
                ok = len(list(root.glob("*.ready"))) == 2
                text = json.dumps([{"id": 1, "url": "https://fixture.test/overlap"}]) if ok else "second reader never arrived"
                result = {"isError": not ok, "content": [{"type": "text", "text": text}]}
            print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": result}), flush=True)
            if name == "turn_ended":
                break
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let environment = [
            "OPEN_COMPUTER_USE_BROWSER": "1",
            "OPEN_COMPUTER_USE_OBU_BIN": executable.path,
            "OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0",
            "OBU_OVERLAP_DIR": fixture.path,
        ]
        let gate = AppAgentAdmission()
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let client = "overlap-\(UUID().uuidString.lowercased())-\(index)"
            let server = StdioMCPServer(backgroundStateReset: {}, trajectoryEnvironment: environment)
            do {
                try gate.withAdmission(.browserRead(client: client), timeout: 7) {
                    ClientScope.with(client) {
                        withBrowserRequestEnvironment(environment) {
                            let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"browser","arguments":{"action":"tabs"}}}"#
                            let reply = server.handle(line: line) ?? ""
                            XCTAssertTrue(reply.contains("fixture.test/overlap"), reply)
                            server.endSession()
                        }
                    }
                }
            } catch {
                XCTFail("Browser fixture read failed: \(error)")
            }
        }
        let ready = try FileManager.default.contentsOfDirectory(atPath: fixture.path).filter { $0.hasSuffix(".ready") }
        XCTAssertEqual(ready.count, 2)
    }

    func testWaitingPeekLeavesRoomForReadsAndYieldsToWriter() throws {
        let gate = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_READS": "2"])
        let finished = DispatchGroup()
        let writerRan = DispatchSemaphore(value: 0)
        let peekRan = DispatchSemaphore(value: 0)

        try gate.withAdmission(.browserPeek(client: "first")) {
            finished.enter()
            DispatchQueue.global().async {
                defer { finished.leave() }
                do {
                    try gate.withAdmission(.browserPeek(client: "second"), timeout: 5) {
                        XCTAssertEqual(writerRan.wait(timeout: .now()), .success)
                        peekRan.signal()
                    }
                } catch { XCTFail("Second peek failed: \(error)") }
            }
            XCTAssertTrue(waitForQueue(gate, count: 1))
            try gate.withAdmission(.browserRead(client: "ordinary"), timeout: 0) {}
            XCTAssertEqual(peekRan.wait(timeout: .now()), .timedOut)
            finished.enter()
            DispatchQueue.global().async {
                defer { finished.leave() }
                do {
                    try gate.withAdmission(.exclusive, timeout: 5) { _ = writerRan.signal() }
                } catch { XCTFail("Writer failed: \(error)") }
            }
            XCTAssertTrue(waitForQueue(gate, count: 2))
            XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: "late"), timeout: 0) {})
        }
        XCTAssertEqual(peekRan.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
    }

    func testWriteLanesRequireOptInAndExcludeTheSameTabAndNativeInput() throws {
        let first = AppAgentAdmission.Mode.browserTabWrite(client: "a", tabID: 17)
        let second = AppAgentAdmission.Mode.browserTabWrite(client: "b", tabID: 18)
        let serial = AppAgentAdmission(environment: [:])
        try serial.withAdmission(first, timeout: 0) {
            XCTAssertThrowsError(try serial.withAdmission(second, timeout: 0) {})
        }
        let parallel = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_BROWSER_WRITES": "1"])
        try parallel.withAdmission(first, timeout: 0) {
            XCTAssertThrowsError(try parallel.withAdmission(.browserTabWrite(client: "b", tabID: 17), timeout: 0) {})
            XCTAssertThrowsError(try parallel.withAdmission(.browserTabWrite(client: "a", tabID: 19), timeout: 0) {})
            XCTAssertThrowsError(try parallel.withAdmission(.exclusive, timeout: 0) {})
            try parallel.withAdmission(second, timeout: 0) {}
        }
    }

    func testTwoClientsWriteOnlyTheirOwnedTabsThroughSeparateHelpers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("obu-fixture")
        try """
        #!/usr/bin/python3
        import json, os, pathlib, sys, time

        root = pathlib.Path(os.environ["OBU_WRITE_FIXTURE_DIR"])
        tab = int(os.environ["OBU_WRITE_FIXTURE_TAB"])
        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req:
                continue
            params = req.get("params", {})
            name = params.get("name")
            result = {}
            if name == "open_tab":
                result = {"content": [{"type": "text", "text": json.dumps({"result": {"tab": {"id": tab}}})}]}
            if name == "cdp":
                args = params["arguments"]
                if args["tab_id"] != tab or args["method"] != "Runtime.evaluate":
                    sys.exit(4)
                marker = root / (str(tab) + ".write")
                with marker.open("a") as effects:
                    effects.write("once" + chr(10))
                deadline = time.monotonic() + 5
                while len(list(root.glob("*.write"))) < 2 and time.monotonic() < deadline:
                    time.sleep(0.01)
                ok = len(list(root.glob("*.write"))) == 2
                result = {"isError": not ok, "content": [
                    {"type": "text", "text": json.dumps({"result":{"result":{"value":[20,100]}}})}
                ]}
            print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": result}), flush=True)
            if name == "turn_ended":
                break
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let gate = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_BROWSER_WRITES": "1"])
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let tab = 71 + index
            let client = "write-\(index)-" + UUID().uuidString.prefix(20)
            let environment = [
                "OPEN_COMPUTER_USE_BROWSER": "1",
                "OPEN_COMPUTER_USE_OBU_BIN": executable.path,
                "OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0",
                "OBU_WRITE_FIXTURE_DIR": root.path,
                "OBU_WRITE_FIXTURE_TAB": String(tab),
            ]
            let server = StdioMCPServer(backgroundStateReset: {}, trajectoryEnvironment: environment)
            do {
                try ClientScope.with(client) {
                    try withBrowserRequestEnvironment(environment) {
                        let payload: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                            "params": ["name": "browser", "arguments": ["action": "scroll", "tab_id": tab]]]
                        let mode = try XCTUnwrap(AppAgentBrowserRead.mode(
                            payload, client: client, allowWrites: gate.parallelTabWrites
                        ))
                        XCTAssertEqual(mode.tabWrite, tab)
                        XCTAssertNil(AppAgentBrowserRead.mode(payload, client: client, allowWrites: false))
                        XCTAssertThrowsError(try withOwnedBrowserTabWrite(tab) {})
                        let open = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"browser","arguments":{"action":"open"}}}"#
                        try gate.withAdmission(.exclusive, timeout: 10) {
                            XCTAssertTrue(server.handle(line: open)?.contains("opened a blank tab") == true)
                        }
                        defer { try? gate.withAdmission(.exclusive) { server.endSession() } }
                        XCTAssertThrowsError(try withOwnedBrowserTabWrite(tab + 10) {})
                        let line = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                        let reply = try gate.withAdmission(mode, timeout: 10) {
                            try withOwnedBrowserTabWrite(tab) { server.handle(line: line) }
                        }
                        XCTAssertTrue(reply?.contains("scrolled") == true, reply ?? "(no reply)")
                    }
                }
            } catch { XCTFail("Browser fixture write failed: \(error)") }
        }
        for tab in 71...72 {
            let marker = root.appendingPathComponent("\(tab).write")
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "once\n")
        }
    }

    func testInferenceReleasesExclusiveAndCancelsWhenAnInterleavedRequestRan() throws {
        let gate = AppAgentAdmission(environment: [:])
        let token = RequestCancellation()
        try RequestCancellation.$current.withValue(token) {
            try gate.withAdmission(.exclusive) {
                let outside = try XCTUnwrap(RequestInferenceAdmission.withoutExclusive)
                XCTAssertThrowsError(try outside {
                    do {
                        try gate.withAdmission(.exclusive, timeout: 0) {}
                    } catch { XCTFail("Inference still owned desktop admission: \(error)") }
                    return Data([1])
                }) { error in XCTAssertTrue(error is AppAgentAdmission.AdmissionLost, "\(error)") }
                XCTAssertTrue(token.isCancelled)
            }
        }
        try gate.withAdmission(.exclusive, timeout: 0) {}
    }

    func testInferenceSurvivesInterleavedReadOnlyBrowserRequests() throws {
        let gate = AppAgentAdmission(environment: [:])
        let token = RequestCancellation()
        try RequestCancellation.$current.withValue(token) {
            try gate.withAdmission(.exclusive) {
                let outside = try XCTUnwrap(RequestInferenceAdmission.withoutExclusive)
                let response = try outside {
                    do {
                        try gate.withAdmission(.browserRead(client: "reader-a"), timeout: 0) {
                            try gate.withAdmission(.browserRead(client: "reader-b"), timeout: 0) {}
                        }
                    } catch { XCTFail("Read-only work could not run during inference: \(error)") }
                    return Data([7])
                }
                XCTAssertEqual(response, Data([7]))
                XCTAssertFalse(token.isCancelled)
                XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
            }
        }
        try gate.withAdmission(.exclusive, timeout: 0) {}
    }

    func testInferenceStillRejectsPeeksAndTabWritesThatCanChangeState() throws {
        for mode in [AppAgentAdmission.Mode.browserPeek(client: "preview"),
                     .browserTabWrite(client: "writer", tabID: 17)] {
            let gate = AppAgentAdmission(environment: ["OPEN_COMPUTER_USE_PARALLEL_BROWSER_WRITES": "1"])
            let token = RequestCancellation()
            try RequestCancellation.$current.withValue(token) {
                try gate.withAdmission(.exclusive) {
                    let outside = try XCTUnwrap(RequestInferenceAdmission.withoutExclusive)
                    XCTAssertThrowsError(try outside {
                        do { try gate.withAdmission(mode, timeout: 0) {} }
                        catch { XCTFail("Interleaved work did not run: \(error)") }
                        return Data([1])
                    }) { error in XCTAssertTrue(error is AppAgentAdmission.AdmissionLost) }
                    XCTAssertTrue(token.isCancelled)
                }
            }
            try gate.withAdmission(.exclusive, timeout: 0) {}
        }
    }

    func testInferenceThrowsInsteadOfContinuingWhenTheGateIsHeldPastTwoSeconds() throws {
        let gate = AppAgentAdmission(environment: [:])
        let token = RequestCancellation()
        let holding = DispatchGroup()
        try RequestCancellation.$current.withValue(token) {
            try gate.withAdmission(.exclusive) {
                let outside = try XCTUnwrap(RequestInferenceAdmission.withoutExclusive)
                let acquired = DispatchSemaphore(value: 0)
                XCTAssertThrowsError(try outside {
                    holding.enter()
                    DispatchQueue.global().async {
                        defer { holding.leave() }
                        try? gate.withAdmission(.exclusive, timeout: 10) {
                            acquired.signal()
                            Thread.sleep(forTimeInterval: 2.5)
                        }
                    }
                    XCTAssertEqual(acquired.wait(timeout: .now() + 5), .success)
                    return Data([1])
                }) { error in XCTAssertTrue(error is AppAgentAdmission.AdmissionLost, "\(error)") }
                XCTAssertTrue(token.isCancelled)
            }
        }
        XCTAssertEqual(holding.wait(timeout: .now() + 10), .success)
    }

    func testCancellingTwentyQueuedClientsReleasesTheirTickets() throws {
        let gate = AppAgentAdmission(environment: [:])
        let requests = (0..<20).map { _ in RequestCancellation() }
        let finished = DispatchGroup()
        try gate.withAdmission(.exclusive) {
            for (index, token) in requests.enumerated() {
                finished.enter()
                Thread.detachNewThread {
                    defer { finished.leave() }
                    do {
                        try RequestCancellation.$current.withValue(token) {
                            try gate.withAdmission(.browserRead(client: "queued-\(index)")) {
                                XCTFail("Cancelled request reached dispatch")
                            }
                        }
                    } catch {
                        XCTAssertTrue(error is RequestCancellation.Cancelled)
                    }
                }
            }
            XCTAssertTrue(waitForQueue(gate, count: 20))
            requests.forEach { $0.cancel() }
            XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(gate.waitingCount, 0)
        }
        try gate.withAdmission(.exclusive, timeout: 0) {}
    }

    private func waitForQueue(_ gate: AppAgentAdmission, count: Int) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < deadline {
            if gate.waitingCount == count { return true }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return false
    }

    func testQueuedWriterPreventsNewReadersUntilItCompletes() throws {
        let gate = AppAgentAdmission()
        let writerAcquired = DispatchSemaphore(value: 0)
        let releaseWriter = DispatchSemaphore(value: 0)
        let writerDone = DispatchSemaphore(value: 0)
        defer { releaseWriter.signal() }

        try gate.withAdmission(.browserRead(client: "first")) {
            DispatchQueue.global().async {
                defer { writerDone.signal() }
                do {
                    try gate.withAdmission(.exclusive, timeout: 5) {
                        writerAcquired.signal()
                        XCTAssertEqual(releaseWriter.wait(timeout: .now() + 5), .success)
                    }
                } catch {
                    XCTFail("Queued writer failed: \(error)")
                }
            }

            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while gate.waitingExclusiveCount == 0, ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            XCTAssertEqual(gate.waitingExclusiveCount, 1)
            XCTAssertEqual(writerAcquired.wait(timeout: .now()), .timedOut)
            XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: "new"), timeout: 0) {})
        }

        XCTAssertEqual(writerAcquired.wait(timeout: .now() + 2), .success)
        XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: "new"), timeout: 0) {})
        XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0) {})
        releaseWriter.signal()
        XCTAssertEqual(writerDone.wait(timeout: .now() + 2), .success)
        try gate.withAdmission(.browserRead(client: "new"), timeout: 0) {}
    }

    func testThrowingBodiesAndTimedOutWritersReleaseAdmission() throws {
        struct BodyFailure: Error {}
        let gate = AppAgentAdmission()

        XCTAssertThrowsError(try gate.withAdmission(.exclusive) { throw BodyFailure() }) {
            XCTAssertTrue($0 is BodyFailure)
        }
        XCTAssertThrowsError(try gate.withAdmission(.browserRead(client: "owner")) {
            XCTAssertThrowsError(try gate.withAdmission(.exclusive, timeout: 0.01) {}) {
                XCTAssertTrue($0 is AppAgentAdmission.Timeout)
            }
            XCTAssertEqual(gate.waitingExclusiveCount, 0)
            try gate.withAdmission(.browserRead(client: "other"), timeout: 0) {}
            throw BodyFailure()
        }) { XCTAssertTrue($0 is BodyFailure) }

        let empty: String? = try gate.withAdmission(.exclusive, timeout: 0) { nil }
        XCTAssertNil(empty)
    }
}
