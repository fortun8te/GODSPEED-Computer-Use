import AppKit
import Darwin
import XCTest
@testable import OpenComputerUseKit

final class OperationJournalTests: XCTestCase {
    private func withJournal(_ body: (OperationJournal) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(OperationJournal(directory: folder))
    }

    func testBatchJournalsEveryWriteWithoutStoringArguments() throws {
        try withJournal { journal in
            let reply = try OperationJournal.withRecording(journal) {
                try ClientScope.with("journal-test") {
                    try ComputerUseToolDispatcher(service: ComputerUseService()).runBatch(arguments: [
                        "steps": [["tool": "clipboard", "action": "write", "text": "test-secret-one"],
                                  ["tool": "clipboard", "action": "write", "text": "test-secret-two"],
                                  ["tool": "clipboard", "action": "read"]],
                    ])
                }
            }
            XCTAssertFalse(reply.isError, reply.textContent)
            let entries = try journal.recoveredEntries()
            XCTAssertEqual(entries.map(\.tool), ["clipboard", "clipboard"])
            XCTAssertEqual(entries.map(\.state), [.acknowledged, .acknowledged])
            XCTAssertEqual(Set(entries.map(\.requestID)).count, 1)
            let file = journal.directory.appendingPathComponent("operations.jsonl")
            let raw = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(raw.contains("test-secret"))
            XCTAssertEqual(raw.split(separator: "\n").count, 4)
        }
    }

    func testTimeoutAfterEffectRecordsUnknownAndRunsOnce() throws {
        try withJournal { journal in
            var sends = 0
            XCTAssertThrowsError(try journal.record(tool: "click", requestID: UUID()) {
                XCTAssertEqual(try journal.recoveredEntries().map(\.phase), [.intent])
                sends += 1
                throw ComputerUseError.stateUnavailable("reply timed out")
            })
            let recovered = try OperationJournal(directory: journal.directory).recoveredEntries()
            XCTAssertEqual(recovered.map(\.phase), [.outcome])
            XCTAssertEqual(recovered.map(\.state), [.outcomeUnknown])
            XCTAssertEqual(sends, 1)
        }
    }

    func testNoDeliveryWhenIntentCannotBeWritten() throws {
        try withJournal { journal in
            try Data().write(to: journal.directory)
            XCTAssertThrowsError(try journal.record(tool: "click", requestID: UUID()) {
                XCTFail("a write without a durable intent must never be sent")
                return .text("unexpected")
            })
        }
    }

    func testKilledWriterIsRecoveredAsUnknownWithoutReplay() throws {
        try withJournal { journal in
            let fixture = Process()
            fixture.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            fixture.arguments = ["xctest", "-XCTest", "OpenComputerUseKitTests.OperationJournalTests/testJournalChildFixture",
                                 Bundle(for: Self.self).bundleURL.path]
            fixture.environment = ProcessInfo.processInfo.environment.merging([
                "GODSPEED_L6_JOURNAL_FIXTURE_DIRECTORY": journal.directory.path,
            ]) { _, fixture in fixture }
            fixture.standardOutput = FileHandle.nullDevice
            fixture.standardError = FileHandle.nullDevice
            try fixture.run()
            defer { if fixture.isRunning { kill(fixture.processIdentifier, SIGKILL); fixture.waitUntilExit() } }
            let effect = journal.directory.appendingPathComponent("delivered")
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !FileManager.default.fileExists(atPath: effect.path), fixture.isRunning,
                  ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
            XCTAssertTrue(fixture.isRunning)
            XCTAssertTrue(FileManager.default.fileExists(atPath: effect.path))
            guard fixture.isRunning else { return }
            XCTAssertNil(RestartNoticeState(journal: journal).claim(), "An independent live writer is not a restart.")
            XCTAssertEqual(kill(fixture.processIdentifier, SIGKILL), 0)
            fixture.waitUntilExit()
            let reopened = OperationJournal(directory: journal.directory)
            for _ in 0..<2 {
                let entries = try reopened.recoveredEntries()
                XCTAssertEqual(entries.map(\.phase), [.intent])
                XCTAssertEqual(entries.map(\.state), [.outcomeUnknown])
                XCTAssertEqual(try String(contentsOf: effect, encoding: .utf8), "delivered once")
            }
            XCTAssertNotNil(RestartNoticeState(journal: reopened).claim())
            XCTAssertNil(RestartNoticeState(journal: reopened).claim())
        }
    }

