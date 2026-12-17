import Foundation
import XCTest
@testable import OpenComputerUseKit

/// A fake focused field and a fake clock. Nothing here sleeps for real.
private final class Field {
    var value: String
    var selection: CFRange?
    var time: TimeInterval = 0
    var reads = 0
    var delivers = 0
    var validations = 0

    init(_ value: String = "", selection: CFRange? = nil) {
        self.value = value
        self.selection = selection
    }

    /// `apply` is what the app does with the input. The default replaces the value.
    func write(
        _ text: String, mode: WriteMode = .replace, tolerance: ExactWriteCheck.Tolerance = .exact,
        editable: ExactWriteCheck.Editable = .editable, apply: ((Field, String) -> Void)? = nil,
        read: (() -> String?)? = nil, validate: (() throws -> Void)? = nil
    ) throws -> TextWriteReport {
        try ExactWriteCheck.run(
            mode: mode, text: text, tolerance: tolerance,
            editable: { editable },
            readValue: {
                self.reads += 1
                if let read { return read() }
                return self.value
            },
            readSelection: { self.selection },
            deliver: {
                self.delivers += 1
                if let apply { apply(self, text) } else { self.value = text }
            },
            validate: {
                self.validations += 1
                try validate?()
            },
            now: { self.time },
            sleep: { self.time += $0 })
    }
}

final class ExactWriteCheckTests: XCTestCase {
    private let old = "Zebra-old-4471"
    private let new = "Quartz-new-9912"

