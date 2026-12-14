import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

final class NativeControlValueTests: XCTestCase {
    func testSliderChangesTypeAtTheWriteBoundaryAndUsesExactReadback() throws {
        for input in ["37.5", "0", "1.25e1", "+0.35", "98.000"] {
            let item = try NativeControlValue.prepare(input, role: "AXSlider", current: 20 as NSNumber,
                                                      minimum: 0, maximum: 100)
            XCTAssertEqual(CFGetTypeID(item.payload), CFNumberGetTypeID())
            XCTAssertTrue(setValueMatches(requested: item.expected, actual: item.payload))
        }
    }

    func testTextNeverInfersTypesOrReadsProtectedValues() throws {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXUnknown"] {
            for input in ["00100", "true", "3e1", "3.50 ", "👀"] {
                let item = try NativeControlValue.prepare(input, role: role, current: nil)
                XCTAssertEqual(CFGetTypeID(item.payload), CFStringGetTypeID())
                XCTAssertEqual(item.payload as? String, input)
            }
        }
    }

    func testInvalidControlValuesAreRejectedBeforeAnyInput() throws {
        for input in ["NaN", "1e309", "-5", "101", " 7 ", "1.2.3", "0.1.1", "1e-9999", "2.00000000000000000001"] {
            XCTAssertThrowsError(try NativeControlValue.prepare(input, role: "AXSlider", current: 30 as NSNumber,
                                                               minimum: 0, maximum: 100)) { error in
                XCTAssertEqual(ToolCallResult.failure(error).deliveryState, .notSent)
            }
        }
        XCTAssertThrowsError(try NativeControlValue.prepare("20", role: "AXSlider", current: nil))
        XCTAssertThrowsError(try NativeControlValue.prepare("30", role: "AXIncrementor", current: 2 as NSNumber,
                                                           minimum: 40, maximum: 20))
    }

    func testAXBooleanAndNumericTogglesUseTheirOwnTypesAndCanonicalReadbacks() throws {
        let on = try NativeControlValue.prepare("true", role: "AXCheckBox", current: 0 as NSNumber)
        XCTAssertEqual(CFGetTypeID(on.payload), CFNumberGetTypeID())
        XCTAssertTrue(setValueMatches(requested: on.expected, actual: 1 as NSNumber))
        let off = try NativeControlValue.prepare("off", role: "AXSwitch", current: kCFBooleanTrue)
        XCTAssertEqual(CFGetTypeID(off.payload), CFBooleanGetTypeID())
        XCTAssertTrue(setValueMatches(requested: off.expected, actual: kCFBooleanFalse))
        XCTAssertThrowsError(try NativeControlValue.prepare("maybe", role: "AXCheckBox", current: 1 as NSNumber))
    }
}