    func testRestartNoticeNamesUnfinishedIntentsOnceAndNeverReplays() throws {
        try withJournal { journal in
            _ = try journal.begin(tool: "click", requestID: UUID(), app: "Notes", writer: nil)
            let state = RestartNoticeState(journal: journal)
            XCTAssertEqual(state.claim(), "After a restart: click in Notes may or may not have happened. Read the app before repeating it.")
            XCTAssertNil(state.claim())
            XCTAssertNil(RestartNoticeState(journal: journal).claim())
            XCTAssertTrue(try journal.unfinishedIntents().isEmpty)
            XCTAssertEqual(try journal.recoveredEntries().map(\.phase), [.reported])
        }
    }

    func testRestartNoticeRidesTheFirstToolReplyOnly() throws {
        try withJournal { journal in
            _ = try journal.begin(tool: "click", requestID: UUID(), app: "Notes", writer: nil)
            let state = RestartNoticeState(journal: journal)
            let initialize = ["response": #"{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}"#]
            let initializeRequest = #"{"kind":"mcp","line":"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}"}"#
            XCTAssertEqual(OperationRestartNotice.attach(to: initialize, requestLine: initializeRequest, state: state)["response"] as? String,
                           initialize["response"])
            let call = ["response": #"{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"ok"}]}}"#]
            let callRequest = #"{"kind":"mcp","line":"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{}}"}"#
            let attached = try XCTUnwrap(OperationRestartNotice.attach(to: call, requestLine: callRequest, state: state)["response"] as? String)
            XCTAssertTrue(attached.contains("After a restart: click in Notes may or may not have happened."), attached)
            let again = OperationRestartNotice.attach(to: call, requestLine: callRequest, state: state)["response"] as? String
            XCTAssertEqual(again, call["response"])
        }
    }

    func testIntentIsFullySyncedAndNewJournalFileIsDirectorySynced() throws {
        final class FlushLog: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [OperationJournal.Flush] = []
            func add(_ event: OperationJournal.Flush) { lock.withLock { events.append(event) } }
            var all: [OperationJournal.Flush] { lock.withLock { events } }
        }
        try withJournal { base in
            let log = FlushLog()
            var journal = base
            journal.onFlush = { log.add($0) }
            _ = try journal.begin(tool: "click", requestID: UUID())
            XCTAssertEqual(log.all, [.fullSync, .directory])
            _ = try journal.begin(tool: "click", requestID: UUID())
            XCTAssertEqual(log.all, [.fullSync, .directory, .fullSync])
        }
    }

    func testOutcomeIsReadableAtOnceWithoutItsOwnDiskFlush() throws {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func add() { lock.withLock { value += 1 } }
            var now: Int { lock.withLock { value } }
        }
        try withJournal { base in
            let flushes = Count()
            var journal = base
            journal.onFlush = { if $0 == .fullSync { flushes.add() } }
            _ = try journal.record(tool: "click", requestID: UUID()) {
                XCTAssertEqual(flushes.now, 1, "the intent must be on disk before anything is sent")
                return .text("clicked")
            }
            XCTAssertEqual(flushes.now, 1)
            XCTAssertEqual(try journal.recoveredEntries().filter { $0.phase == .intent }.count, 0)
        }
    }

