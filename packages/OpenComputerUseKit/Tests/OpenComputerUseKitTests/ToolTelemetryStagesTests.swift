import Foundation
import XCTest
@testable import OpenComputerUseKit

/// Per-stage milliseconds, the timeout origin and how both reach the reply.
final class ToolTelemetryStagesTests: XCTestCase {
    private final class Clock { var now: TimeInterval = 0 }
    private struct Boom: Error {}

    private func make() -> (ToolTelemetry, Clock) {
        let clock = Clock()
        return (ToolTelemetry(clock: { clock.now }), clock)
    }

    /// `recordHelper` measures wall time against system uptime, not the injected clock.
    private func ago(_ seconds: TimeInterval) -> TimeInterval { ProcessInfo.processInfo.systemUptime - seconds }

    func testMeasureSumsElapsedAndRecordsOnThrow() throws {
        let (telemetry, clock) = make()
        try ToolTelemetry.$current.withValue(telemetry) {
            XCTAssertEqual(ToolTelemetry.measure(.settle) { clock.now += 0.25; return 7 }, 7)
            ToolTelemetry.measure(.settle) { clock.now += 0.5 }
            ToolTelemetry.measure(.verify) { clock.now += 0.125 }
            XCTAssertThrowsError(try ToolTelemetry.measure(.verify) { () throws -> Void in
                clock.now += 0.25
                throw Boom()
            }) { XCTAssertTrue($0 is Boom) }
        }
        XCTAssertEqual(telemetry.snapshot()["settle_ms"] ?? -1, 750, accuracy: 0.001)
        XCTAssertEqual(telemetry.snapshot()["verify_ms"] ?? -1, 375, accuracy: 0.001)
    }

    func testMeasureWithoutTelemetryOnlyRunsTheBody() {
        let (telemetry, clock) = make()
        XCTAssertEqual(ToolTelemetry.measure(.settle) { clock.now += 1; return 3 }, 3)
        XCTAssertThrowsError(try ToolTelemetry.measure(.verify) { () throws -> Void in throw Boom() })
        XCTAssertTrue(telemetry.snapshot().isEmpty)
    }

    func testStagesOmitWhatDidNotHappenAndRoundToOneDecimal() {
        let (telemetry, _) = make()
        XCTAssertTrue(telemetry.stages(admissionMs: nil).isEmpty)
        XCTAssertEqual(telemetry.stages(admissionMs: 12.34), ["queue_ms": 12.3])
        for invalid in [-1, Double.nan, Double.infinity] {
            XCTAssertTrue(telemetry.stages(admissionMs: invalid).isEmpty, "\(invalid)")
            telemetry.add("settle_ms", invalid)
        }
        XCTAssertTrue(telemetry.stages(admissionMs: nil).isEmpty)
        telemetry.add("settle_ms", 1.26)
        telemetry.add("verify_ms", 0)
        XCTAssertEqual(telemetry.stages(admissionMs: nil), ["settle_ms": 1.3, "verify_ms": 0])
    }

    func testModelLoadAndInferenceSplitHelperWallTime() {
        let (loaded, _) = make()
        loaded.recordHelper("choose", startedAt: ago(2), image: false, reply: ["load_ms": 500])
        let stages = loaded.stages(admissionMs: nil)
        XCTAssertEqual(stages["model_load_ms"], 500)
        // Wall time is real, so allow for a slow machine between the two uptime reads.
        XCTAssertEqual(stages["infer_ms"] ?? -1, 1_500, accuracy: 250)

        let (warm, _) = make()
        warm.recordHelper("choose", startedAt: ago(1), image: false, reply: [:])
        XCTAssertNil(warm.stages(admissionMs: nil)["model_load_ms"])
        XCTAssertNotNil(warm.stages(admissionMs: nil)["infer_ms"])

        let (clamped, _) = make()
        clamped.recordHelper("choose", startedAt: ago(1), image: false, reply: ["load_ms": 60_000])
        let limited = clamped.stages(admissionMs: nil)
        XCTAssertEqual(limited["infer_ms"], 0)
        XCTAssertEqual(limited["model_load_ms"] ?? -1, 1_000, accuracy: 250)
    }

    func testFirstTimeoutOriginWins() {
        let (telemetry, _) = make()
        XCTAssertNil(telemetry.timeoutOrigin)
        telemetry.noteTimeout(.settle)
        telemetry.noteTimeout(.host)
        telemetry.recordHelper("choose", startedAt: ago(0), image: false, reply: nil)
        XCTAssertEqual(telemetry.timeoutOrigin, .settle)
    }

    func testSilentHelperNotesModelUnlessCancelled() {
        let (silent, _) = make()
        silent.recordHelper("choose", startedAt: ago(0), image: false, reply: nil)
        XCTAssertEqual(silent.timeoutOrigin, .model)

        let (cancelled, _) = make()
        let cancellation = RequestCancellation()
        cancellation.cancel()
        RequestCancellation.$current.withValue(cancellation) {
            cancelled.recordHelper("choose", startedAt: ago(0), image: false, reply: nil)
        }
        XCTAssertNil(cancelled.timeoutOrigin)
        XCTAssertEqual(cancelled.snapshot()["helper_no_response"], 1)
    }

    func testReplyCarriesStagesAndLabelsOnlyWhenPresent() throws {
        let (bare, _) = make()
        let plain = try XCTUnwrap(bare.reply(.text("ok"), startedAt: Date())["_meta"] as? [String: Any])
        XCTAssertNotNil(plain["godspeed/telemetry"])
        XCTAssertNil(plain["godspeed/stages"])
        XCTAssertNil(plain["godspeed/timeout_origin"])
        XCTAssertNil(plain["godspeed/handoff_category"])

        let (full, _) = make()
        full.add("settle_ms", 5)
        full.noteTimeout(.action)
        full.noteHandoff(.helperBusy)
        let meta = try XCTUnwrap(full.reply(.text("ok"), startedAt: Date(), admissionMs: 2)["_meta"] as? [String: Any])
        XCTAssertNotNil(meta["godspeed/telemetry"])
        XCTAssertEqual(meta["godspeed/stages"] as? [String: Double], ["queue_ms": 2, "settle_ms": 5])
        XCTAssertEqual(meta["godspeed/timeout_origin"] as? String, "action")
        XCTAssertEqual(meta["godspeed/handoff_category"] as? String, "helper_busy")
    }

    func testSummaryMatchesStagesAndLabels() {
        let (telemetry, _) = make()
        let empty = telemetry.summary(admissionMs: nil)
        XCTAssertTrue(empty.stages.isEmpty)
        XCTAssertNil(empty.timeoutOrigin)
        XCTAssertNil(empty.handoffCategory)
        telemetry.add("verify_ms", 4)
        telemetry.noteTimeout(.queue)
        telemetry.noteHandoff(.alreadySatisfied)
        let summary = telemetry.summary(admissionMs: 3)
        XCTAssertEqual(summary.stages, telemetry.stages(admissionMs: 3))
        XCTAssertEqual(summary.stages, ["queue_ms": 3, "verify_ms": 4])
        XCTAssertEqual(summary.timeoutOrigin, "queue")
        XCTAssertEqual(summary.handoffCategory, "already_satisfied")
    }
}
