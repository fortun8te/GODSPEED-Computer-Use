import XCTest
@testable import OpenComputerUseKit

/// 30 Nov 2026: every failure says in plain text whether anything reached the app, every trajectory row
/// carries its delivery state, and the batch hint never waits on a helper that cannot answer in time.
final class DeliveryClarityTests: XCTestCase {
    // MARK: - Plain delivery sentence

    func testUnknownOutcomeTellsTheAgentToCheckBeforeRetrying() {
        let reply = ToolCallResult.failureReply(ComputerUseError.message("Finder did not answer"))
        XCTAssertEqual(reply.primaryText, "Finder did not answer. " + DeliveryState.unknownNote)
        XCTAssertEqual(reply.deliveryState, .outcomeUnknown)
        XCTAssertTrue(reply.isError)
    }

    func testRefusalSaysNothingWasSent() {
        let reply = ToolCallResult.failureReply(ComputerUseError.invalidArguments("No element labelled Save"))
        XCTAssertEqual(reply.primaryText, "invalidArguments(\"No element labelled Save\") " + DeliveryState.notSentNote)
        XCTAssertEqual(reply.failureCode, ToolCallResult.failure(ComputerUseError.invalidArguments("x")).failureCode)
    }

    func testMessagesThatAlreadyStateDeliveryAreLeftAlone() {
        let said = "BACKGROUND_UNSUPPORTED: Nothing was sent: the user is active."
        XCTAssertEqual(ToolCallResult.failureReply(ComputerUseError.backgroundUnsupported("Nothing was sent: the user is active.")).primaryText, said)
        let unsure = "AXPress went out; it may have acted. Read the app state before retrying."
        XCTAssertEqual(DeliveryState.withNote(unsure, .outcomeUnknown), unsure)
        XCTAssertEqual(DeliveryState.withNote("Saved", .acknowledged), "Saved")
    }

    func testStepResultsKeepTheirOwnText() {
        // Batch steps have their own recovery advice; only the top-level reply gains the sentence.
        XCTAssertEqual(ToolCallResult.failure(ComputerUseError.message("boom")).primaryText, "boom")
    }

    // MARK: - Trajectory rows

    func testEveryTrajectoryRowCarriesItsDeliveryState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gs-delivery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = TrajectoryLog(environment: [:], directory: directory)
        log.recordToolCall(name: "click", arguments: [:], result: .text("ok"), startedAt: Date())
        log.recordFailedToolCall(name: "click", arguments: [:], error: ComputerUseError.message("boom"), startedAt: Date())
        log.recordFailedToolCall(name: "click", arguments: [:], error: ComputerUseError.staleRef, startedAt: Date())
        log.recordAdmissionTimeout(name: "click", admissionMs: 10)
        log.flush()
        let text = try String(contentsOf: directory.appendingPathComponent(log.sessionID + ".jsonl"), encoding: .utf8)
        let states = text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["delivery_state"] as? String
        }
        XCTAssertEqual(states, ["acknowledged", "outcome_unknown", "not_sent", "not_sent"])
    }

    // MARK: - Missing apps

    func testAnAppThatIsNotInstalledFailsAtOnce() {
        let start = Date()
        XCTAssertThrowsError(try AppDiscovery.resolve("com.example.godspeed-not-installed")) { error in
            XCTAssertEqual(ToolCallResult.delivery(of: error), .notSent)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "used to poll 5 s for an app that was never launched")
    }

    // MARK: - Hint readiness

    private let helper = URL(string: "http://127.0.0.1:8765")!

    override func setUp() {
        super.setUp()
        Referee.resetReadinessForTesting()
    }

    override func tearDown() {
        Referee.resetReadinessForTesting()
        super.tearDown()
    }

    func testColdModelSkipsTheHintAndWarmsIt() {
        var warmed = 0, unreachable = 0
        XCTAssertFalse(Referee.helperReady(url: helper, now: 1_000, warm: { _ in warmed += 1 },
                                           unreachable: { _ in unreachable += 1 },
                                           health: { _ in ["ok": true, "loaded": [String]()] }))
        XCTAssertEqual(warmed, 1)
        XCTAssertEqual(unreachable, 0)
    }

    func testDownHelperSkipsTheHintAndAsksForAStart() {
        var unreachable = 0
        XCTAssertFalse(Referee.helperReady(url: helper, now: 1_000, warm: { _ in XCTFail("no warm") },
                                           unreachable: { _ in unreachable += 1 }, health: { _ in nil }))
        XCTAssertEqual(unreachable, 1)
    }

    func testLoadedModelIsAskedAndARecentAnswerSkipsTheHealthRead() {
        XCTAssertTrue(Referee.helperReady(url: helper, now: 1_000, warm: { _ in }, unreachable: { _ in },
                                          health: { _ in ["loaded": ["d1", "lfm"]] }))
        Referee.noteAnswered(now: 1_000)
        XCTAssertTrue(Referee.helperReady(url: helper, now: 1_000 + Referee.warmWindow - 1, warm: { _ in },
                                          unreachable: { _ in }, health: { _ in XCTFail("no health read"); return nil }))
        // After the window the helper may have unloaded: check again.
        XCTAssertFalse(Referee.helperReady(url: helper, now: 1_000 + Referee.warmWindow + 1, warm: { _ in },
                                           unreachable: { _ in }, health: { _ in ["loaded": [String]()] }))
    }

    func testHelpersWithoutALoadedListAndRemoteHelpersAreAskedAsBefore() {
        XCTAssertTrue(Referee.helperReady(url: helper, now: 1, warm: { _ in }, unreachable: { _ in },
                                          health: { _ in ["ok": true] }))
        XCTAssertTrue(Referee.helperReady(url: URL(string: "https://helper.example")!, now: 1, warm: { _ in },
                                          unreachable: { _ in }, health: { _ in XCTFail("remote"); return nil }))
        XCTAssertFalse(Referee.helperReady(url: nil, health: { _ in nil }))
    }
}
