import XCTest
@testable import OpenComputerUseKit

final class ControlRouteTests: XCTestCase {
    func testOnlyAKnownEmptyActionListMakesAControlARealClick() {
        XCTAssertTrue(ComputerUseService.clickableWithoutActions(role: "AXLink", actions: []))
        XCTAssertFalse(ComputerUseService.clickableWithoutActions(role: "AXLink", actions: nil))
        XCTAssertFalse(ComputerUseService.clickableWithoutActions(role: "AXLink", actions: ["AXPress"]))
        XCTAssertFalse(ComputerUseService.clickableWithoutActions(role: "AXStaticText", actions: []))
        XCTAssertFalse(ComputerUseService.clickableWithoutActions(role: nil, actions: []))
    }

    func testPopupKeysNeverContainTheSpaceThatOpensTheMenu() {
        XCTAssertEqual(PopUpTypeSelect.letters(for: "High"), "High")
        XCTAssertEqual(PopUpTypeSelect.letters(for: "Every week"), "Every")
        XCTAssertEqual(PopUpTypeSelect.letters(for: "12 pt"), "12")
        for item in ["", " High", "-", "\u{2026}"] { XCTAssertNil(PopUpTypeSelect.letters(for: item)) }
    }
}
