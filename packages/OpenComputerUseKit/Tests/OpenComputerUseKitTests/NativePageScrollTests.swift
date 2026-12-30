import ApplicationServices
import XCTest
@testable import OpenComputerUseKit

final class NativePageScrollTests: XCTestCase {
    func testOneFractionalWriteSettlesAtExactTargetOrStops() throws {
        for mode in ["settled", "failed", "wrong", "unreadable", "lost"] {
            var t = 0.0, writes = 0
            let page = NativePageScroll(direction: "down")
            let attempt = {
                try page.performFraction(0.2, position: {
                    if mode == "unreadable" || (mode == "lost" && writes > 0) { return nil }
                    return writes == 0 ? 0.1 : mode == "settled" ? 0.3 : 0.15
                }, place: { value in
                    writes += 1
                    XCTAssertEqual(value, 0.3, accuracy: 0.0001)
                    return mode == "failed" ? .cannotComplete : .success
                }, now: { t }, pause: { t += $0 })
            }
            if mode == "settled" { try attempt() }
            else { XCTAssertThrowsError(try attempt()) }
            XCTAssertEqual(writes, mode == "unreadable" ? 0 : 1)
        }
    }

    func testScrollsByPageOnlyAfterTheLastMotionSettled() throws {
        for direction in ["up", "down", "left", "right"] {
            var time = 0.0, sends = 0, times = [TimeInterval]()
            let page = NativePageScroll(direction: direction)
            let sign: Double = ["up", "left"].contains(direction) ? -1 : 1
            XCTAssertEqual(page.subrole, sign == 1 ? "AXIncrementPage" : "AXDecrementPage")
            try page.perform(count: 2, position: {
                guard let last = times.last else { return 0.5 }
                return 0.5 + sign * (Double(sends - 1) * 0.1 + min(0.1, time - last))
            }, press: {
                times.append(time)
                sends += 1
                return .success
            }, now: { time }, pause: { time += $0 })
            XCTAssertEqual(sends, 2)
            if times.count == 2 { XCTAssertGreaterThanOrEqual(times[1] - times[0], 0.1) }
        }
    }

    func testMissingWrongWayOrUnconfirmedMovementNeverIssuesAnotherPress() {
        for next: Double? in [0.2, 0.1, nil] {
            var time = 0.0, presses = 0
            XCTAssertThrowsError(try NativePageScroll(direction: "down").perform(count: 3, position: {
                presses == 0 ? 0.2 : next
            }, press: { presses += 1; return .success }, now: { time }, pause: { time += $0 })) { error in
                XCTAssertEqual(ToolCallResult.delivery(of: error), .acknowledged)
            }
            XCTAssertEqual(presses, 1)
        }
    }

    func testUnreadableAndBoundaryPositionsDoNotSend() {
        for initial: Double? in [1, nil, .nan, -1, 1.01] {
            XCTAssertThrowsError(try NativePageScroll(direction: "down").perform(count: 1, position: {
                initial
            }, press: { XCTFail("No input expected"); return .success })) {
                XCTAssertEqual(ToolCallResult.delivery(of: $0), .notSent)
            }
        }
    }

    func testAppKitCanPostAPageChangeEvenWhenItsActionReturnsUnsupported() throws {
        var time = 0.0, sends = 0
        try NativePageScroll(direction: "down").perform(count: 1, position: {
            time < 0.07 ? 0 : 0.1342
        }, press: {
            sends += 1
            return .actionUnsupported
        }, now: { time }, pause: { time += $0 })
        XCTAssertEqual(sends, 1)
        XCTAssertLessThan(time, 0.55)
    }

    func testARefusedPageButtonFallsBackToOneAbsolutePlace() throws {
        for direction in ["down", "up"] {
            var time = 0.0, presses = 0, places = [Double]()
            try NativePageScroll(direction: direction).perform(count: 1, position: { places.last ?? 0.5 }, press: {
                presses += 1
                return .attributeUnsupported
            }, place: { places.append($0); return .success }, pageFraction: { 0.2 },
               now: { time }, pause: { time += $0 })
            XCTAssertEqual(presses, 1)
            XCTAssertEqual(places, [direction == "down" ? 0.7 : 0.3])
            XCTAssertLessThan(time, 0.25)
        }
    }

    func testOnlyARefusalThatMovedNothingMayPlaceTheBar() {
        for response: AXError in [.success, .cannotComplete, .failure] {
            var time = 0.0
            XCTAssertThrowsError(try NativePageScroll(direction: "down").perform(count: 1, position: { 0.5 },
                press: { response }, place: { _ in XCTFail("\(response.rawValue) may still act"); return .success },
                pageFraction: { 0.2 }, now: { time }, pause: { time += $0 }))
        }
        var time = 0.0
        XCTAssertNoThrow(try NativePageScroll(direction: "down").perform(count: 1, position: { time < 0.07 ? 0 : 0.13 },
            press: { .actionUnsupported }, place: { _ in XCTFail("The press did move it"); return .success },
            pageFraction: { 0.2 }, now: { time }, pause: { time += $0 }))
    }

    func testAPageKeepsATenthInSightAndNeverPassesTheEnd() throws {
        XCTAssertEqual(try XCTUnwrap(NativePageScroll.pageFraction(visible: 100, content: 1000)), 0.1, accuracy: 0.0001)
        XCTAssertEqual(NativePageScroll.pageFraction(visible: 100, content: 110), 1)
        for (visible, content) in [(100.0, 100.0), (0, 50), (100, .infinity)] {
            XCTAssertNil(NativePageScroll.pageFraction(visible: visible, content: content))
        }
    }

    func testPartialCancellationNeverUndoesAnAcknowledgement() {
        var time = 0.0, sends = 0
        XCTAssertThrowsError(try NativePageScroll(direction: "down").perform(count: 3, position: {
            sends == 0 ? 0 : 1
        }, press: {
            sends += 1
            return .success
        }, now: { time }, pause: { time += $0 })) { error in
            XCTAssertEqual(ToolCallResult.delivery(of: error), .acknowledged)
        }
        XCTAssertEqual(sends, 1)
    }

    func testTimeoutNeverFallsThroughToAnotherRoute() {
        var presses = 0
        XCTAssertThrowsError(try NativePageScroll(direction: "up").perform(count: 2, position: { 0.5 },
            press: { presses += 1; return .cannotComplete })) { error in
            XCTAssertEqual(ToolCallResult.delivery(of: error), .outcomeUnknown)
        }
        XCTAssertEqual(presses, 1)
    }
    func testSecondPageRefusalKeepsFirstPageDelivery() throws {
        let chunks = try XCTUnwrap(ScrollChunks(["unit":"pages","max_steps":4]))
        var calls = 0
        XCTAssertThrowsError(try chunks.run(visible:{ false }, advance:{
            calls += 1
            if calls == 1 { return true }
            throw ComputerUseError.notSent("Reached edge")
        })) { XCTAssertEqual(ToolCallResult.delivery(of:$0), .acknowledged) }
        XCTAssertEqual(calls,2)
    }

    func testLossOfVisibilityAfterSendingAChunkDoesNotInviteReplay() throws {
        let chunks = try XCTUnwrap(ScrollChunks(["unit":"pages","until_visible":"Last item"]))
        var sent = 0
        XCTAssertThrowsError(try chunks.run(visible:{
            if sent == 1 { throw ComputerUseError.backgroundUnsupported("No scroll area") }
            return false
        }, advance:{sent += 1; return true})) { XCTAssertEqual(ToolCallResult.delivery(of:$0), .acknowledged) }
        XCTAssertEqual(sent,1)
    }
}