    private func failure(_ body: () throws -> TextWriteReport, file: StaticString = #filePath, line: UInt = #line) -> WriteVerificationFailure? {
        do {
            let report = try body()
            XCTFail("expected WriteVerificationFailure, got \(report)", file: file, line: line)
        } catch let error as WriteVerificationFailure {
            return error
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
        return nil
    }

    private func caretAtEnd(_ text: String) -> CFRange { CFRange(location: text.utf16.count, length: 0) }

    func testEmptyFieldReplaceVerifies() throws {
        let field = Field()
        let report = try field.write(new)
        XCTAssertTrue(report.verified)
        XCTAssertTrue(report.delivered)
        XCTAssertEqual(report.relation, .exact)
        XCTAssertFalse(report.normalized)
        XCTAssertEqual(field.delivers, 1)
    }

    func testPrefilledFieldReplacedVerifies() throws {
        let field = Field(old)
        let report = try field.write(new)
        XCTAssertTrue(report.verified)
        XCTAssertEqual(report.prior?.length, old.utf16.count)
        XCTAssertEqual(report.expected, report.observed)
        XCTAssertNotEqual(report.prior, report.observed)
        XCTAssertEqual(field.delivers, 1)
    }

    func testAppendInsteadOfReplaceThrowsWithoutLeakingTextOrRewriting() {
        let field = Field(old)
        guard let error = failure({ try field.write(new, apply: { $0.value += $1 }) }) else { return }
        XCTAssertTrue(error.report.delivered)
        XCTAssertFalse(error.report.verified)
        XCTAssertEqual(error.report.relation, .appended)
        XCTAssertTrue(error.report.keptPriorText)
        XCTAssertEqual(error.report.expected?.length, new.utf16.count)
        XCTAssertEqual(error.report.observed?.length, old.utf16.count + new.utf16.count)
        let shown = [error.errorDescription ?? "", String(describing: error.report.metadata)]
        XCTAssertTrue(shown[0].hasPrefix("verification_failed"))
        for output in shown {
            XCTAssertFalse(output.contains(old))
            XCTAssertFalse(output.contains(new))
        }
        XCTAssertEqual(field.delivers, 1)
    }

    func testPrependedMergedAndIgnoredWritesThrow() {
        let cases: [(TextWriteReport.Relation, (Field, String) -> Void)] = [
            (.prepended, { $0.value = $1 + $0.value }),
            (.merged, { $0.value = "Zebra-" + $1 + "old-4471" }),
            (.unchanged, { _, _ in }),
        ]
        for (relation, apply) in cases {
            let field = Field(old)
            let error = failure({ try field.write(new, apply: apply) })
            XCTAssertEqual(error?.report.relation, relation)
            XCTAssertEqual(error?.report.verified, false)
            XCTAssertEqual(field.delivers, 1)
        }
    }

    func testIntentionalAppendVerifiesAndSaysTextWasKept() throws {
        let field = Field(old, selection: caretAtEnd(old))
        let report = try field.write(new, mode: .insert, apply: { $0.value += $1 })
        XCTAssertTrue(report.verified)
        XCTAssertEqual(report.expected, ValueDigest(old + new))
        XCTAssertTrue(report.addedToExisting)
        let note = try XCTUnwrap(report.addedToExistingNote)
        XCTAssertTrue(note.contains("\(old.utf16.count) characters"))
        XCTAssertFalse(note.contains(old))
        XCTAssertFalse(note.contains(new))
    }

    func testInsertOverWholeSelectionAddsNothing() throws {
        let field = Field(old, selection: CFRange(location: 0, length: old.utf16.count))
        let report = try field.write(new, mode: .insert)
        XCTAssertTrue(report.verified)
        XCTAssertFalse(report.addedToExisting)
        XCTAssertNil(report.addedToExistingNote)
    }

    func testReformattedInsertIsUnverifiedNotAFailure() throws {
        let field = Field("", selection: CFRange(location: 0, length: 0))
        let report = try field.write("0612345678", mode: .insert, apply: { field, _ in field.value = "06 12 34 56 78" })
        XCTAssertTrue(report.delivered)
        XCTAssertFalse(report.verified)
        XCTAssertEqual(field.delivers, 1)
    }

    func testInsertWithUnreadableSelectionIsDeliveredNotVerified() throws {
        let field = Field(old)
        let report = try field.write(new, mode: .insert, apply: { $0.value += $1 })
        XCTAssertTrue(report.delivered)
        XCTAssertFalse(report.verified)
        XCTAssertNil(report.expected)
        XCTAssertEqual(field.delivers, 1)
        XCTAssertEqual(field.time, 0)
    }

    func testReadOnlyAndDisabledFieldsAreRefusedBeforeInput() {
        for state in [ExactWriteCheck.Editable.readOnly, .disabled] {
            let field = Field(old)
            XCTAssertThrowsError(try field.write(new, editable: state)) { error in
                guard let refusal = error as? ComputerUseError, case .notSent = refusal else {
                    return XCTFail("expected notSent, got \(error)")
                }
                XCTAssertEqual(refusal.deliveryState, .notSent)
            }
            XCTAssertEqual(field.delivers, 0)
            XCTAssertEqual(field.value, old)
        }
    }

    func testSecureFieldIsNeverRead() throws {
        let field = Field(old)
        let report = try field.write(new, editable: .secure)
        XCTAssertEqual(field.delivers, 1)
        XCTAssertEqual(field.reads, 0)
        XCTAssertTrue(report.delivered)
        XCTAssertFalse(report.verified)
        XCTAssertEqual(report.relation, .unreadable)
        for key in ["prior", "expected", "observed"] { XCTAssertNil(report.metadata[key]) }
    }

    func testUnknownFocusIsDeliveredNotVerified() throws {
        let field = Field(old)
        let report = try field.write(new, editable: .unknown)
        XCTAssertEqual(field.delivers, 1)
        XCTAssertEqual(field.reads, 0)
        XCTAssertTrue(report.delivered)
        XCTAssertFalse(report.verified)
        XCTAssertEqual(report.relation, .unreadable)
    }

    func testLateUpdateVerifiesWithoutRewriting() throws {
        let field = Field(old)
        let report = try field.write(new, apply: { _, _ in }, read: { field.time >= 0.29 ? self.new : self.old })
        XCTAssertTrue(report.verified)
        XCTAssertEqual(field.delivers, 1)
        XCTAssertGreaterThanOrEqual(field.time, 0.29)
        XCTAssertLessThanOrEqual(field.time, 0.6)
    }

    func testWaitsAreBounded() throws {
        let replaced = Field(old)
        XCTAssertNotNil(failure({ try replaced.write(new, apply: { _, _ in }) }))
        XCTAssertLessThanOrEqual(replaced.time, 0.6 + 1e-9)
        XCTAssertEqual(replaced.delivers, 1)

        let inserted = Field(old, selection: caretAtEnd(old))
        let report = try inserted.write(new, mode: .insert, apply: { _, _ in })
        XCTAssertFalse(report.verified)
        XCTAssertEqual(report.relation, .unchanged)
        XCTAssertLessThanOrEqual(inserted.time, 0.2 + 1e-9)
        XCTAssertEqual(inserted.delivers, 1)
    }

    func testValidateRunsOnEveryPollAndItsErrorPropagates() throws {
        let polled = Field(old, selection: caretAtEnd(old))
        _ = try polled.write(new, mode: .insert, apply: { _, _ in })
        XCTAssertGreaterThan(polled.validations, 1)
        // One read happens before delivery, without a validate.
        XCTAssertEqual(polled.validations, polled.reads - 1)

        let revoked = Field(old)
        XCTAssertThrowsError(try revoked.write(new, apply: { _, _ in }, validate: {
            if revoked.validations == 3 { throw ComputerUseError.message("revoked") }
        })) { error in
            XCTAssertEqual((error as? ComputerUseError)?.errorDescription, "revoked")
        }
        XCTAssertEqual(revoked.validations, 3)
        XCTAssertEqual(revoked.delivers, 1)
    }

    func testOuterWhitespaceToleranceIsOptInAndNeverHidesKeptText() throws {
        let newline: (Field, String) -> Void = { $0.value = $1 + "\n" }
        let tolerant = try Field().write(new, tolerance: .outerWhitespace, apply: newline)
        XCTAssertTrue(tolerant.verified)
        XCTAssertTrue(tolerant.normalized)
        XCTAssertEqual(tolerant.metadata["normalized"] as? Bool, true)

        XCTAssertNotNil(failure({ try Field().write(new, apply: newline) }))

        for suffix in ["", "\n"] {
            let field = Field(old)
            let error = failure({ try field.write(new, tolerance: .outerWhitespace, apply: { $0.value += $1 + suffix }) })
            XCTAssertEqual(error?.report.keptPriorText, true)
            XCTAssertEqual(error?.report.verified, false)
        }
    }

    func testValueDigestIsStableKeyedAndCarriesNoText() {
        XCTAssertEqual(ValueDigest(old), ValueDigest(old))
        XCTAssertNotEqual(ValueDigest(old).hash, ValueDigest(new).hash)
        XCTAssertEqual(ValueDigest("😀").length, 2)
        XCTAssertEqual(ValueDigest("e\u{301}").length, 2)
        XCTAssertEqual(ValueDigest("é").length, 1)
        let digest = ValueDigest(old)
        XCTAssertEqual(digest.hash.count, 12)
        XCTAssertTrue(digest.hash.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertEqual(Set(digest.metadata.keys), ["length", "hash"])
        XCTAssertEqual(digest.metadata["length"] as? Int, old.utf16.count)
        XCTAssertEqual(digest.metadata["hash"] as? String, digest.hash)
    }

    func testRelationCases() {
        func relation(_ observed: String?, text: String = "new") -> TextWriteReport.Relation {
            ExactWriteCheck.relation(expected: "new", observed: observed, before: "old", text: text)
        }
        XCTAssertEqual(relation(nil), .unreadable)
        XCTAssertEqual(relation("new"), .exact)
        XCTAssertEqual(relation("old"), .unchanged)
        XCTAssertEqual(relation("oldnew"), .appended)
        XCTAssertEqual(relation("newold"), .prepended)
        XCTAssertEqual(relation("olnewd"), .merged)
        XCTAssertEqual(relation("ne"), .different)
        XCTAssertEqual(relation("something else"), .different)
        XCTAssertEqual(relation("left over", text: ""), .different)
    }

    func testExpectedValueCases() {
        func expected(_ mode: WriteMode, _ before: String?, _ location: Int?, length: Int = 0) -> String? {
            ExactWriteCheck.expectedValue(
                mode: mode, before: before, selection: location.map { CFRange(location: $0, length: length) }, text: "X")
        }
        XCTAssertEqual(expected(.replace, nil, nil), "X")
        XCTAssertEqual(expected(.insert, "abcd", 1, length: 2), "aXd")
        XCTAssertEqual(expected(.insert, "abcd", 4), "abcdX")
        XCTAssertNil(expected(.insert, nil, 0))
        XCTAssertNil(expected(.insert, "abcd", nil))
        XCTAssertNil(expected(.insert, "abcd", 5))
        XCTAssertNil(expected(.insert, "a😀b", 2))
        XCTAssertNil(expected(.insert, "a😀b", 1, length: 1))
    }

    func testVerificationFailureReachesTheToolResult() throws {
        let field = Field(old)
        let error = try XCTUnwrap(failure({ try field.write(new, apply: { $0.value += $1 }) }))
        let result = ToolCallResult.failure(error)
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.deliveryState, .acknowledged)
        XCTAssertEqual(result.failureCode, .verificationFailed)
        let meta = try XCTUnwrap(result.asDictionary["_meta"] as? [String: Any])
        XCTAssertEqual(meta["godspeed/error_code"] as? String, "verification_failed")
        XCTAssertEqual(meta["godspeed/delivery_state"] as? String, "acknowledged")
        let write = try XCTUnwrap(meta["godspeed/write"] as? [String: Any])
        XCTAssertEqual(write["delivered"] as? Bool, true)
        XCTAssertEqual(write["verified"] as? Bool, false)
    }

    func testReportingUpgradesOnlyVerifiedWrites() throws {
        let verified = ToolCallResult.text("ok").reporting(try Field().write(new))
        XCTAssertEqual(verified.deliveryState, .verified)
        let meta = try XCTUnwrap(verified.asDictionary["_meta"] as? [String: Any])
        XCTAssertNotNil(meta["godspeed/write"])

        let unverified = try Field().write(new, editable: .unknown)
        XCTAssertEqual(ToolCallResult.text("ok").reporting(unverified).deliveryState, .acknowledged)
        let unknown = ToolCallResult.text("ok", deliveryState: .outcomeUnknown).reporting(unverified)
        XCTAssertEqual(unknown.deliveryState, .outcomeUnknown)
    }
}
