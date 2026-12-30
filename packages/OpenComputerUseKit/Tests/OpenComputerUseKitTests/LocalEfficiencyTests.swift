import XCTest
@testable import OpenComputerUseKit

final class LocalEfficiencyTests: XCTestCase {
    let header = "App=fixture.test (pid 375)\nWindow: Practice\nWindow ID: 81\n"
    var tree: String { header + (1...100).map { "\($0) button Example \($0)" }.joined(separator: "\n") }

    func testUnpinnedCompactRepeatUsesActualWindowIdentity() {
        let state = tree
        func shown(_ now: String, _ options: [String: Any] = ["compact": true]) -> String {
            StdioMCPServer.readDelta(.text(now), arguments: options, previous: state).textContent
        }
        XCTAssertLessThan(shown(state).count, state.count / 5)
        XCTAssertEqual(shown(state, ["compact":true, "diff":false]), state)
        XCTAssertEqual(shown(state, ["compact":true, "window_id":82]), state)
        XCTAssertEqual(shown(state, ["compact":true, "include_refs":true]), state)
        // The same window with one new control: only that control, not the hundred the model already has.
        let added = shown(state + "\n101 button Added")
        XCTAssertTrue(added.contains("101 button Added"))
        XCTAssertTrue(added.contains("diff:false"))
        XCTAssertLessThan(added.count, state.count / 5)
        XCTAssertEqual(shown(state + "\n101 button Added", ["compact": false]), state + "\n101 button Added")
        for other in [state.replacingOccurrences(of: "81\n", with: "82\n"),
                      state.replacingOccurrences(of: "pid 375", with: "pid 376")] {
            XCTAssertEqual(shown(other), other)
        }
    }

    func testTheSamePictureIsSentOnceUnlessTheAgentAsksAgain() {
        let memory = BatchObservationMemory()
        func look(_ byte: UInt8, window: String = "81", app: String = "Practice", fresh: Bool = false, now: TimeInterval = 10) -> [String] {
            let state = header.replacingOccurrences(of: "81", with: window)
            let reply = ToolCallResult(content: [.text(state), .pngImage(Data([byte]))], isError: false)
            return memory.withoutRepeatedPicture(reply, app: app, fresh: fresh, now: now).content
                .compactMap { $0.dictionary["type"] as? String }
        }
        let sent = ["text", "image"], line = ["text", "text"]
        XCTAssertEqual(look(1), sent)
        XCTAssertEqual(look(1), line)
        XCTAssertEqual(look(1), sent, "asking again gets the picture")
        XCTAssertEqual(look(1, fresh: true), sent, "diff:false always gets it")
        XCTAssertEqual(look(2), sent, "a changed window is a new picture")
        XCTAssertEqual(look(2, window: "82"), sent, "another window is never called the same")
        XCTAssertEqual(look(2, window: "82", now: 10 + BatchObservationMemory.pictureLifetime), sent, "an old one may be forgotten")
        XCTAssertEqual(look(2, app: "Other"), sent)
    }

    func testPartiallyMovedSubtreeAndCutsDoNotDisappear() {
        let before = tree
        let after = before.replacingOccurrences(of: "Example 99", with: "Updated")
        let moved = after.replacingOccurrences(of: "\n3 button", with: "\n\t3 button")
        let cut = "\n[Accessibility tree truncated: controls omitted]"
        for (previous, now) in [(before, moved), (before + cut, after), (before, after + cut)] {
            XCTAssertEqual(LeanOutput.diffed(.text(now), previous: previous).textContent, now)
        }
        let nested = header + "[tab=4 w=settable]\n  1 group Parent\n   2 button A"
        XCTAssertTrue(LeanOutput.movedControls(before:nested, after:nested.replacingOccurrences(of:"   2",with:"\t  2")))
        let original = ToolCallResult(content: [.text(after), .pngImage(Data([1]))], isError: false)
        let withPicture = LeanOutput.diffed(original, previous: before)
        XCTAssertTrue(withPicture.textContent.contains("Updated"))
        XCTAssertLessThan(withPicture.textContent.count, after.count / 5)
        XCTAssertEqual(withPicture.content.map { $0.dictionary["type"] as? String }, ["text", "image"])
        let repeated = StdioMCPServer.readDelta(original, arguments: ["compact": true], previous: after)
        XCTAssertTrue(repeated.textContent.contains(AXStateDiff.noChangesMessage))
        XCTAssertEqual(repeated.content.count, 2)
        XCTAssertTrue(LeanOutput.diffed(.text(after), previous: before).textContent.contains("Updated"))
    }

    func testNoHelperEvidenceLeavesLoopback() throws {
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_REFEREE_URL":"https://example.invalid",
                                               "OPEN_COMPUTER_USE_MODEL_HELPERS":"1"]) {
            XCTAssertNil(Referee.baseURL)
        }
    }

    func testNoPictureOfSecretField() {
        for marker in ["Password", "Access token", "API key", "Wachtwoord", "One-time code"] {
            let screen = header + "1 text field \(marker) = example-secret"
            let picture = RefereePicture.attachment(url: URL(string:"http://127.0.0.1:8765"), visionEnabled: true,
                state: screen, remaining: 2, supportsPictures: { _,_ in XCTFail("probe"); return true },
                allowRichTree: true, capture: { XCTFail("capture"); return Data() })
            XCTAssertNil(picture)
        }
    }

    func testPinnedWaitUsesTheRequestedBudgetWithoutTrainingAnotherWindow() {
        let wait = ReadRouting.settlePlan(requested: 230, app: "Example", windowID: 13)
        XCTAssertEqual(wait.wait, 230)
        XCTAssertNil(wait.tuned)
    }
}
