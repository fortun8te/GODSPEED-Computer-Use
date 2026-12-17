import XCTest
@testable import OpenComputerUseKit

final class InferenceLeaseTests: XCTestCase {
    /// State shared with caller threads.
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private let lease = InferenceLease()
    private let endpoint = "http://127.0.0.1:8765"

    private func label(_ outcome: InferenceLease.Outcome<Void>) -> String {
        switch outcome {
        case .ran: "ran"
        case .busy: "busy"
        case .expired: "expired"
        case .cancelled: "cancelled"
        }
    }

    /// Starts a caller on its own thread; the expectation fulfils with its outcome recorded.
    @discardableResult
    private func start(_ name: String, endpoint: String? = nil, deadline: TimeInterval = 1000,
                       clock: Box<TimeInterval> = Box(0), cancel: Box<Bool> = Box(false),
                       results: Box<[String: String]>, body: @escaping @Sendable () -> Void = {}) -> XCTestExpectation {
        let done = expectation(description: name)
        let lease = lease, endpoint = endpoint ?? self.endpoint
        Thread.detachNewThread {
            let outcome = lease.withLease(endpoint: endpoint, deadline: deadline,
                                          now: { clock.value }, cancelled: { cancel.value }, body)
            let text = switch outcome {
            case .ran: "ran"
            case .busy: "busy"
            case .expired: "expired"
            case .cancelled: "cancelled"
            }
            results.update { $0[name] = text }
            done.fulfill()
        }
        return done
    }

