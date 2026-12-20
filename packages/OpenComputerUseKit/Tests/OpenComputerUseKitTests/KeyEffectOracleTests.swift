import XCTest
@testable import OpenComputerUseKit

final class KeyEffectOracleTests: XCTestCase {
    private func state(_ value: String?, _ selected: Bool? = nil) -> KeyEffectState {
        KeyEffectState(value: value, selected: selected)
    }

    func testValueOrSelectionChangeCounts() {
        XCTAssertTrue(KeyEffectOracle.changed(state("a"), state("ab")))
        XCTAssertTrue(KeyEffectOracle.changed(state(nil, false), state(nil, true)))
        XCTAssertFalse(KeyEffectOracle.changed(state("a", true), state("a", true)))
    }

    func testAnUnreadableSideNeverConfirms() {
        XCTAssertFalse(KeyEffectOracle.changed(state("a"), state(nil)))
        XCTAssertFalse(KeyEffectOracle.changed(state(nil, true), state("x", nil)))
    }

    func testConfirmsAsSoonAsTheControlPublishesTheChange() {
        var clock = 0.0
        var reads = 0
        let confirmed = KeyEffectOracle.confirm(
            before: state("a"), now: { clock }, sleep: { clock += $0 },
            read: { reads += 1; return reads >= 3 ? self.state("ab") : self.state("a") })
        XCTAssertTrue(confirmed)
        XCTAssertEqual(reads, 3)
        XCTAssertLessThan(clock, KeyEffectOracle.wait)
    }

    func testGivesUpWithinTheBound() {
        var clock = 0.0
        var reads = 0
        let confirmed = KeyEffectOracle.confirm(
            before: state("a"), now: { clock }, sleep: { clock += $0 },
            read: { reads += 1; return self.state("a") })
        XCTAssertFalse(confirmed)
        XCTAssertLessThanOrEqual(clock, KeyEffectOracle.wait + 1e-9)
        XCTAssertLessThanOrEqual(reads, Int(KeyEffectOracle.wait / KeyEffectOracle.poll) + 1)
    }
}
