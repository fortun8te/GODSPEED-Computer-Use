import CoreGraphics
import Foundation
import XCTest
@testable import OpenComputerUseKit

/// No test here creates an event tap: leases run on a fake source and a fake clock.
final class TakeoverWatchdogTests: XCTestCase {
    private final class FakeSource: PhysicalInputSource {
        var canStart = true
        private(set) var starts = 0
        private(set) var stops = 0
        private var handler: (@Sendable (TakeoverDetector.Event) -> Void)?

        func start(_ handler: @escaping @Sendable (TakeoverDetector.Event) -> Void) -> Bool {
            starts += 1
            guard canStart else { return false }
            self.handler = handler
            return true
        }
        func stop() { stops += 1; handler = nil }
        func send(_ event: TakeoverDetector.Event) { handler?(event) }
    }

    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private func move(_ x: CGFloat, _ y: CGFloat = 0, pid: Int64 = 0, at time: TimeInterval = 10) -> TakeoverDetector.Event {
        .pointerMoved(location: CGPoint(x: x, y: y), time: time, sourcePID: pid)
    }

    private func key(_ code: Int64, at time: TimeInterval = 10, pid: Int64 = 0, isRepeat: Bool = false) -> TakeoverDetector.Event {
        .keyDown(keyCode: code, time: time, sourcePID: pid, isRepeat: isRepeat)
    }

    // MARK: Detector

    func testPointerThresholdIsEuclideanFromTheDriverLocation() {
        var detector = TakeoverDetector(mode: .pointer)
        detector.noteDriverPointer(.zero)
        XCTAssertNil(detector.handle(move(5.9)))
        XCTAssertNil(detector.handle(move(4, 4)))  // 5.66 pt
        XCTAssertEqual(detector.handle(move(6.1)), .pointer)

        var diagonal = TakeoverDetector(mode: .pointer)
        diagonal.noteDriverPointer(.zero)
        XCTAssertEqual(diagonal.handle(move(4.4, 4.4)), .pointer)  // 6.22 pt
    }

    func testSlowCreepTriggersOnceAgainstTheFirstSeenLocation() {
        var detector = TakeoverDetector(mode: .pointer)
        let reasons = (0...20).compactMap { detector.handle(move(100 + CGFloat($0))) }
        XCTAssertEqual(reasons, [.pointer])
    }

    func testDriverMotionIsNotTheUser() {
        var detector = TakeoverDetector(mode: .pointer)
        detector.noteDriverPointer(.zero)
        detector.noteDriverPointer(CGPoint(x: 500, y: 300))
        XCTAssertNil(detector.handle(move(500, 300)))
        XCTAssertEqual(detector.handle(move(520, 300)), .pointer)
    }

    func testOwnProcessEventsAreIgnored() {
        var detector = TakeoverDetector(mode: .pointer, ownPIDs: [42])
        detector.noteDriverPointer(.zero)
        XCTAssertNil(detector.handle(move(900, pid: 42)))
        XCTAssertNil(detector.handle(key(0, pid: 42)))
        XCTAssertEqual(detector.handle(key(0)), .key)

        var escapes = TakeoverDetector(mode: .escapeOnly, ownPIDs: [42])
        XCTAssertNil(escapes.handle(key(53, at: 1, pid: 42)))
        XCTAssertNil(escapes.handle(key(53, at: 1.1)))
    }

    func testPointerModeTreatsAnyFreshKeyAsTakeover() {
        var detector = TakeoverDetector(mode: .pointer)
        XCTAssertNil(detector.handle(key(0, isRepeat: true)))
        XCTAssertNil(detector.handle(key(53, isRepeat: true)))
        XCTAssertEqual(detector.handle(key(53)), .key)
    }

    func testEscapeOnlyNeedsTwoFreshEscapesInsideTheWindow() {
        var quick = TakeoverDetector(mode: .escapeOnly)
        XCTAssertNil(quick.handle(key(53, at: 10)))
        XCTAssertEqual(quick.handle(key(53, at: 10.99)), .doubleEscape)

        var slow = TakeoverDetector(mode: .escapeOnly)
        XCTAssertNil(slow.handle(key(53, at: 10)))
        XCTAssertNil(slow.handle(key(53, at: 11.01)))
        // The second press opens a new window.
        XCTAssertEqual(slow.handle(key(53, at: 11.5)), .doubleEscape)

        var exact = TakeoverDetector(mode: .escapeOnly)
        XCTAssertNil(exact.handle(key(53, at: 10)))
        XCTAssertNil(exact.handle(key(53, at: 11)))

        var held = TakeoverDetector(mode: .escapeOnly)
        XCTAssertNil(held.handle(key(53, at: 10)))
        XCTAssertNil(held.handle(key(53, at: 10.2, isRepeat: true)))
    }

    func testEscapeOnlyIgnoresTypingAndPointer() {
        var detector = TakeoverDetector(mode: .escapeOnly)
        detector.noteDriverPointer(.zero)
        XCTAssertNil(detector.handle(move(800)))
        XCTAssertNil(detector.handle(key(0)))
        XCTAssertNil(detector.handle(key(36)))
    }

