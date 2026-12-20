import XCTest
@testable import OpenComputerUseKit

final class SkyClickTransportTests: XCTestCase {
    func testEachEventIsPostedOnceByDefault() {
        XCTAssertEqual(SkyClickTransport.current(environment: [:]), .skyLight)
        XCTAssertEqual(SkyClickTransport.current(environment: [SkyClickTransport.dualPostEnvironmentKey: "0"]), .skyLight)
    }

    func testKillSwitchRestoresTheDualPost() {
        for on in ["1", "true", "ON", "yes"] {
            XCTAssertEqual(SkyClickTransport.current(environment: [SkyClickTransport.dualPostEnvironmentKey: on]),
                           .skyLightAndPublic)
        }
    }
}
