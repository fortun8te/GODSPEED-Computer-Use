import CoreGraphics
import XCTest
@testable import OpenComputerUseKit

/// Windows in the Dock, apps running without a window, and popups over a click point.
final class BackgroundReachTests: XCTestCase {
    // MARK: Windows

    func testWindowPresence() {
        XCTAssertEqual(AppWindowPresence.classify(windows: nil), .unknown)
        XCTAssertEqual(AppWindowPresence.classify(windows: []), .none)
        XCTAssertEqual(AppWindowPresence.classify(windows: [true, true]), .minimized)
        XCTAssertEqual(AppWindowPresence.classify(windows: [true, false]), .visible)
    }

    func testAMissedWindowReadIsTriedAgainButAnAppWithoutWindowsIsNot() {
        func reread(_ presence: AppWindowPresence, _ answers: [String?]) -> (window: String?, reads: Int, waited: TimeInterval) {
            var clock = 0.0, reads = 0
            let window = AppWindowPresence.reread(upTo: 0.35, presence: { presence }, find: { () -> String? in
                reads += 1
                return reads <= answers.count ? answers[reads - 1] : nil
            }, now: { clock }, pause: { clock += $0 })
            return (window, reads, clock)
        }
        for presence in [AppWindowPresence.visible, .minimized, .unknown] {
            let found = reread(presence, [nil, "main"])
            XCTAssertEqual(found.window, "main")
            XCTAssertEqual(found.reads, 2)
        }
        let none = reread(.none, ["main"])
        XCTAssertNil(none.window)
        XCTAssertEqual(none.reads, 0)
        let silent = reread(.unknown, [])
        XCTAssertNil(silent.window)
        XCTAssertLessThan(silent.waited, 0.5)
    }

