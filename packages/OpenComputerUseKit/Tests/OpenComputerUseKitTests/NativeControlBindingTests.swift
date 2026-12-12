import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

final class NativeControlBindingTests: XCTestCase {
    let owner = TargetedAppIdentity(pid: 7, bundleIdentifier: "org.example.App", launchedAt: Date(timeIntervalSince1970: 12))

    func testNamedWindowLookupRetainsOnlyTheSameClientAndExactProcess() {
        var index = ObservedWindowHistory<String>(capacity: 2, lifetime: 10)
        index.observe(.init(id: 1, app: owner), root: "A", client: "one", now: 0)
        index.observe(.init(id: 2, app: owner), root: "B", client: "one", now: 1)
        XCTAssertEqual(index.root(for: 1, app: owner, client: "one", now: 4), "A")
        XCTAssertNil(index.root(for: 1, app: owner, client: "other", now: 4))
        let replacement = TargetedAppIdentity(pid: 7, bundleIdentifier: owner.bundleIdentifier, launchedAt: Date())
        XCTAssertNil(index.root(for: 1, app: replacement, client: "one", now: 4))
        index.observe(.init(id: 3, app: owner), root: "C", client: "one", now: 6)
        XCTAssertNil(index.root(for: 1, app: owner, client: "one", now: 6))
        XCTAssertEqual(index.root(for: 2, app: owner, client: "one", now: 7), "B")
        XCTAssertNil(index.root(for: 2, app: owner, client: "one", now: 11))
        index.remove(processes: [owner.pid])
        XCTAssertNil(index.root(for: 3, app: owner, client: "one", now: 11))
    }

    func testWindowNumberAndPIDReuseNeverRestoreAnOldRoot() {
        var history = ObservedWindowHistory<String>()
        let unknown = TargetedAppIdentity(pid: owner.pid, bundleIdentifier: owner.bundleIdentifier, launchedAt: nil)
        history.observe(.init(id: 22, app: unknown), root: "unknown")
        XCTAssertNil(history.root(for: 22, app: unknown))
        history.observe(.init(id: 22, app: owner), root: "one")
        let other = TargetedAppIdentity(pid: 12, bundleIdentifier: owner.bundleIdentifier, launchedAt: Date())
        history.observe(.init(id: 22, app: other), root: "two")
        XCTAssertNil(history.root(for: 22, app: owner))
        XCTAssertEqual(history.root(for: 22, app: other), "two")
        history.clear()
        XCTAssertNil(history.root(for: 22, app: other))
    }

    func testLiveToggleAssignmentsAreIdempotentAndCheckTheirEffects() throws {
        var state = false, actions = 0
        for (request, delivery) in [("yes", DeliveryState.verified), ("1", .notSent), ("off", .verified), ("false", .notSent)] {
            let effect = try ToggleAssignment.apply(request, role: "AXCheckBox", read: { state }, press: {
                actions += 1
                state.toggle()
                return .success
            })
            XCTAssertEqual(effect, delivery)
        }
        XCTAssertFalse(state)
        XCTAssertEqual(actions, 2)
    }

    func testUnknownToggleOrUnclearRequestCannotDispatch() {
        for (request, observed, role) in [("on", nil, "AXCheckBox"), ("oops", true, "AXCheckBox"), ("no", true, "AXRadioButton")] {
            XCTAssertThrowsError(try ToggleAssignment.apply(request, role: role, read: { observed },
                                                           press: { XCTFail("No press allowed"); return .success })) {
                XCTAssertEqual(ToolCallResult.delivery(of: $0), .notSent)
            }
        }
    }

    func testToggleAcknowledgementNeverBecomesProofOrTriggersASecondPress() {
        for (response, expected) in [(AXError.success, DeliveryState.acknowledged), (.cannotComplete, .outcomeUnknown)] {
            var time = 0.0, presses = 0
            XCTAssertThrowsError(try ToggleAssignment.apply("on", role: "AXSwitch", read: { false },
                press: { presses += 1; return response }, now: { time }, pause: { time += $0 })) {
                XCTAssertEqual(ToolCallResult.delivery(of: $0), expected)
            }
            XCTAssertEqual(presses, 1)
        }
    }
    func testExpiredRequestCannotPressAToggleOrAdvanceAPageAfterReading() {
        var presses = 0
        XCTAssertThrowsError(try RequestDeadline.withDeadline(0) {
            try ToggleAssignment.apply("on", role:"AXCheckBox", read:{ false }, press: {
                presses += 1
                return .success
            })
        }) { XCTAssertEqual(ToolCallResult.delivery(of: $0),.notSent) }
        XCTAssertThrowsError(try RequestDeadline.withDeadline(0) {
            try NativePageScroll(direction:"down").perform(count:1, position:{ 0.3 }, press: {
                presses += 1
                return .success
            })
        }) { XCTAssertEqual(ToolCallResult.delivery(of: $0),.notSent) }
        XCTAssertEqual(presses, 0)
    }

    func testValueReadBackNeverOutlivesTheRequestBudget() {
        var reads = 0, time = 0.0
        XCTAssertThrowsError(try RequestDeadline.withDeadline(0) {
            try verifySetValueReadBack(requested: "123", elementIndex:"7",
                                       read: { reads += 1; return nil }, validate: {},
                                       now: { time }, sleep: { time += $0 })
        })
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(time, 0)
    }
}