    func testAFoundAppIsReusedBrieflyAndForgottenAfterwards() throws {
        let running = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier > 0 && !$0.isTerminated && kill($0.processIdentifier, 0) == 0
        })
        let app = RunningAppDescriptor(name: "Example", bundleIdentifier: "com.example.recent",
                                       pid: running.processIdentifier, runningApplication: running)
        AppDiscovery.RecentApp.remember(app, for: "com.example.recent", now: 100)
        XCTAssertEqual(AppDiscovery.RecentApp.find("com.example.recent", now: 100.1)?.pid, app.pid)
        XCTAssertNil(AppDiscovery.RecentApp.find("com.example.other", now: 100.1))
        XCTAssertNil(AppDiscovery.RecentApp.find("com.example.recent", now: 100.3))
    }

    func testRotationKeepsOnlyUnfinishedIntentsAndStaysBounded() throws {
        try withJournal { base in
            var journal = base
            journal.rotateAboveBytes = 4_096
            let open = try journal.begin(tool: "click", requestID: UUID(), app: "Notes", writer: nil)
            for _ in 0..<60 {
                _ = try journal.record(tool: "clipboard", requestID: UUID()) { .text("ok") }
            }
            let file = journal.directory.appendingPathComponent("operations.jsonl")
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
            XCTAssertLessThan(size, 4_096 + 1_024)
            XCTAssertEqual(try journal.unfinishedIntents().map(\.operationID), [open.operationID])
        }
    }

    func testRecoveryStreamsAJournalLargerThanOneChunk() throws {
        try withJournal { journal in
            try FileManager.default.createDirectory(at: journal.directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            var data = Data()
            var unfinished: UUID?
            for index in 0..<2_000 {
                let operation = UUID()
                let intent = OperationJournal.Entry(operationID: operation, requestID: UUID(), tool: "clipboard", app: nil,
                                                    phase: .intent, state: .outcomeUnknown, time: Date())
                data.append(contentsOf: [10] + (try encoder.encode(intent)) + [10])
                if index == 1_234 { unfinished = operation; continue }
                let outcome = OperationJournal.Entry(operationID: operation, requestID: intent.requestID, tool: "clipboard",
                                                     app: nil, phase: .outcome, state: .acknowledged, time: Date())
                data.append(contentsOf: [10] + (try encoder.encode(outcome)) + [10])
            }
            XCTAssertGreaterThan(data.count, 256 * 1024)
            let file = journal.directory.appendingPathComponent("operations.jsonl")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]))
            XCTAssertEqual(try journal.unfinishedIntents().map(\.operationID), [try XCTUnwrap(unfinished)])
        }
    }

    func testNoticeCannotConsumeAnInFlightActionOrOverwriteItsOutcome() throws {
        try withJournal { journal in
            _ = try OperationJournal.withRecording(journal) {
                try OperationJournal.withBatchGoal("personal-draft") {
                    OperationJournal.markBatchStep(5)
                    return try OperationJournal.recordStep(tool: "click", arguments: ["app": "Notes"]) {
                        XCTAssertNil(RestartNoticeState(journal: journal).claim())
                        XCTAssertEqual(try journal.unfinishedIntents().count, 1)
                        return .text("ok", deliveryState: .verified)
                    }
                }
            }
            let entry = try XCTUnwrap(journal.recoveredEntries().first)
            XCTAssertEqual(entry.state, .verified)
            XCTAssertEqual(entry.step, 5)
            let raw = try String(contentsOf: journal.directory.appendingPathComponent("operations.jsonl"), encoding: .utf8)
            XCTAssertFalse(raw.contains("personal-draft"))
        }
    }

    func testNoticeNeverConsumesAnOmittedStep() throws {
        try withJournal { journal in
            for n in 1...4 {
                _ = try journal.begin(tool: "click", requestID: UUID(), app: "Notes", step: n, writer: nil)
            }
            let notices = RestartNoticeState(journal: journal)
            let first = try XCTUnwrap(notices.claim())
            XCTAssertFalse(first.contains("private token"))
            XCTAssertEqual(try journal.unfinishedIntents().count, 1)
            let next = try XCTUnwrap(notices.claim())
            XCTAssertFalse(next.contains("private token"))
            XCTAssertTrue(try journal.unfinishedIntents().isEmpty)
            XCTAssertNil(notices.claim())
        }
    }

    func testTwoObserversCanClaimOneOrphanOnlyOnce() throws {
        final class Replies: @unchecked Sendable {
            private let lock = NSLock()
            private var notices: [String] = []
            func add(_ notice: String) { lock.withLock { notices.append(notice) } }
            var count: Int { lock.withLock { notices.count } }
        }
        try withJournal { journal in
            _ = try journal.begin(tool: "click", requestID: UUID(), app: "Notes", step: 4, writer: nil)
            let replies = Replies()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                if let notice = RestartNoticeState(journal: journal).claim() { replies.add(notice) }
            }
            XCTAssertEqual(replies.count, 1)
        }
    }

    func testLegacyGoalIsNotCarriedIntoNoticesOrRotatedJournal() throws {
        try withJournal { base in
            var journal = base
            let entry = try journal.begin(tool: "click", requestID: UUID(), step: 4, writer: nil)
            let file = journal.directory.appendingPathComponent("operations.jsonl")
            var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            old["goal"] = "private goal"
            try JSONSerialization.data(withJSONObject: old).write(to: file)
            journal.rotateAboveBytes = 1
            _ = try journal.record(tool: "clipboard", requestID: UUID()) { .text("ok") }
            let notice = try XCTUnwrap(RestartNoticeState(journal: journal).claim())
            XCTAssertFalse(notice.contains("private goal"))
            XCTAssertTrue(notice.contains("step 4"))
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("private goal"))
        }
    }

    func testJournalChildFixture() throws {
        guard let folder = ProcessInfo.processInfo.environment["GODSPEED_L6_JOURNAL_FIXTURE_DIRECTORY"] else {
            return
        }
        let journal = OperationJournal(directory: URL(fileURLWithPath: folder))
        _ = try journal.record(tool: "click", requestID: UUID()) {
            try Data("delivered once".utf8).write(to: journal.directory.appendingPathComponent("delivered"), options: .atomic)
            // The parent kills this worker after delivery, before it can save an outcome.
            _ = DispatchSemaphore(value: 0).wait(timeout: .now() + 15)
            return .text("delivered")
        }
    }
}
