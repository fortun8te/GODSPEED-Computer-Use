import XCTest
@testable import OpenComputerUseKit

final class LateWriteTests: XCTestCase {
    private func wait(limit: TimeInterval = 0.4, readyAt: TimeInterval) -> (value: String?, reads: Int, waited: TimeInterval) {
        var clock: TimeInterval = 0, reads = 0
        let value = ComputerUseService.waitUntil(limit: limit, now: { clock }, pause: { clock += $0 }) { () -> String? in
            reads += 1
            return clock >= readyAt ? "new" : nil
        }
        return (value, reads, clock)
    }

    /// Discord's quick switcher: the write landed, but a moment after the first read.
    func testAWriteThatShowsUpLateIsStillSeen() {
        XCTAssertEqual(wait(readyAt: 0.15).value, "new")
    }

    func testAFieldThatUpdatesAtOnceCostsNoWait() {
        let result = wait(readyAt: 0)
        XCTAssertEqual(result.reads, 1)
        XCTAssertEqual(result.waited, 0)
    }

    func testAFieldThatNeverChangesGivesUpInTime() {
        let result = wait(readyAt: 9)
        XCTAssertNil(result.value)
        XCTAssertLessThanOrEqual(result.waited, 0.45)
    }

    func testTheLeanToolListIsTheDefaultAndCanBeTurnedOff() throws {
        XCTAssertTrue(ToolDefinitions.leanListingEnabled([:]))
        XCTAssertTrue(ToolDefinitions.leanListingEnabled(["OPEN_COMPUTER_USE_LEAN_TOOL_LIST": "1"]))
        XCTAssertFalse(ToolDefinitions.leanListingEnabled(["OPEN_COMPUTER_USE_LEAN_TOOL_LIST": "0"]))
        func size(_ lean: Bool) throws -> Int {
            try JSONSerialization.data(withJSONObject: ToolDefinitions.configured(
                virtualDisplayEnabled: false, browserAvailable: false, backgroundOnly: true, leanListing: lean).map(\.asDictionary)).count
        }
        XCTAssertLessThan(try size(true), try size(false) * 85 / 100)
        for name in ToolDefinitions.batchOnlyTools { XCTAssertTrue(ToolDefinitions.isKnown(name), "\(name) stays callable") }
    }
}
