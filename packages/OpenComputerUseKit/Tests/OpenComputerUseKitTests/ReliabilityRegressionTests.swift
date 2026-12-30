import CoreGraphics
import XCTest
@testable import OpenComputerUseKit

/// Defects found by the 30 Dec 2026 review. Each test failed before its fix.
final class ReliabilityRegressionTests: XCTestCase {

    // MARK: Input

    func testAHugeCoordinateIsRefusedInsteadOfTrapping() {
        for args: [String: Any] in [["x": 1e19, "y": 5], ["x": 5, "y": Double(Int.max)], ["x": 100_001, "y": 1]] {
            XCTAssertThrowsError(try NativeStepValidation.Click(args)) {
                XCTAssertEqual(($0 as? ComputerUseError)?.deliveryState, .notSent)
            }
        }
        XCTAssertNoThrow(try NativeStepValidation.Click(["x": 5120, "y": 2880]))
    }

    func testAKeyStringWithSeveralKeysIsRefusedNotShortened() throws {
        for (raw, expected) in [("page down", "PageDown"), ("Page Up", "PageUp"), ("down arrow", "Down"),
                                ("shift page down", "shift+PageDown"), ("forward delete", "forwarddelete")] {
            XCTAssertEqual(ArgumentNormalizer.normalizeKey(raw), expected, raw)
            XCTAssertNoThrow(try KeyPressParser.parse(ArgumentNormalizer.normalizeKey(raw)), raw)
        }
        for raw in ["Down Down Return", "cmd+k cmd+s", "a b"] {
            XCTAssertThrowsError(try KeyPressParser.parse(ArgumentNormalizer.normalizeKey(raw)), raw)
        }
    }

    func testTabCommandsSwitchTabsInsteadOfGoingBack() {
        for (phrase, chord) in [("next tab", "cmd+shift+]"), ("vorig tabblad", "cmd+shift+[")] {
            guard case .keyChord(let actual) = LocalCommand.classify(phrase) else { return XCTFail(phrase) }
            XCTAssertEqual(actual, chord, phrase)
            XCTAssertNoThrow(try KeyPressParser.parse(actual))
        }
    }

    func testOpenSendsAHostAndPortToTheBrowser() {
        for address in ["localhost:3000", "example.com:8080/x", "127.0.0.1:8765?a=1", "localhost:3000#top"] {
            XCTAssertEqual(SmartSteps.openPlan(path: nil, url: address, app: nil, home: "/h"), .url(address), address)
        }
        for link in ["tel:0612345678", "mailto:a@b.test", "x-apple.systempreferences:com.apple.Displays", "sms:123"] {
            XCTAssertEqual(SmartSteps.openPlan(path: nil, url: link, app: nil, home: "/h"), .appLink(link), link)
        }
    }

    func testFinderOpenPolicySeesEveryMenuPathSpelling() {
        for path: Any in ["File/Open", "File > Open", ["File", "Open"], ["File > Open"]] {
            XCTAssertTrue(ActionPolicy.finderMayOpenDifferentApp(tool: "press_menu", arguments: ["path": path],
                                                                 bundleID: "com.apple.finder"), "\(path)")
        }
        XCTAssertFalse(ActionPolicy.finderMayOpenDifferentApp(tool: "press_menu", arguments: ["path": "File/New Folder"],
                                                              bundleID: "com.apple.finder"))
    }

    // MARK: Privacy and safety

    func testBlockedAppsStayBlockedInAnyLetterCase() {
        for id in ["com.1Password.1password", "COM.BITWARDEN.DESKTOP", "com.lastpass.lastpass", "com.lastpass.LastPass"] {
            XCTAssertTrue(AppSafetyPolicy.isBlocked(bundleIdentifier: id), id)
        }
        XCTAssertFalse(AppSafetyPolicy.isBlocked(bundleIdentifier: "com.apple.TextEdit"))
    }

    func testPreviewPagesInMetadataAreMaskedLikeTheReply() throws {
        let secret = "sk-fixture0123456789abcdef"
        let pages: [[String: Any]] = [["url": "https://a.test", "status": "ok", "text": "Intro\nAPI key: \(secret)\nEnd"]]
        let result = ToolCallResult(content: [.text("Intro\nAPI key: \(secret)")], isError: false, browserPreviewPages: pages)
        let sent = String(decoding: try JSONSerialization.data(withJSONObject: result.asDictionary), as: UTF8.self)
        XCTAssertFalse(sent.contains(secret))
        XCTAssertTrue(sent.contains("Intro"))
        XCTAssertTrue(sent.contains("End"))
    }

