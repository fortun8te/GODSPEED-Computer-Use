import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

final class PinnedKeyFocusTests: XCTestCase {
    func testABackgroundAppWithoutAFocusedWindowIsNotAChangedWindow() {
        XCTAssertEqual(PinnedKeyFocus.classify(status: .noValue, isPinnedWindow: false), .unfocused)
        XCTAssertTrue(PinnedKeyFocus.allowsWindowAddressedKey(.unfocused, targetPID: 5, foregroundPID: 9))
    }

    func testNoFocusedWindowIsRefusedInFrontOrWhenTheFrontAppIsUnknown() {
        XCTAssertFalse(PinnedKeyFocus.allowsWindowAddressedKey(.unfocused, targetPID: 5, foregroundPID: 5))
        XCTAssertFalse(PinnedKeyFocus.allowsWindowAddressedKey(.unfocused, targetPID: 5, foregroundPID: nil))
    }

    func testAnotherFocusedWindowOrASilentAppIsAlwaysRefused() {
        XCTAssertEqual(PinnedKeyFocus.classify(status: .success, isPinnedWindow: true), .confirmed)
        XCTAssertEqual(PinnedKeyFocus.classify(status: .success, isPinnedWindow: false), .elsewhere)
        for status in [AXError.cannotComplete, .invalidUIElement, .apiDisabled, .attributeUnsupported] {
            XCTAssertEqual(PinnedKeyFocus.classify(status: status, isPinnedWindow: true), .unreadable)
        }
        for focus in [PinnedKeyFocus.elsewhere, .unreadable] {
            XCTAssertFalse(PinnedKeyFocus.allowsWindowAddressedKey(focus, targetPID: 5, foregroundPID: 9))
        }
    }

    func testRefusalsSayWhatToDoWhenReadingAgainCannotHelp() {
        for message in [PinnedKeyFocus.elsewhere.advice(windowID: 7), PinnedKeyFocus.unfocused.advice(windowID: 7),
                        PinnedKeyFocus.minimizedAdvice(windowID: 7)] {
            let error = ComputerUseError.windowChanged(7, advice: message)
            let text = error.errorDescription ?? ""
            XCTAssertTrue(text.hasPrefix("WINDOW_CHANGED. Window 7 is"), text)
            XCTAssertTrue(text.contains("Nothing was sent."), text)
            XCTAssertFalse(text.contains("Read the intended window again"), text)
            XCTAssertEqual(error.deliveryState, .notSent)
        }
        XCTAssertNil(PinnedKeyFocus.unreadable.advice(windowID: 7))
        XCTAssertTrue(ComputerUseError.windowChanged(7).errorDescription?.contains("Read the intended window again") == true)
    }

    func testOnlyAShortReadMissingAKnownNumberIsReadAgain() {
        func wider(_ index: Int, shown: Bool = false, high: Int? = 700, complete: Bool = false) -> Bool {
            ElementNumbering.needsWiderRead(index: index, shown: shown, highWater: high, complete: complete)
        }
        XCTAssertTrue(wider(624))
        XCTAssertFalse(wider(624, shown: true))
        XCTAssertFalse(wider(624, complete: true), "a full read proves the control is gone")
        XCTAssertFalse(wider(700), "a number that was never handed out")
        XCTAssertFalse(wider(-1))
        XCTAssertFalse(wider(624, high: nil))
    }

    func testANumberIsHeldUntilItsElementGoesUnseen() {
        let numbering = ElementNumbering()
        numbering.beginSnapshot()
        let number = numbering.number(for: AXUIElementCreateApplication(1), role: "AXButton")
        numbering.endSnapshot()
        XCTAssertTrue(numbering.holds(number))
        XCTAssertFalse(numbering.holds(number + 1))
        for _ in 0...ElementNumbering.keptGenerations { numbering.beginSnapshot(); numbering.endSnapshot() }
        XCTAssertFalse(numbering.holds(number))
    }
}
