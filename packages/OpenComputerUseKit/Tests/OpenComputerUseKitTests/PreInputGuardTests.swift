import XCTest
@testable import OpenComputerUseKit

/// Pure decisions only. No app is read and no input is posted.
final class PreInputGuardTests: XCTestCase {
    private func baseline(_ tool: String, _ arguments: [String: Any], generation: UInt64 = 3) -> PreInputGuard.Baseline {
        PreInputGuard.Baseline(number: 2, description: tool, pid: 42, tool: tool,
                               opensSurface: PreInputGuard.mayOpenSurface(tool: tool, arguments: arguments),
                               surfaceGeneration: generation)
    }

    func testStepsThatStayInTheFieldAreNotOpeners() {
        XCTAssertFalse(PreInputGuard.mayOpenSurface(tool: "type_text", arguments: ["text": "Quarterly notes"]))
        XCTAssertFalse(PreInputGuard.mayOpenSurface(tool: "set_value", arguments: ["value": "12"]))
        XCTAssertFalse(PreInputGuard.mayOpenSurface(tool: "scroll", arguments: [:]))
        for key in ["a", "7", "Left", "arrowdown", "BackSpace", "shift+left", "page_down"] {
            XCTAssertFalse(PreInputGuard.mayOpenSurface(tool: "press_key", arguments: ["key": key]), key)
        }
    }

    func testStepsThatCanOpenADialogAreFollowed() {
        XCTAssertTrue(PreInputGuard.mayOpenSurface(tool: "type_text", arguments: ["text": "name\n"]))
        XCTAssertTrue(PreInputGuard.mayOpenSurface(tool: "click", arguments: ["label": "Export"]))
        XCTAssertTrue(PreInputGuard.mayOpenSurface(tool: "press_menu", arguments: [:]))
        XCTAssertTrue(PreInputGuard.mayOpenSurface(tool: "press_key", arguments: [:]))
        for key in ["return", "Enter", "escape", "tab", "space", "cmd+s", "ctrl+o", "⌘⇧G", "f5"] {
            XCTAssertTrue(PreInputGuard.mayOpenSurface(tool: "press_key", arguments: ["key": key]), key)
        }
        XCTAssertTrue(PreInputGuard.mayOpenSurface(tool: "some_future_tool", arguments: [:]))
    }

    func testStopsWhenASheetAppearsAfterTyping() {
        let typed = baseline("type_text", ["text": "abc"])
        XCTAssertTrue(PreInputGuard.shouldStop(after: typed, nextPid: 42, nextIsInput: true, current: 4))
        XCTAssertFalse(PreInputGuard.shouldStop(after: typed, nextPid: 42, nextIsInput: true, current: 3),
                       "Nothing appeared")
    }

    func testDoesNotStopWithoutEvidenceOrForAnotherAppOrAReadOrAnOpener() {
        let typed = baseline("type_text", ["text": "abc"])
        XCTAssertFalse(PreInputGuard.shouldStop(after: nil, nextPid: 42, nextIsInput: true, current: 9))
        XCTAssertFalse(PreInputGuard.shouldStop(after: typed, nextPid: 42, nextIsInput: true, current: nil),
                       "An unwatched app keeps the old behaviour")
        XCTAssertFalse(PreInputGuard.shouldStop(after: typed, nextPid: 7, nextIsInput: true, current: 9))
        XCTAssertFalse(PreInputGuard.shouldStop(after: typed, nextPid: 42, nextIsInput: false, current: 9))
        XCTAssertFalse(PreInputGuard.shouldStop(after: baseline("press_key", ["key": "cmd+shift+g"]),
                                                nextPid: 42, nextIsInput: true, current: 9),
                       "A shortcut that opens a sheet is followed into it")
    }

    func testStopLineNamesTheDeliveredStepAndTheUnsentOnes() {
        let line = PreInputGuard.stopLine(app: "TextEdit", afterStep: 2, description: "type_text \"abc\"", notRun: "3-4")
        XCTAssertTrue(line.contains("after step 2"))
        XCTAssertTrue(line.contains("Steps 3-4 were not run"))
    }
}
