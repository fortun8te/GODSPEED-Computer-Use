import XCTest
@testable import OpenComputerUseKit

final class KeyboardLayoutCacheTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testSameGenerationWithinAgeIsReused() {
        XCTAssertTrue(KeyboardLayoutLookup.cacheIsFresh(
            cachedAt: start, cachedGeneration: 3, now: start.addingTimeInterval(29), generation: 3))
    }

    func testLayoutSwitchInvalidatesImmediately() {
        XCTAssertFalse(KeyboardLayoutLookup.cacheIsFresh(
            cachedAt: start, cachedGeneration: 3, now: start.addingTimeInterval(0.1), generation: 4))
    }

    func testAgeLimitStillApplies() {
        XCTAssertFalse(KeyboardLayoutLookup.cacheIsFresh(
            cachedAt: start, cachedGeneration: 3, now: start.addingTimeInterval(30), generation: 3))
    }
}