    func testBackgroundInputDoesNotPauseThePersonsOwnInput() throws {
        for state in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
            XCTAssertEqual(try XCTUnwrap(BackgroundEventSource.make(state, environment: [:])).localEventsSuppressionInterval, 0)
            let off = try XCTUnwrap(BackgroundEventSource.make(state, environment: [BackgroundEventSource.disableEnvironmentKey: "0"]))
            XCTAssertGreaterThan(off.localEventsSuppressionInterval, 0)
        }
    }

    private func show(_ states: [AppWindowPresence], launching: Bool = false, documentApp: Bool = false)
        throws -> (text: String, reopened: Int, state: DeliveryState?) {
        var queue = states, reopened = 0
        let result = try SmartSteps.showWindow(
            of: "Chat", pid: 1, launching: launching, documentApp: documentApp,
            presence: { _ in queue.count > 1 ? queue.removeFirst() : queue[0] }, waitLimit: 0.25) { reopened += 1 }
        return (result.textContent, reopened, result.deliveryState)
    }

    func testARunningAppWithoutAWindowIsAskedForOneOnce() throws {
        let shown = try show([.none, .visible])
        XCTAssertEqual(shown.reopened, 1)
        XCTAssertEqual(shown.state, .verified)
        let silent = try show([.none])
        XCTAssertEqual(silent.reopened, 1)
        XCTAssertEqual(silent.state, .acknowledged)
        XCTAssertTrue(silent.text.contains("no window yet"), silent.text)
    }

    func testNothingIsReopenedWhenThereIsAWindowOrItWouldOpenADialog() throws {
        XCTAssertEqual(try show([.visible]).reopened, 0)
        XCTAssertEqual(try show([.unknown]).reopened, 0)
        XCTAssertEqual(try show([.none], documentApp: true).reopened, 0)
        XCTAssertEqual(try show([.none, .visible], launching: true).reopened, 0)
        let minimized = try show([.minimized])
        XCTAssertEqual(minimized.reopened, 0, "restoring a window would put it in front of the person")
        XCTAssertTrue(minimized.text.contains("minimized"))
    }

    func testOpeningSomethingThatIsNotThereSaysNothingWasSent() {
        for arguments in [["app": "No Such App 4711"], ["path": "/no/such/file-4711.txt"]] {
            XCTAssertThrowsError(try SmartSteps.open(arguments: arguments, browser: { _ in .text("") })) { error in
                XCTAssertEqual((error as? ComputerUseError)?.deliveryState, .notSent)
            }
        }
    }

    func testDocumentAppsAreRecognised() {
        XCTAssertTrue(AppWindowPresence.isDocumentApp(info: ["CFBundleDocumentTypes": [["NSDocumentClass": "Document"]]]))
        XCTAssertFalse(AppWindowPresence.isDocumentApp(info: ["CFBundleDocumentTypes": [["CFBundleTypeRole": "Viewer"]]]))
        XCTAssertFalse(AppWindowPresence.isDocumentApp(info: nil))
    }

    func testAMinimizedWindowOnlyTakesAccessibilityActions() {
        func eligible(_ tool: String, _ arguments: [String: Any]) -> Bool {
            SharedWorkspace.accessibilityOnlyEligible(tool: tool, arguments: arguments)
        }
        XCTAssertTrue(eligible("click", ["label": "Send"]))
        XCTAssertTrue(eligible("set_value", ["label": "Name", "value": "x"]))
        for (tool, arguments) in [("click", ["x": 4, "y": 5]), ("press_key", ["key": "Return"]), ("type_text", ["text": "hi"]),
                                  ("scroll", ["label": "List", "direction": "down"]), ("hover", ["label": "Send"])] as [(String, [String: Any])] {
            XCTAssertFalse(eligible(tool, arguments), tool)
            XCTAssertTrue(AppWindowPresence.windowInputTools.contains(tool), tool)
        }
        for tool in ["press_menu", "open", "save_as", "get_app_state", "query"] {
            XCTAssertFalse(AppWindowPresence.windowInputTools.contains(tool), tool)
        }
    }

    func testAnAdmittedSecondaryActionIsNotRefusedAgainUnlessItShowsSomething() throws {
        let named: [String: Any] = ["app": "Notes", "label": "Volume"]
        func validate(_ action: String?) throws {
            var arguments = named
            arguments["action"] = action
            try StrictBackground.validate("perform_secondary_action", arguments: arguments)
        }
        try StrictBackground.$requested.withValue(true) {
            XCTAssertThrowsError(try validate("AXIncrement"))
            try SharedWorkspace.$accessibilityOnly.withValue(true) {
                XCTAssertNoThrow(try validate("AXIncrement"))
                for action in ["AXRaise", "Raise", "AXShowMenu", "show menu", nil] {
                    XCTAssertThrowsError(try validate(action), action ?? "none")
                }
            }
        }
    }

    func testAnAppThatNeverShowsWebContentIsProbedLessAndLess() {
        LazyWebAreaProbeCache.resetForTesting()
        defer { LazyWebAreaProbeCache.resetForTesting() }
        var now: TimeInterval = 0, probes = 0
        while now < 3_600 {
            if !LazyWebAreaProbeCache.recentlyMissed(pid: 5, windowID: 6, now: now) {
                probes += 1
                LazyWebAreaProbeCache.record(pid: 5, windowID: 6, foundWebArea: false, now: now)
            }
            now += 5
        }
        XCTAssertLessThanOrEqual(probes, 6, "it was 120 an hour")
        LazyWebAreaProbeCache.record(pid: 5, windowID: 6, foundWebArea: true, now: now)
        LazyWebAreaProbeCache.record(pid: 5, windowID: 6, foundWebArea: false, now: now)
        XCTAssertFalse(LazyWebAreaProbeCache.recentlyMissed(pid: 5, windowID: 6, now: now + 31), "seeing web content starts over")
    }

    // MARK: Popups

    private let point = CGPoint(x: 150, y: 80)
    private func window(_ id: CGWindowID, pid: pid_t = 42, layer: Int = 0, title: String = "",
                        bounds: CGRect = CGRect(x: 100, y: 50, width: 200, height: 100)) -> PopupCover.Surface {
        .init(id: id, pid: pid, layer: layer, title: title, alpha: 1, bounds: bounds)
    }
    private var main: PopupCover.Surface { window(10, title: "Main", bounds: CGRect(x: 0, y: 0, width: 900, height: 700)) }

    private func covering(_ windows: [PopupCover.Surface], hits: [CGWindowID: CGWindowID]) -> CGWindowID? {
        PopupCover.covering(windows: windows, pid: 42, target: 10, point: point, hitBelow: { hits[$0] })
    }

    func testAPopupOverThePointIsFound() {
        XCTAssertEqual(covering([window(11), main], hits: [0: 11]), 11)
        XCTAssertEqual(covering([window(12, layer: 101, title: "Menu"), main], hits: [0: 12]), 12)
    }

    func testAPopupUnderAnotherAppsWindowIsFound() {
        let foreign = window(20, pid: 9)
        XCTAssertEqual(covering([foreign, window(11), main], hits: [0: 20, 20: 11]), 11)
    }

    func testClickThroughOverlaysAndUnconfirmedPopupsDoNotStopAClick() {
        XCTAssertNil(covering([window(11), main], hits: [0: 10]), "the pointer passes through it")
        XCTAssertNil(covering([window(11), main], hits: [:]), "no answer from the hit test")
    }

    func testOtherWindowsAreNotPopups() {
        XCTAssertNil(covering([main, window(11)], hits: [0: 10]), "behind the target")
        XCTAssertNil(covering([window(20, pid: 9), main], hits: [0: 20, 20: 10]), "another app")
        XCTAssertNil(covering([window(13, title: "Second document"), main], hits: [0: 13, 13: 10]))
        XCTAssertNil(covering([window(11, bounds: CGRect(x: 400, y: 400, width: 50, height: 50)), main], hits: [0: 10]))
        XCTAssertNil(covering([window(11)], hits: [0: 11]), "the target is not on screen")
    }

    func testTheHitTestNeverLoops() {
        XCTAssertNil(covering([window(20, pid: 9), window(11), main], hits: [0: 20, 20: 20]))
    }

    func testPopupKillSwitch() {
        XCTAssertTrue(PopupCover.isEnabled(environment: [:]))
        XCTAssertFalse(PopupCover.isEnabled(environment: [PopupCover.disableEnvironmentKey: "0"]))
    }
}
