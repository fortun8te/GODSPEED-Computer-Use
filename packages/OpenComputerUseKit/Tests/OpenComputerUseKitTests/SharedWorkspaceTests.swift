import CoreGraphics
import XCTest
@testable import OpenComputerUseKit

final class SharedWorkspaceTests: XCTestCase {
    private final class Probe {
        var idle: TimeInterval = 0
        var threshold: TimeInterval = 4
        var target: pid_t? = 200
        var foreground: pid_t = 200
        var window: CGWindowID? = 10
        var failForeground = false
        var idleReads = 0
        var targetReads = 0
        var foregroundReads = 0
        var windowReads = 0
        var onForegroundRead: ((Int) -> Void)?
        var observation: SharedWorkspace.Observation {
            SharedWorkspace.Observation(
                secondsSinceUserInput: { self.idleReads += 1; return self.idle },
                idleThreshold: { self.threshold },
                targetPID: { _ in self.targetReads += 1; return self.target },
                foregroundPID: {
                    self.foregroundReads += 1
                    self.onForegroundRead?(self.foregroundReads)
                    if self.failForeground { throw ComputerUseError.stateUnavailable("Cannot read foreground") }
                    return self.foreground
                },
                focusedWindowID: { _ in self.windowReads += 1; return self.window }
            )
        }
    }

    private func check(_ probe: Probe, tool: String = "type_text", arguments: [String: Any] = [:],
                       pin: CGWindowID? = nil, background: Bool = true) throws {
        try SharedWorkspace.requireAvailable(tool: tool,
            arguments: ["app": "test-app"].merging(arguments) { _, value in value },
            backgroundOnly: background, pinnedWindowID: pin, observation: probe.observation)
    }

    func testActiveUserRefusesOverlappingNativeMutationsAsUnsent() {
        for tool in ["click", "type_text", "set_value", "press_key", "press_menu", "scroll", "drag", "save_as"] {
            let probe = Probe()
            XCTAssertThrowsError(try check(probe, tool: tool)) { error in
                XCTAssertEqual(ToolCallResult.delivery(of: error), .notSent, tool)
                XCTAssertEqual(ToolCallResult.failure(error).failureCode, .backgroundUnsupported, tool)
            }
        }
    }

    /// A person who stops after `busyFor` seconds. `place` is what their work left behind.
    private func pause(busyFor: TimeInterval, tool: String = "type_text", arguments: [String: Any] = ["app": "test-app"],
                       longest: TimeInterval = 20, moves: Bool = false) throws -> (SharedWorkspace.Pause, TimeInterval) {
        let probe = Probe()
        var time = 0.0
        var observation = probe.observation
        observation.longestPause = longest
        observation.pause = { time += $0; if time >= busyFor { probe.idle = 4 } }
        observation.place = { _ in SharedWorkspace.Place(window: moves && time > 0 ? 11 : 10) }
        let pause = try SharedWorkspace.waitForPerson(tool: tool, arguments: arguments, backgroundOnly: true,
                                                      pinnedWindowID: nil, observation: observation, now: { time })
        return (pause, time)
    }

    func testAStepWaitsForThePersonAndThenLooksAgain() throws {
        XCTAssertEqual(try pause(busyFor: 3).0, .sameAsBefore)
        XCTAssertEqual(try pause(busyFor: 3).1, 3, accuracy: 0.3)
        XCTAssertEqual(try pause(busyFor: 3, moves: true).0, .changed)
        let never = try pause(busyFor: 999)
        XCTAssertEqual(never.0, .stillBusy)
        XCTAssertEqual(never.1, 20, accuracy: 0.3)
        XCTAssertEqual(try pause(busyFor: 3, longest: 0).1, 0)
        XCTAssertEqual(try pause(busyFor: 3, tool: "get_app_state").0, .notNeeded)
    }

    func testOnlyNamedStepsSurviveAChangedWindow() {
        for (tool, arguments) in [("type_text", ["text": "x"]), ("press_key", ["key": "a"]), ("click", ["x": 1, "y": 1]),
                                  ("scroll", ["element_index": "4"]), ("click", ["label": "Save", "element_index": "4"]),
                                  ("set_value", ["label": "Note", "value": "x"]), ("select_text", ["label": "Note", "text": "x"])] as [(String, [String: Any])] {
            XCTAssertTrue(SharedWorkspace.needsUnchangedWindow(tool: tool, arguments: arguments), tool)
        }
        for (tool, arguments) in [("scroll", ["label": "List"]), ("press_menu", ["path": "File > Save"])] as [(String, [String: Any])] {
            XCTAssertFalse(SharedWorkspace.needsUnchangedWindow(tool: tool, arguments: arguments), tool)
        }
    }

    func testOtherAppsContinueWithoutReadingTheirFocusedWindows() throws {
        let probe = Probe()
        probe.foreground = 100
        try check(probe)
        XCTAssertEqual(probe.foregroundReads, 1)
        XCTAssertEqual(probe.windowReads, 0)
    }