    func testDetectorLatchesUntilReset() {
        var detector = TakeoverDetector(mode: .pointer)
        detector.noteDriverPointer(.zero)
        XCTAssertEqual(detector.handle(key(0)), .key)
        XCTAssertNil(detector.handle(key(0)))
        XCTAssertNil(detector.handle(move(100)))
        detector.reset()
        // The old anchor is forgotten too: the next location becomes the anchor.
        XCTAssertNil(detector.handle(move(100)))
        XCTAssertEqual(detector.handle(key(0)), .key)
    }

    // MARK: Lease

    private func lease(_ source: FakeSource, clock: Box<TimeInterval> = Box(0)) -> PhysicalInputLease {
        PhysicalInputLease(source: source, ownPIDs: [42], clock: { clock.value })
    }

    func testDisabledLeaseNeverStartsTheSource() {
        let source = FakeSource()
        let watchdog = lease(source)
        XCTAssertNil(watchdog.begin(mode: .pointer, enabled: false) { _ in XCTFail("disabled") })
        XCTAssertEqual(source.starts, 0)
        XCTAssertFalse(watchdog.isArmed)
    }

    func testOverlappingLeasesShareOneSourceAndFireOnceEach() throws {
        let source = FakeSource()
        let watchdog = lease(source)
        let first = Box<[TakeoverReason]>([]), second = Box<[TakeoverReason]>([])
        let a = try XCTUnwrap(watchdog.begin(mode: .pointer, enabled: true) { first.value.append($0) })
        let b = try XCTUnwrap(watchdog.begin(mode: .escapeOnly, enabled: true) { second.value.append($0) })
        XCTAssertEqual(source.starts, 1)
        XCTAssertTrue(watchdog.isArmed)

        source.send(key(53, at: 10))
        source.send(key(53, at: 10.1))
        source.send(key(53, at: 10.2))
        source.send(key(53, at: 10.3))
        XCTAssertEqual(first.value, [.key])
        XCTAssertEqual(second.value, [.doubleEscape])

        watchdog.end(a)
        watchdog.end(a)
        XCTAssertEqual(source.stops, 0)
        XCTAssertTrue(watchdog.isArmed)
        watchdog.end(b)
        XCTAssertEqual(source.stops, 1)
        XCTAssertFalse(watchdog.isArmed)

        _ = watchdog.begin(mode: .pointer, enabled: true) { _ in }
        XCTAssertEqual(source.starts, 2)
    }

    func testEventsOutsideALeaseAreIgnored() throws {
        let source = FakeSource()
        let clock = Box<TimeInterval>(20)
        let watchdog = lease(source, clock: clock)
        let seen = Box<[TakeoverReason]>([])
        source.send(key(0, at: 19))
        let token = try XCTUnwrap(watchdog.begin(mode: .pointer, enabled: true) { seen.value.append($0) })
        source.send(key(0, at: 19.9))  // Queued before the lease began.
        XCTAssertEqual(seen.value, [])
        watchdog.end(token)
        source.send(key(0, at: 21))
        XCTAssertEqual(seen.value, [])
    }

    func testUnarmedSourceIsAHarmlessNoOp() throws {
        let source = FakeSource()
        source.canStart = false
        let watchdog = lease(source)
        let token = try XCTUnwrap(watchdog.begin(mode: .pointer, enabled: true) { _ in XCTFail("unarmed") })
        XCTAssertFalse(watchdog.isArmed)
        source.send(key(0))
        watchdog.noteDriverPointer(.zero)
        watchdog.end(token)
        XCTAssertEqual(source.stops, 0)
    }

    func testDriverPointerReachesPointerLeases() throws {
        let source = FakeSource()
        let watchdog = lease(source)
        let seen = Box<[TakeoverReason]>([])
        let token = try XCTUnwrap(watchdog.begin(mode: .pointer, enabled: true) { seen.value.append($0) })
        source.send(move(0))
        watchdog.noteDriverPointer(CGPoint(x: 300, y: 0))
        source.send(move(300))
        source.send(move(301, pid: 42))
        XCTAssertEqual(seen.value, [])
        source.send(move(320))
        source.send(move(400))
        XCTAssertEqual(seen.value, [.pointer])
        watchdog.end(token)
    }

    func testCallbackMayEndItsLease() throws {
        let source = FakeSource()
        let watchdog = lease(source)
        let token = Box<PhysicalInputLease.Token?>(nil)
        token.value = try XCTUnwrap(watchdog.begin(mode: .pointer, enabled: true) { _ in
            if let value = token.value { watchdog.end(value) }
        })
        source.send(key(0))
        XCTAssertEqual(source.stops, 1)
        XCTAssertFalse(watchdog.isArmed)
    }

    // MARK: Switch

    func testWatchdogRunsUnlessSwitchedOff() {
        let name = "OPEN_COMPUTER_USE_TAKEOVER_WATCHDOG"
        XCTAssertTrue(TakeoverWatchdog.isEnabled(environment: [:]))
        for value in ["1", "true", "YES", " On \n", ""] {
            XCTAssertTrue(TakeoverWatchdog.isEnabled(environment: [name: value]), value)
        }
        for value in ["0", "false", " OFF", "no"] {
            XCTAssertFalse(TakeoverWatchdog.isEnabled(environment: [name: value]), value)
        }
    }
}