    /// Takes the lease and keeps it until the returned semaphore is signalled.
    private func hold(results: Box<[String: String]>) -> (release: DispatchSemaphore, done: XCTestExpectation) {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let done = start("holder", results: results) {
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        return (release, done)
    }

    private func awaitWaiters(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let limit = Date(timeIntervalSinceNow: 2)
        while lease.waiterCountForTesting(endpoint: endpoint) != count, Date() < limit { usleep(500) }
        XCTAssertEqual(lease.waiterCountForTesting(endpoint: endpoint), count, file: file, line: line)
    }

    func testSecondCallerWaitsItsTurnInsteadOfBeingBusy() {
        let results = Box<[String: String]>([:]), active = Box(0), peak = Box(0)
        let release = DispatchSemaphore(value: 0)
        let body: @Sendable () -> Void = {
            active.update { $0 += 1; peak.value = max(peak.value, $0) }
            _ = release.wait(timeout: .now() + 5)
            active.update { $0 -= 1 }
        }
        let first = start("first", results: results, body: body)
        let second = start("second", results: results, body: body)
        awaitWaiters(1)
        release.signal()
        release.signal()
        wait(for: [first, second], timeout: 2)
        XCTAssertEqual(results.value, ["first": "ran", "second": "ran"])
        XCTAssertEqual(peak.value, 1)
        XCTAssertEqual(lease.snapshot()["granted"], 2)
        XCTAssertEqual(lease.snapshot()["waited"], 1)
    }

    func testDifferentEndpointsOverlap() {
        let results = Box<[String: String]>([:]), met = Box(0)
        let first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
        let a = start("a", results: results) {
            first.signal()
            if second.wait(timeout: .now() + 2) == .success { met.update { $0 += 1 } }
        }
        let b = start("b", endpoint: "http://127.0.0.1:9999", results: results) {
            second.signal()
            if first.wait(timeout: .now() + 2) == .success { met.update { $0 += 1 } }
        }
        wait(for: [a, b], timeout: 5)
        XCTAssertEqual(met.value, 2)
    }

    func testDeadlinePassingWhileWaitingExpiresWithoutRunning() {
        let results = Box<[String: String]>([:]), clock = Box<TimeInterval>(0), ran = Box(false)
        let holder = hold(results: results)
        let waiter = start("waiter", deadline: 10, clock: clock, results: results) { ran.value = true }
        awaitWaiters(1)
        clock.value = 10
        wait(for: [waiter], timeout: 2)
        XCTAssertEqual(results.value["waiter"], "expired")
        XCTAssertFalse(ran.value)
        XCTAssertNil(results.value["holder"], "the holder still has the lease")
        holder.release.signal()
        wait(for: [holder.done], timeout: 2)
        XCTAssertEqual(results.value["holder"], "ran")
        XCTAssertEqual(lease.snapshot()["expired"], 1)
    }

    func testCancellationWhileWaiting() {
        let results = Box<[String: String]>([:]), cancel = Box(false), ran = Box(false)
        let holder = hold(results: results)
        let waiter = start("waiter", cancel: cancel, results: results) { ran.value = true }
        awaitWaiters(1)
        cancel.value = true
        wait(for: [waiter], timeout: 2)
        XCTAssertEqual(results.value["waiter"], "cancelled")
        XCTAssertFalse(ran.value)
        holder.release.signal()
        wait(for: [holder.done], timeout: 2)
        XCTAssertEqual(lease.snapshot()["cancelled"], 1)
    }

    func testPassedDeadlineExpiresOnAFreeLease() {
        for deadline in [4, 5, TimeInterval.nan] {
            XCTAssertEqual(label(lease.withLease(endpoint: endpoint, deadline: deadline, now: { 5 }) {
                XCTFail("too late to start")
            }), "expired")
        }
        XCTAssertEqual(lease.snapshot()["expired"], 3)
        XCTAssertEqual(lease.snapshot()["granted"], 0)
    }

    func testWaitersRunInArrivalOrder() {
        let results = Box<[String: String]>([:]), order = Box<[Int]>([])
        let holder = hold(results: results)
        var done = [holder.done]
        for index in 0..<5 {
            done.append(start("\(index)", results: results) { order.update { $0.append(index) } })
            awaitWaiters(index + 1)
        }
        holder.release.signal()
        wait(for: done, timeout: 2)
        XCTAssertEqual(order.value, [0, 1, 2, 3, 4])
    }

    func testNinthWaiterIsBusy() {
        let results = Box<[String: String]>([:])
        let holder = hold(results: results)
        var done = [holder.done]
        for index in 0..<8 {
            done.append(start("\(index)", results: results))
            awaitWaiters(index + 1)
        }
        XCTAssertEqual(label(lease.withLease(endpoint: endpoint, deadline: 1000, now: { 0 }) {
            XCTFail("the queue is full")
        }), "busy")
        holder.release.signal()
        wait(for: done, timeout: 2)
        XCTAssertEqual(results.value.values.filter { $0 == "ran" }.count, 9)
        XCTAssertEqual(lease.snapshot()["rejected"], 1)
        XCTAssertEqual(lease.snapshot()["granted"], 9)
    }

    func testThrowingBodyReleasesTheLease() {
        struct Failure: Error {}
        XCTAssertThrowsError(try lease.withLease(endpoint: endpoint, deadline: 1000, now: { 0 }) {
            throw Failure()
        }) { XCTAssertTrue($0 is Failure) }
        XCTAssertEqual(label(lease.withLease(endpoint: endpoint, deadline: 1000, now: { 0 }) {}), "ran")
        XCTAssertEqual(lease.snapshot()["waited"], 0)
    }

    func testAbandonedWaiterDoesNotBlockTheOneBehindIt() {
        let results = Box<[String: String]>([:]), cancel = Box(false), clock = Box<TimeInterval>(0)
        let holder = hold(results: results)
        let first = start("first", cancel: cancel, results: results)
        awaitWaiters(1)
        let second = start("second", clock: clock, results: results)
        awaitWaiters(2)
        cancel.value = true
        wait(for: [first], timeout: 2)
        awaitWaiters(1)
        clock.value = 0.25
        holder.release.signal()
        wait(for: [holder.done, second], timeout: 2)
        XCTAssertEqual(results.value, ["holder": "ran", "first": "cancelled", "second": "ran"])
        XCTAssertEqual(lease.snapshot(), ["granted": 2, "waited": 1, "expired": 0, "cancelled": 1,
                                          "rejected": 0, "max_wait_ms": 250])
        lease.resetForTesting()
        XCTAssertEqual(lease.snapshot().values.reduce(0, +), 0)
    }

    func testKeyNormalizesToOneOrigin() {
        let cases = [
            "HTTP://LocalHost:8765/rank?x=1": "http://localhost:8765",
            "http://localhost:8765": "http://localhost:8765",
            "http://127.0.0.1/health": "http://127.0.0.1:80",
            "https://Example.com": "https://example.com:443",
            "http://[::1]:8765/a": "http://[::1]:8765",
        ]
        for (input, expected) in cases {
            XCTAssertEqual(InferenceLease.key(for: URL(string: input)!), expected, input)
        }
    }
}