    func testProvenDifferentPinnedWindowCanContinueInTheSameApp() throws {
        let probe = Probe()
        try check(probe, pin: 20)
        XCTAssertEqual(probe.foregroundReads, 2)
        XCTAssertEqual(probe.windowReads, 2)
    }

    func testSameUnknownOrUnenforcedWindowCannotBypassOverlap() {
        let same = Probe()
        XCTAssertThrowsError(try check(same, pin: 10))
        let unknown = Probe()
        unknown.window = nil
        XCTAssertThrowsError(try check(unknown, pin: 20))
        let rawArgument = Probe()
        XCTAssertThrowsError(try check(rawArgument, arguments: ["window_id": 20]))
        let appWide = Probe()
        XCTAssertThrowsError(try check(appWide, tool: "press_menu", pin: 20))
    }

    func testWindowSwitchOntoPinnedTargetDuringForegroundRecheckRefuses() {
        let probe = Probe()
        probe.onForegroundRead = { count in if count == 2 { probe.window = 20 } }
        XCTAssertThrowsError(try check(probe, pin: 20)) { error in
            XCTAssertEqual(ToolCallResult.delivery(of: error), .notSent)
        }
        XCTAssertEqual(probe.windowReads, 2)
    }

    func testUserSwitchToAnotherAppDuringWindowReadAllowsBackgroundWork() throws {
        let probe = Probe()
        probe.onForegroundRead = { count in if count == 2 { probe.foreground = 100 } }
        try check(probe, pin: 20)
        XCTAssertEqual(probe.windowReads, 1)
    }

    func testUnknownForegroundRefusesInsteadOfAssumingTheTargetIsBackground() {
        for fail in [false, true] {
            let probe = Probe()
            probe.foreground = 0
            probe.failForeground = fail
            XCTAssertThrowsError(try check(probe)) { error in
                XCTAssertEqual(ToolCallResult.delivery(of: error), .notSent)
            }
        }
    }

    func testIdleAndExplicitForegroundWorkKeepTheirExistingBehavior() throws {
        let idle = Probe()
        idle.idle = idle.threshold
        try check(idle)
        XCTAssertEqual(idle.targetReads, 0)
        let foreground = Probe()
        try check(foreground, background: false)
        XCTAssertEqual(foreground.idleReads, 0)
        let benchmark = Probe()
        benchmark.threshold = 0
        try check(benchmark)
        XCTAssertEqual(benchmark.foregroundReads, 0)
    }

    func testReadsBrowserContainersAndPrivateClipboardNeverObserveTheDesktop() throws {
        for tool in ["query", "get_app_state", "wait_for", "list_apps", "browser", "clipboard", BatchTool.name, HandoffTool.name] {
            let probe = Probe()
            try check(probe, tool: tool, arguments: ["action": "write"])
            XCTAssertEqual(probe.idleReads, 0, tool)
        }
        let copy = Probe()
        try check(copy, tool: "press_key", arguments: ["key": "cmd+c"])
        XCTAssertEqual(copy.idleReads, 0)
        for key in ["cmd+x", "cmd+v"] {
            XCTAssertThrowsError(try check(Probe(), tool: "press_key", arguments: ["key": key]))
        }
    }

    func testUnresolvedAppKeepsTheExistingResolutionPath() throws {
        let probe = Probe()
        probe.target = nil
        try check(probe)
        XCTAssertEqual(probe.foregroundReads, 0)
    }

    func testElementClicksMayRunThroughAccessibilityWhileTheUserIsActive() throws {
        for args: [String: Any] in [["element_index": "4"], ["label": "Save"], ["ref": "e4"],
                                    ["label": "Save", "click_method": "accessibility", "click_count": 1]] {
            XCTAssertTrue(SharedWorkspace.admitsAccessibilityOnly(tool: "click", arguments: ["app": "test-app"].merging(args) { _, v in v },
                backgroundOnly: true, pinnedWindowID: nil, observation: Probe().observation), "\(args)")
            try SharedWorkspace.$accessibilityOnly.withValue(true) { try check(Probe(), tool: "click", arguments: args) }
        }
    }

    func testValueWritesMayRunThroughAccessibilityWhileTheUserIsActive() throws {
        let admitted: [(String, [String: Any])] = [
            ("set_value", ["element_index": "4", "value": "Ada"]),
            ("set_value", ["label": "Name", "value": ""]),
            ("set_value", ["ref": "e4", "value": "x"]),
            ("select_text", ["element_index": "4", "text": "quick"]),
            ("select_text", ["label": "Body", "start": 3, "length": 2]),
        ]
        for (tool, args) in admitted {
            XCTAssertTrue(SharedWorkspace.admitsAccessibilityOnly(tool: tool, arguments: ["app": "test-app"].merging(args) { _, v in v },
                backgroundOnly: true, pinnedWindowID: nil, observation: Probe().observation), "\(tool) \(args)")
            try SharedWorkspace.$accessibilityOnly.withValue(true) { try check(Probe(), tool: tool, arguments: args) }
        }
    }

