import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

/// Property-based invariants and historical-bug regression tests enforcing Godspeed's
/// architectural guarantees (token monotonicity, index integrity, AX IPC skipping,
/// lazy-web probe caching, secure-field protection, and background AX eligibility).
final class GodspeedArchitectureInvariantsTests: XCTestCase {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
        mutating func int(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(next() % span)
        }
    }

    private func syntheticElectronTree(seed: UInt64) -> (text: String, focusedIndex: String, indexRoles: [String: String]) {
        var rng = SplitMix64(state: seed)
        var lines = [
            "App=com.test.electron (pid 900)",
            "Window: \"Workspace \(seed)\", App: ElectronTest.",
            "Window ID: \(1000 + Int(seed % 500))",
            "[w=settable]",
            "0 standard window Workspace \(seed)",
        ]
        var indexRoles: [String: String] = ["0": "standard"]
        var nextIdx = 1

        // Deep transparent Electron wrapper chain
        let wrapperDepth = rng.int(in: 2...6)
        for d in 1...wrapperDepth {
            let tabs = String(repeating: "\t", count: d)
            lines.append("\(tabs)\(nextIdx) group")
            indexRoles[String(nextIdx)] = "group"
            nextIdx += 1
        }
        let baseTabs = String(repeating: "\t", count: wrapperDepth + 1)

        // Repeated list of rows/links (simulating sidebar or feed)
        let rowCount = rng.int(in: 12...45)
        for i in 0..<rowCount {
            let idx = String(nextIdx)
            let desc = String(repeating: "details ", count: rng.int(in: 3...18))
            lines.append("\(baseTabs)\(idx) link Thread \(i) Description: \(desc)")
            indexRoles[idx] = "link"
            nextIdx += 1
            if i % 3 == 0 {
                let textIdx = String(nextIdx)
                lines.append("\(baseTabs)\t\(textIdx) text Duplicate status")
                indexRoles[textIdx] = "text"
                nextIdx += 1
                let dupIdx = String(nextIdx)
                lines.append("\(baseTabs)\t\(dupIdx) text Duplicate status")
                indexRoles[dupIdx] = "text"
                nextIdx += 1
            }
        }

        // Focused text field that MUST survive compaction
        let focusedIdx = String(nextIdx)
        lines.append("\(baseTabs)\(focusedIdx) text field (focused, w:str) Message = hello")
        indexRoles[focusedIdx] = "text"
        nextIdx += 1

        // Offscreen decorative noise
        let offIdx = String(nextIdx)
        lines.append("\(baseTabs)\(offIdx) image (offscreen)")
        indexRoles[offIdx] = "image"

        return (lines.joined(separator: "\n"), focusedIdx, indexRoles)
    }

    /// Property-based check across 50 randomized synthetic Electron AX trees:
    /// 1. `leanCompactObservation` never inflates past the raw tree or standard condensation.
    /// 2. Every kept element index preserves its exact original role (zero index corruption).
    /// 3. The focused control always survives compaction.
    /// 4. `AXStateDiff` is strictly idempotent (`sameContent(x, x) == true`, `diff(x, x) == noChangesMessage`).
    func testPropertyBasedCompactionAndDiffInvariantsAcrossFiftyElectronTrees() {
        for seed in UInt64(1)...UInt64(50) {
            let sample = syntheticElectronTree(seed: seed)
            let standard = AXTreeCondenser.condense(sample.text)
            let compact = AXTreeCondenser.leanCompactObservation(sample.text, preserving: [sample.focusedIndex])

            XCTAssertLessThanOrEqual(compact.utf8.count, sample.text.utf8.count,
                                     "Seed \(seed): compact output must never exceed raw input")
            XCTAssertLessThanOrEqual(compact.utf8.count, standard.utf8.count + 160,
                                     "Seed \(seed): compact output must never bloat past standard condense")
            XCTAssertTrue(compact.contains("\(sample.focusedIndex) text field (focused"),
                          "Seed \(seed): focused control must survive compact observation")

            // Verify every numbered tree line in `compact` kept its exact original role token.
            for line in compact.split(separator: "\n") {
                let trimmed = line.drop(while: { $0 == "\t" || $0 == " " })
                let parts = trimmed.split(separator: " ", maxSplits: 2)
                guard parts.count >= 2, parts[0].allSatisfy(\.isNumber) else { continue }
                let idx = String(parts[0])
                let role = String(parts[1])
                XCTAssertEqual(sample.indexRoles[idx], role,
                               "Seed \(seed): index \(idx) role mismatch (got \(role))")
            }

            // Diff idempotence invariant
            XCTAssertTrue(AXStateDiff.sameContent(previous: compact, current: compact))
            XCTAssertEqual(AXStateDiff.diff(previous: compact, current: compact), AXStateDiff.noChangesMessage)
        }
    }

    func testStructuralRolesSkipRedundantAXValueReadsWhilePreservingValueBearingRoles() {
        for skipped in [kAXWindowRole as String, kAXScrollAreaRole as String, "AXWebArea", kAXListRole as String,
                        kAXTableRole as String, kAXImageRole as String, "AXLink", "AXHeading", "AXSeparator"] {
            XCTAssertFalse(AXRoleIPCPolicy.shouldReadAXValue(role: skipped, subrole: nil),
                           "Structural role \(skipped) should skip redundant AXValue IPC")
        }
        XCTAssertFalse(AXRoleIPCPolicy.shouldReadAXValue(role: kAXButtonRole as String, subrole: nil))
        XCTAssertTrue(AXRoleIPCPolicy.shouldReadAXValue(role: kAXButtonRole as String, subrole: "AXToggle"))
        XCTAssertTrue(AXRoleIPCPolicy.shouldReadAXValue(role: kAXButtonRole as String, subrole: "AXSwitch"))
        XCTAssertTrue(AXRoleIPCPolicy.shouldReadAXValue(role: kAXGroupRole as String, subrole: nil, insideWebArea: true))
        XCTAssertTrue(AXRoleIPCPolicy.shouldReadAXValue(role: kAXGroupRole as String, subrole: nil, insideWebArea: false))
        XCTAssertEqual(childTraversalAttributes(role: kAXGroupRole as String, hasRows: false, hasVisibleChildren: false),
                       [kAXChildrenAttribute])
        XCTAssertEqual(childTraversalAttributes(role: kAXScrollAreaRole as String, hasRows: false, hasVisibleChildren: false),
                       [kAXChildrenAttribute, "AXContents"])
        XCTAssertFalse(AXRoleIPCPolicy.shouldReadActions(role: kAXStaticTextRole as String, insideWebArea: false))
        XCTAssertTrue(AXRoleIPCPolicy.shouldReadActions(role: kAXStaticTextRole as String, insideWebArea: true))
        for kept in [kAXStaticTextRole as String, kAXTextFieldRole as String, kAXTextAreaRole as String,
                     kAXCheckBoxRole as String, kAXSliderRole as String, kAXPopUpButtonRole as String,
                     kAXGroupRole as String, kAXUnknownRole as String] {
            XCTAssertTrue(AXRoleIPCPolicy.shouldReadAXValue(role: kept, subrole: nil),
                          "Value-bearing role \(kept) must continue reading AXValue")
        }
    }

    func testLazyWebAreaProbeCachePreventsRepeatedStallsAndExpiresCleanly() {
        LazyWebAreaProbeCache.resetForTesting()
        defer { LazyWebAreaProbeCache.resetForTesting() }

        XCTAssertFalse(LazyWebAreaProbeCache.recentlyMissed(pid: 777, windowID: 42, now: 100))
        LazyWebAreaProbeCache.record(pid: 777, windowID: 42, foundWebArea: false, now: 100)
        XCTAssertTrue(LazyWebAreaProbeCache.recentlyMissed(pid: 777, windowID: 42, now: 110))
        XCTAssertFalse(LazyWebAreaProbeCache.recentlyMissed(pid: 777, windowID: 99, now: 110))
        XCTAssertFalse(LazyWebAreaProbeCache.recentlyMissed(pid: 777, windowID: 42, now: 131))

        // Positive web area discovery clears any cached miss immediately.
        LazyWebAreaProbeCache.record(pid: 777, windowID: 42, foundWebArea: false, now: 200)
        XCTAssertTrue(LazyWebAreaProbeCache.recentlyMissed(pid: 777, windowID: 42, now: 205))
        LazyWebAreaProbeCache.record(pid: 777, windowID: 42, foundWebArea: true, now: 206)
        XCTAssertFalse(LazyWebAreaProbeCache.recentlyMissed(pid: 777, windowID: 42, now: 207))
    }

    func testSecureTextFieldNeverPermitsValueRead() {
        XCTAssertFalse(AXSnapshotReadCache.permitsTextRead(subroleError: .success, subrole: kAXSecureTextFieldSubrole as CFString))
        XCTAssertFalse(AXSnapshotReadCache.permitsTextRead(subroleError: .cannotComplete, subrole: nil))
        XCTAssertTrue(AXSnapshotReadCache.permitsTextRead(subroleError: .attributeUnsupported, subrole: nil))
        XCTAssertTrue(AXSnapshotReadCache.permitsTextRead(subroleError: .success, subrole: "AXStandardTextField" as CFString))
    }

    func testSharedWorkspaceAllowsPureAXSecondaryActionAndScrollIntoViewWhileActive() {
        XCTAssertTrue(SharedWorkspace.accessibilityOnlyEligible(
            tool: "perform_secondary_action",
            arguments: ["app": "Notes", "element_index": "4", "action": "AXShowMenu"]
        ))
        XCTAssertTrue(SharedWorkspace.accessibilityOnlyEligible(
            tool: "scroll_into_view",
            arguments: ["app": "Notes", "label": "Footer"]
        ))
        XCTAssertFalse(SharedWorkspace.accessibilityOnlyEligible(
            tool: "click",
            arguments: ["app": "Notes", "x": 100, "y": 200]
        ))
        XCTAssertFalse(SharedWorkspace.accessibilityOnlyEligible(
            tool: "press_key",
            arguments: ["app": "Notes", "key": "Return"]
        ))
    }

    func testHandoffExplicitClickLabelSupportsNaturalVerbsAndCompoundForms() {
        XCTAssertEqual(HandoffTool.explicitClickLabel("click Save"), "Save")
        XCTAssertEqual(HandoffTool.explicitClickLabel("press Create folder"), "Create folder")
        XCTAssertEqual(HandoffTool.explicitClickLabel("select target-file.txt"), "target-file.txt")
        XCTAssertEqual(HandoffTool.explicitClickLabel("Enter Folder name and click Create folder"), "Create folder")
        XCTAssertEqual(HandoffTool.explicitClickLabel("Fill Name then press \"Apply\""), "Apply")
        XCTAssertNil(HandoffTool.explicitClickLabel("look around the settings window"))
    }
}
