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

    func testWebBasedAppsAndUnknownFieldsGetRealKeys() {
        XCTAssertTrue(ComputerUseService.needsRealKeys(hasKnownField: true, webBasedApp: true))
        XCTAssertTrue(ComputerUseService.needsRealKeys(hasKnownField: false, webBasedApp: false))
        XCTAssertFalse(ComputerUseService.needsRealKeys(hasKnownField: true, webBasedApp: false))
    }

    /// macOS reports Discord's process id as -1 after it updates itself.
    func testAProcessIsFoundByItsExecutableOnlyWhenThereIsOne() {
        let list: [(pid: pid_t, path: String)] = [(5, "/A/Chat"), (6, "/A/Helper"), (7, "/B/Two"), (8, "/B/Two")]
        XCTAssertEqual(AppDiscovery.livePID(executable: "/A/Chat", processes: { list }), 5)
        XCTAssertNil(AppDiscovery.livePID(executable: "/B/Two", processes: { list }))
        XCTAssertNil(AppDiscovery.livePID(executable: "/C", processes: { list }))
        let own = AppDiscovery.runningExecutables().first { $0.pid == getpid() }
        XCTAssertNotNil(own, "the live process list includes this test")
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