    func testPointerKeysAndUnknownForegroundStayRefusedWhileTheUserIsActive() {
        let refused: [(String, [String: Any])] = [
            ("click", ["x": 10, "y": 10]), ("click", ["label": "Save", "click_count": 2]),
            ("click", ["label": "Save", "mouse_button": "right"]), ("click", ["label": "Save", "click_method": "sky_click"]),
            ("click", [:]), ("type_text", ["text": "hi"]),
            ("set_value", [:]), ("set_value", ["element_index": "4"]), ("set_value", ["value": "x"]),
            ("select_text", [:]), ("select_text", ["element_index": "4"]),
            ("scroll", ["element_index": "4"]), ("perform_secondary_action", ["element_index": "4"]),
        ]
        for (tool, args) in refused {
            XCTAssertFalse(SharedWorkspace.admitsAccessibilityOnly(tool: tool, arguments: ["app": "test-app"].merging(args) { _, v in v },
                backgroundOnly: true, pinnedWindowID: nil, observation: Probe().observation), "\(tool) \(args)")
            XCTAssertThrowsError(try SharedWorkspace.$accessibilityOnly.withValue(true) { try check(Probe(), tool: tool, arguments: args) },
                                 "\(tool) \(args)")
        }
        let unknown = Probe()
        unknown.failForeground = true
        XCTAssertFalse(SharedWorkspace.admitsAccessibilityOnly(tool: "click", arguments: ["app": "test-app", "label": "Save"],
            backgroundOnly: true, pinnedWindowID: nil, observation: unknown.observation))
        XCTAssertThrowsError(try SharedWorkspace.$accessibilityOnly.withValue(true) { try check(unknown, tool: "click", arguments: ["label": "Save"]) })
        // Without the accessibility-only admission, an element click in the user's app is refused as before.
        XCTAssertThrowsError(try check(Probe(), tool: "click", arguments: ["label": "Save"]))
    }

    func testDispatcherRunsAnActiveUserElementClickInStrictBackgroundMode() {
        let probe = Probe()
        let dispatcher = ComputerUseToolDispatcher(actionPolicyURL: absentPolicyURL(), workspaceObservation: probe.observation)
        let result = RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1"]) {
            dispatcher.callToolAsResult(name: "click", arguments: ["app": "test-app", "label": "A missing button"])
        }
        // Admitted past the shared-workspace check, in strict mode: the fake app is then "not running" (strict
        // mode never launches an app), not "the user is active".
        XCTAssertFalse(result.textContent.contains("user is active"), result.textContent)
        XCTAssertTrue(result.textContent.contains("not running"), result.textContent)
        XCTAssertEqual(result.deliveryState, .notSent)
    }

    func testDispatcherRunsAnActiveUserValueWriteInStrictBackgroundMode() {
        let probe = Probe()
        let dispatcher = ComputerUseToolDispatcher(actionPolicyURL: absentPolicyURL(), workspaceObservation: probe.observation)
        let result = RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1"]) {
            dispatcher.callToolAsResult(name: "set_value", arguments: ["app": "test-app", "element_index": "1", "value": "x"])
        }
        XCTAssertFalse(result.textContent.contains("user is active"), result.textContent)
        XCTAssertTrue(result.textContent.contains("not running"), result.textContent)
        XCTAssertEqual(result.deliveryState, .notSent)
        // An incomplete write is not admitted: without a value the argument check refuses it before the
        // shared-workspace decision, so nothing is sent and the reply is not a user-activity refusal.
        let incomplete = RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1"]) {
            dispatcher.callToolAsResult(name: "set_value", arguments: ["app": "test-app", "element_index": "1"])
        }
        XCTAssertTrue(incomplete.isError)
        XCTAssertFalse(incomplete.textContent.contains("user is active"), incomplete.textContent)
        XCTAssertEqual(incomplete.deliveryState, .notSent)
    }

    func testDispatcherRefusesBeforeLabelHealingOrNativeAction() {
        let probe = Probe()
        let dispatcher = ComputerUseToolDispatcher(actionPolicyURL: absentPolicyURL(), workspaceObservation: probe.observation)
        let result = RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1"]) {
            dispatcher.callToolAsResult(name: "click", arguments: ["app": "test-app", "label": "A missing button", "click_count": 2])
        }
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.failureCode, .backgroundUnsupported)
        XCTAssertEqual(result.deliveryState, .notSent)
        XCTAssertEqual(probe.foregroundReads, 1)
        XCTAssertTrue(result.textContent.contains("user is active"))
    }

    func testDispatcherKeepsPrivateClipboardIndependentOfUserActivity() {
        let probe = Probe()
        let dispatcher = ComputerUseToolDispatcher(actionPolicyURL: absentPolicyURL(), workspaceObservation: probe.observation)
        ClientScope.with(UUID().uuidString) {
            RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1"]) {
                let write = dispatcher.callToolAsResult(name: "clipboard", arguments: ["action": "write", "text": "private text"])
                let read = dispatcher.callToolAsResult(name: "clipboard", arguments: ["action": "read"])
                XCTAssertFalse(write.isError)
                XCTAssertEqual(read.textContent, "private text")
            }
        }
        XCTAssertEqual(probe.idleReads, 0)
    }

    private func absentPolicyURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("shared-workspace-\(UUID().uuidString).json")
    }
}
