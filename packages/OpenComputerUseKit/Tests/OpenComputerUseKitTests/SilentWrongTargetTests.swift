import XCTest
@testable import OpenComputerUseKit

/// Calls that used to report `ok` after acting on something other than what the caller named.
final class SilentWrongTargetTests: XCTestCase {
    func testAStepWithLabelAndTextButNoToolIsNotGuessedToBeAClick() {
        for target in [["label": "Note"], ["element_index": "4"]] {
            var step: [String: Any] = target
            step["text"] = "New note"
            XCTAssertThrowsError(try BatchTool.parseSteps([step], defaultApp: "Notes")) { error in
                XCTAssertTrue("\(error)".contains("set_value"), "\(error)")
            }
        }
    }

    func testTheOtherShorthandStepsStillWork() throws {
        let steps = try BatchTool.parseSteps([
            ["label": "Send"], ["text": "hi"], ["label": "Note", "value": "x"], ["tool": "click", "label": "Save", "text": "Save"],
        ], defaultApp: "Notes")
        XCTAssertEqual(steps.map(\.tool), ["click", "type_text", "set_value", "click"])
    }

    func testTypeTextRefusesATargetItCannotUse() throws {
        for key in ["label", "labels", "element_index"] {
            let problem = ArgumentNormalizer.problem(tool: "type_text", arguments: ["app": "Notes", "text": "hi", key: "4"])
            XCTAssertTrue(try XCTUnwrap(problem, key).contains("set_value"), key)
        }
        XCTAssertNil(ArgumentNormalizer.problem(tool: "type_text", arguments: ["app": "Notes", "text": "hi", "label": ""]))
        XCTAssertNil(ArgumentNormalizer.problem(tool: "type_text", arguments: ["app": "Notes", "text": "hi", "window_id": 4]))
    }

    func testAnAppIsFoundWithoutItsReleaseChannel() {
        func candidate(_ name: String, regular: Bool = true) -> AppDiscovery.ResolutionCandidate {
            .init(name: name, executableName: nil, isRegularApp: regular)
        }
        let beta = candidate("T3 Code (Beta)")
        XCTAssertEqual(AppDiscovery.bestResolutionIndex(of: [candidate("Finder"), beta], matching: "t3 code"), 1)
        // The plain name wins, two channels are ambiguous, and helpers or other suffixes never match.
        XCTAssertEqual(AppDiscovery.bestResolutionIndex(of: [beta, candidate("T3 Code")], matching: "T3 Code"), 1)
        XCTAssertNil(AppDiscovery.bestResolutionIndex(of: [beta, candidate("T3 Code (Nightly)")], matching: "T3 Code"))
        XCTAssertNil(AppDiscovery.bestResolutionIndex(of: [candidate("T3 Code (Beta)", regular: false)], matching: "T3 Code"))
        XCTAssertNil(AppDiscovery.bestResolutionIndex(of: [candidate("Discord Helper (GPU)")], matching: "Discord Helper"))
    }
}
