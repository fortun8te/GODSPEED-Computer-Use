import Foundation
import XCTest
@testable import OpenComputerUseKit

final class LinkedFieldTests: XCTestCase {
    func testOnlyUnnamedFieldsCanUseAnExactLinkedLabel() {
        XCTAssertTrue(LinkedFieldCheck.matches(requested: "Reference", linked: "Reference", title: nil, description: ""))
        for label in ["Other reference", "Reference\nOther field", "Password", "Send"] {
            XCTAssertFalse(LinkedFieldCheck.matches(requested: "Reference", linked: label, title: nil, description: nil))
        }
        XCTAssertFalse(LinkedFieldCheck.matches(requested: "Password", linked: "Password", title: nil, description: nil))
        XCTAssertFalse(LinkedFieldCheck.matches(requested: "Reference", linked: "Reference", title: "Account", description: nil))
        XCTAssertFalse(LinkedFieldCheck.matches(requested: "Reference", linked: "Reference", title: nil, description: "Account"))
    }

    func testLinkedFieldRequiresOneExactAssignmentAndIndependentReadback() throws {
        func assignment(_ goal: String, _ check: [String: String], _ values: [String: String] = ["Reference": "ABC"])
            throws -> (label: String, current: String, desired: String)? {
            let request = try HandoffTool.parse(["app": "Example", "goal": goal,
                "values": values, "done_when": check, "inference": "rules"])
            return HandoffTool.linkedFieldAssignment(request)
        }
        let check = ["field": "Reference", "equals": "ABC"]
        let exact = try assignment("Fill Reference", check)
        XCTAssertEqual(exact?.label, "Reference")
        XCTAssertEqual(exact?.current, "")
        XCTAssertEqual(exact?.desired, "ABC")
        XCTAssertNil(try assignment("Don't fill Reference", check))
        XCTAssertNil(try assignment("Fill other", check))
        XCTAssertNil(try assignment("Fill Reference if ready", check))
        XCTAssertNotNil(try assignment("Vul Reference", check))
        XCTAssertNil(try assignment("Fill Reference then click Save", check))
        XCTAssertNil(try assignment("Fill Reference", check, ["Reference": "ABC", "Name": "Example"]))
        XCTAssertNil(try assignment("Fill Reference", ["field": "Reference", "equals": "AB"]))
        XCTAssertNil(try assignment("Fill Reference", ["field": "Name", "equals": "ABC"]))
        XCTAssertNil(try assignment("Fill Reference", ["text": "ABC"]))
    }

    func testSyntheticFormTransferAndRefusals() throws {
        enum Change: CaseIterable, Hashable { case none, duplicate, staleField, staleLabel, changedValue, partialWrite }
        struct Binding: Equatable { let field: Int; let label: Int }
        let binding = Binding(field: 1, label: 10)
        var samples = [Change: [Double]]()
        for _ in 0..<5 {
            for change in Change.allCases {
                let start = ProcessInfo.processInfo.systemUptime
                for task in 0..<20 {
                    let desired = "SYN-\(task)"
                    let request = try HandoffTool.parse(["app": "Synthetic", "goal": "Fill Reference", "inference": "rules",
                        "values": ["Reference": desired], "done_when": ["field": "Reference", "equals": desired]])
                    let assignment = try XCTUnwrap(HandoffTool.linkedFieldAssignment(request))
                    var fields = [1: "", 2: "unchanged"]
                    let scan = try boundedTargetedWalk(root: 0, maxNodes: 10, limit: 2, expired: { false }, inspect: { id in
                        let label = id == 1 || (id == 2 && change == .duplicate) ? "Reference" : "Notes"
                        return (id > 0 && LinkedFieldCheck.matches(requested: assignment.label, linked: label, title: nil, description: nil), id == 0)
                    }, children: { _, _ in ([1, 2], false) })
                    let fresh = scan.truncated || scan.matches != [binding.field] ? nil : Binding(
                        field: change == .staleField ? 2 : 1, label: change == .staleLabel ? 11 : 10)
                    if change == .changedValue { fields[1] = "changed by its owner" }
                    var writes = 0
                    var verified = false
                    if LinkedFieldCheck.confirms(binding, observed: fresh, value: assignment.current,
                                                 readValue: { fields[binding.field] }) {
                        writes += 1
                        fields[binding.field] = change == .partialWrite ? "prefix " + assignment.desired : assignment.desired
                        var now = 0.0
                        do {
                            try verifySetValueReadBack(requested: assignment.desired, elementIndex: "1",
                                read: { fields[binding.field].map { $0 as CFString } }, validate: {},
                                now: { now }, sleep: { now += $0 })
                            verified = LinkedFieldCheck.confirms(binding, observed: fresh, value: assignment.desired,
                                                                 readValue: { fields[binding.field] })
                        } catch { XCTAssertEqual(change, .partialWrite) }
                    }
                    XCTAssertEqual(writes, change == .none || change == .partialWrite ? 1 : 0)
                    XCTAssertEqual(verified, change == .none)
                    XCTAssertEqual(fields[2], "unchanged")
                    if change == .none { XCTAssertEqual(fields[1], desired) }
                }
                samples[change, default: []].append((ProcessInfo.processInfo.systemUptime - start) * 1_000 / 20)
            }
        }
        if ProcessInfo.processInfo.environment["GODSPEED_LINKED_FIELD_TIMING"] == "1" {
            for change in Change.allCases {
                let times = try XCTUnwrap(samples[change]).sorted()
                print("Linked field fixture \(change), milliseconds per case in each 20-case sample: \(times)")
            }
        }
    }
}