    func testAFailedCallIsRedactedInTheContentLogLikeASuccessfulOne() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = TrajectoryLog(environment: [TrajectoryLog.enabledVariable: "1", TrajectoryLog.contentVariable: "1"],
                                directory: folder)
        let secret = "sk-fixture0123456789abcdef"
        log.recordFailedToolCall(name: "type_text", arguments: ["app": "Notes", "text": secret],
                                 error: ComputerUseError.message("Could not type \(secret)"), startedAt: Date())
        log.flush()
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let written = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(written.contains("type_text"))
        XCTAssertFalse(written.contains(secret))
    }

    func testTeachModeNeverStoresAPastedSecretFromAnOrdinaryField() {
        for label in ["API token", "PIN", "Verification code", "Wachtwoord"] {
            let recorder = TeachRecorder(app: "Portal", goal: "Sign in", pid: 7, window: nil, startedAt: Date())
            let field = TeachTarget(role: "text field", label: label, parent: "", nearby: [], secure: false)
            recorder.handle(TeachInput(pid: 7, event: .value(field, "abc123")), now: Date())
            let out = recorder.finish()
            XCTAssertTrue(out.params.isEmpty, label)
            XCTAssertEqual(out.needsValue, [label])
            XCTAssertFalse("\(out.steps)".contains("abc123"), label)
        }
        // "pin" is a word here, not a fragment of "Shipping".
        let recorder = TeachRecorder(app: "Shop", goal: "Address", pid: 7, window: nil, startedAt: Date())
        let field = TeachTarget(role: "text field", label: "Shipping name", parent: "", nearby: [], secure: false)
        recorder.handle(TeachInput(pid: 7, event: .value(field, "Sam")), now: Date())
        XCTAssertTrue(recorder.finish().needsValue.isEmpty)
    }

    // MARK: Teach mode

    func testTeachModeKeepsTheCorrectedText() {
        let recorder = TeachRecorder(app: "Mail", goal: "Mail Sam", pid: 7, window: nil, startedAt: Date())
        let field = TeachTarget(role: "text field", label: "To", parent: "", nearby: [], secure: false)
        recorder.handle(TeachInput(pid: 7, event: .focus(field)), now: Date())
        recorder.handle(TeachInput(pid: 7, event: .typed("abc")), now: Date())
        recorder.handle(TeachInput(pid: 7, event: .value(field, "ac")), now: Date())
        // A field that empties itself on send must not wipe what was typed.
        recorder.handle(TeachInput(pid: 7, event: .value(field, "")), now: Date())
        XCTAssertEqual(recorder.finish().params, ["to": "ac"])
    }

    // MARK: Browser and protocol

    func testALooseLabelNeverPicksTheFirstOfSeveralEqualButtons() throws {
        func node(_ index: Int, _ name: String) -> BrowserNode {
            BrowserNode(index: index, role: "button", name: name, value: "", backendNodeID: index + 100)
        }
        XCTAssertThrowsError(try BrowserPage.pickFuzzy(
            [node(1, "Add to cart now"), node(2, "Add to cart now"), node(3, "Add to cartoon")], label: "Add to cart"))
        XCTAssertEqual(try BrowserPage.pickFuzzy(
            [node(1, "Add to cart now"), node(3, "Add to cartoon")], label: "Add to cart")?.index, 1)
    }

    func testNotificationsGetNoReplyAndBrokenJSONGetsAParseError() throws {
        let server = StdioMCPServer(backgroundStateReset: {})
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}"#))
        XCTAssertTrue(server.handle(line: #"{"jsonrpc":"2.0","id":4,"method":"resources/list"}"#)?.contains("-32601") == true)
        for line in ["{bad", "[1]"] {
            let reply = try XCTUnwrap(server.handle(line: line))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
            XCTAssertEqual((object["error"] as? [String: Any])?["code"] as? Int, -32700, line)
            XCTAssertNil(object["result"], line)
        }
    }
}
