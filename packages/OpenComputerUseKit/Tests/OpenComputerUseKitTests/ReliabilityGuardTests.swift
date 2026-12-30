import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

/// Small decisions behind the 30 Dec 2026 fixes, checked without a desktop.
final class ReliabilityGuardTests: XCTestCase {

    // MARK: Reading

    func testALongListIsReadFromItsVisibleRows() {
        XCTAssertEqual(rowsAttribute(rowCount: 50_000) { 30 }, "AXVisibleRows")
        XCTAssertEqual(rowsAttribute(rowCount: 50_000) { 0 }, "AXRows")
        XCTAssertEqual(rowsAttribute(rowCount: 50_000) { nil }, "AXRows")
        XCTAssertEqual(rowsAttribute(rowCount: 50_000) { 50_000 }, "AXRows")
        XCTAssertEqual(rowsAttribute(rowCount: 3) { XCTFail("a short list needs no second question"); return 2 }, "AXRows")
    }

    func testAnAppThatStopsAnsweringIsNotAskedAgain() {
        let element = AXUIElementCreateApplication(123)
        var now: TimeInterval = 100
        var reads = 0
        let cache = AXSnapshotReadCache(batch: { _ in [:] }, count: { _, _ in
            reads += 1; now += AXSnapshotReadCache.stallLimit; return (.cannotComplete, 0)
        }, clock: { now })
        XCTAssertFalse(cache.isStalled)
        XCTAssertNil(cache.arrayCount(element, "AXRows"))
        XCTAssertTrue(cache.isStalled)
        XCTAssertNil(cache.arrayCount(element, "AXChildren"))
        XCTAssertEqual(reads, 1)
    }

    func testOnlyATimeoutLeavesTheAccessibilityModeQuestionOpen() {
        XCTAssertFalse(accessibilityModeAnswerIsFinal(.cannotComplete))
        XCTAssertTrue(accessibilityModeAnswerIsFinal(.success))
        XCTAssertTrue(accessibilityModeAnswerIsFinal(.attributeUnsupported))
    }

    func testASecondTextReadCanWaitForTheFirst() {
        let worker = LocalOCR.Worker()
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let first = expectation(description: "first read")
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        DispatchQueue.global().async {
            XCTAssertNotNil(worker.read(deadline: deadline) { started.signal(); release.wait(); return [] })
            first.fulfill()
        }
        started.wait()
        XCTAssertNil(worker.read(deadline: deadline) { [] })
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { release.signal() }
        XCTAssertNotNil(worker.read(deadline: deadline, waits: true) { [] })
        wait(for: [first], timeout: 30)
    }

    // MARK: Files and apps

    func testSaveOpensAPanelOnlyForANewDocument() {
        XCTAssertTrue(SmartSteps.mayOpenSavePanel(title: "Save…", hasFile: false))
        XCTAssertTrue(SmartSteps.mayOpenSavePanel(title: "Save... ", hasFile: false))
        XCTAssertFalse(SmartSteps.mayOpenSavePanel(title: "Save…", hasFile: true))
        XCTAssertFalse(SmartSteps.mayOpenSavePanel(title: "Save", hasFile: false))
    }

    func testTypedTextRenamesOnlyAFreshFolderOrTheSameKindOfFile() {
        XCTAssertTrue(FinderRename.typedTextRenames("untitled folder 2", to: "Invoices"))
        XCTAssertTrue(FinderRename.typedTextRenames("draft.TXT", to: "final.txt"))
        XCTAssertFalse(FinderRename.typedTextRenames("photo.png", to: "final.txt"))
        XCTAssertFalse(FinderRename.typedTextRenames("Projects", to: "Invoices"))
    }

    func testTheHelperLogKeepsOneOlderCopy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appendingPathComponent("helper.log")
        for (text, limit) in [("first", 100), ("second", 100), ("third", 5)] {
            let handle = try XCTUnwrap(HelperAutoStarter.logHandle(log, limit: limit))
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "third")
        XCTAssertEqual(try String(contentsOf: log.appendingPathExtension("1"), encoding: .utf8), "firstsecond")
    }

    func testWaitingForAnAppEndsAtTheCutoff() {
        let signal = DispatchSemaphore(value: 0)
        let now = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(AppDiscovery.waitForSignal(signal, until: now + 0.05))
        signal.signal()
        XCTAssertTrue(AppDiscovery.waitForSignal(signal, until: now - 1))
    }

    // MARK: Replies

    func testARefusedStepSaysWhatAlreadyRan() throws {
        let refusal = ToolCallResult(content: [.text("Not allowed.")], isError: true, deliveryState: .notSent)
        func outcome(_ steps: [String], _ state: DeliveryState) -> HandoffTool.Outcome {
            var outcome = HandoffTool.Outcome(kind: .stuck, reason: "", steps: steps, changes: nil, options: [])
            outcome.deliveryState = state
            return outcome
        }
        let untouched = ComputerUseToolDispatcher.refusalReply(refusal, after: outcome([], .notSent))
        XCTAssertEqual(untouched.primaryText, "Not allowed.")
        XCTAssertEqual(untouched.deliveryState, .notSent)
        let partial = ComputerUseToolDispatcher.refusalReply(refusal, after: outcome(["click Next"], .acknowledged))
        XCTAssertTrue(partial.primaryText?.contains("click Next") == true)
        XCTAssertTrue(partial.isError)
        XCTAssertEqual(partial.deliveryState, .acknowledged)
    }
}
