import CoreGraphics
import XCTest
@testable import OpenComputerUseKit

final class SkyClickPrimerTests: XCTestCase {
    private func target(origin: CGPoint) -> SkyClickTarget {
        SkyClickTarget(
            screenPoint: CGPoint(x: origin.x + 120, y: origin.y + 80),
            windowPoint: CGPoint(x: 120, y: 80),
            windowBounds: CGRect(origin: origin, size: CGSize(width: 800, height: 600)),
            windowID: 42, pid: 4242
        )
    }

    /// macOS 27 reads the window stamp as window-local. A primer at (-1, -1) is then on the resize edge, and
    /// AppKit replays that press on the clicked control about half a second later: one click acts twice.
    func testPrimerStaysClearOfTheWindowsResizeEdge() {
        for origin in [CGPoint.zero, CGPoint(x: 170, y: 194), CGPoint(x: -1440, y: -200)] {
            let target = target(origin: origin)
            let points = skyClickPoints(for: .primer, target: target)
            let edge = CGRect(origin: .zero, size: target.windowBounds.size).insetBy(dx: -1_000, dy: -1_000)
            XCTAssertFalse(edge.contains(points.window), "primer \(points.window) is near the window edge")
            XCTAssertEqual(points.screen, CGPoint(x: -1, y: -1))
        }
    }

    func testTheClickItselfKeepsItsPoints() {
        let target = target(origin: CGPoint(x: 170, y: 194))
        let points = skyClickPoints(for: .target, target: target)
        XCTAssertEqual(points.screen, target.screenPoint)
        XCTAssertEqual(points.window, target.windowPoint)
    }
}
