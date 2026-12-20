import CoreGraphics
import XCTest
@testable import OpenComputerUseKit

final class OpenSavePanelRouteTests: XCTestCase {
    private let app: pid_t = 500
    private let service: pid_t = 900
    private let frame = CGRect(x: 100, y: 80, width: 640, height: 420)

    private func window(_ id: CGWindowID, owner: pid_t, layer: Int = 0, bounds: CGRect? = nil) -> [String: Any] {
        [
            kCGWindowNumber as String: NSNumber(value: id),
            kCGWindowOwnerPID as String: NSNumber(value: owner),
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowBounds as String: (bounds ?? frame).dictionaryRepresentation,
        ]
    }

    private func route(_ windows: [[String: Any]], panel: CGWindowID = 7,
                       services: Set<pid_t>? = nil) -> pid_t? {
        let allowed = services ?? [service]
        return OpenSavePanelRoute.recipient(windows: windows, pid: app, panelWindowID: panel,
                                            isPanelServiceForApp: { allowed.contains($0) })
    }

    func testServiceOverlayingTheFrameReceivesKeys() {
        XCTAssertEqual(route([window(7, owner: app), window(70, owner: service)]), service)
    }

    func testNoOverlayKeepsKeysOnTheApp() {
        XCTAssertNil(route([window(7, owner: app)]))
    }

    func testDifferentBoundsOrLayerDoNotMatch() {
        let shifted = frame.offsetBy(dx: 1, dy: 0)
        XCTAssertNil(route([window(7, owner: app), window(70, owner: service, bounds: shifted)]))
        XCTAssertNil(route([window(7, owner: app), window(70, owner: service, layer: 8)]))
    }

    func testOverlayFromAProcessThatIsNotThePanelServiceIsIgnored() {
        XCTAssertNil(route([window(7, owner: app), window(70, owner: 901)], services: [service]))
    }

    func testTwoDifferentServicesAreAmbiguous() {
        XCTAssertNil(route([window(7, owner: app), window(70, owner: service), window(71, owner: 902)],
                           services: [service, 902]))
    }

    func testSeveralWindowsOfTheSameServiceStillRoute() {
        XCTAssertEqual(route([window(7, owner: app), window(70, owner: service), window(71, owner: service)]), service)
    }

    func testPanelFrameMustBelongToTheApp() {
        XCTAssertNil(route([window(7, owner: 333), window(70, owner: service)]))
        XCTAssertNil(route([window(70, owner: service)]))
    }

    func testFocusedWindowMustBeTheTargetOrItsSheet() {
        XCTAssertTrue(OpenSavePanelRoute.focusedWindowQualifies(
            focusedWindowID: 7, focusedParentWindowID: nil, focusedIsSheet: false, targetWindowID: 7))
        XCTAssertTrue(OpenSavePanelRoute.focusedWindowQualifies(
            focusedWindowID: 8, focusedParentWindowID: 7, focusedIsSheet: true, targetWindowID: 7))
        XCTAssertFalse(OpenSavePanelRoute.focusedWindowQualifies(
            focusedWindowID: 8, focusedParentWindowID: 7, focusedIsSheet: false, targetWindowID: 7))
        XCTAssertFalse(OpenSavePanelRoute.focusedWindowQualifies(
            focusedWindowID: 8, focusedParentWindowID: 9, focusedIsSheet: true, targetWindowID: 7))
        XCTAssertFalse(OpenSavePanelRoute.focusedWindowQualifies(
            focusedWindowID: nil, focusedParentWindowID: nil, focusedIsSheet: true, targetWindowID: 7))
    }

    func testOnlyTheSystemPanelServiceExecutableCounts() {
        XCTAssertTrue(OpenSavePanelRoute.isPanelServiceExecutable(
            "/System/Library/Frameworks/AppKit.framework/Versions/C/XPCServices/com.apple.appkit.xpc.openAndSavePanelService.xpc/Contents/MacOS/com.apple.appkit.xpc.openAndSavePanelService"))
        XCTAssertFalse(OpenSavePanelRoute.isPanelServiceExecutable(
            "/tmp/com.apple.appkit.xpc.openAndSavePanelService.xpc/Contents/MacOS/x"))
        XCTAssertFalse(OpenSavePanelRoute.isPanelServiceExecutable("/System/Library/CoreServices/Finder.app"))
    }

    func testKillSwitch() {
        XCTAssertTrue(OpenSavePanelRoute.isEnabled(environment: [:]))
        XCTAssertTrue(OpenSavePanelRoute.isEnabled(environment: [OpenSavePanelRoute.disableEnvironmentKey: "1"]))
        for off in ["0", "false", "OFF", "no"] {
            XCTAssertFalse(OpenSavePanelRoute.isEnabled(environment: [OpenSavePanelRoute.disableEnvironmentKey: off]))
        }
    }
}
