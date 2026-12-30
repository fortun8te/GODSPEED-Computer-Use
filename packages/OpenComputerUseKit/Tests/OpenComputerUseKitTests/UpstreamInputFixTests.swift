import XCTest
@testable import OpenComputerUseKit

/// Small input fixes taken from other open source drivers.
final class UpstreamInputFixTests: XCTestCase {
    private func pick(_ requested: String, from titles: [String]) -> String? {
        var pick = MenuTitlePick<String>(requested: requested)
        for title in titles where pick.offer(title, title: title) { break }
        return pick.item
    }

    func testAnExactMenuTitleWinsOverOneWithAnEllipsis() {
        for titles in [["Open…", "Open"], ["Open", "Open…"]] {
            XCTAssertEqual(pick("Open", from: titles), "Open")
            XCTAssertEqual(pick("open...", from: titles), "Open…")
        }
    }

    func testTheEllipsisMayStillBeLeftOut() {
        XCTAssertEqual(pick("save as", from: ["Save", "Save As…", "Export…"]), "Save As…")
        XCTAssertNil(pick("Print", from: ["Save", "Save As…"]))
    }

    /// Both presses marked as the second click read as two double-clicks.
    func testADoubleClickCountsUp() {
        XCTAssertEqual(InputSimulation.clickStates(for: 2), [1, 2])
        XCTAssertEqual(InputSimulation.clickStates(for: 3), [1, 2, 3])
        XCTAssertEqual(InputSimulation.clickStates(for: 1), [1])
        XCTAssertEqual(InputSimulation.clickStates(for: 0), [1])
    }
}
