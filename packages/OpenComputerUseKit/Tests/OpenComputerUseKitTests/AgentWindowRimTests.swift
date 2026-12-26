import AppKit
import QuartzCore
import XCTest
@testable import OpenComputerUseKit

@MainActor
final class AgentWindowRimTests: XCTestCase {
    func testActivityRunsOneBoundedPassOverTheQuietRim() throws {
        let view = AgentGlowView(frame: .zero)
        view.configure(windowSize: CGSize(width: 720, height: 440), radius: 16, scale: 2)
        XCTAssertNil(view.specularPassForTesting)

        view.illuminate()
        let pass = try XCTUnwrap(view.specularPassForTesting as? CAAnimationGroup)
        XCTAssertGreaterThan(pass.duration, 0)
        XCTAssertLessThan(pass.duration, AgentWindowGlowStage.linger)
        XCTAssertEqual(pass.repeatCount, 0)
        XCTAssertTrue(pass.isRemovedOnCompletion)
        let animations = try XCTUnwrap(pass.animations as? [CAKeyframeAnimation])
        let center = try XCTUnwrap(animations.first { $0.keyPath == "startPoint" })
        let points = try XCTUnwrap(center.values as? [NSValue]).map(\.pointValue)
        XCTAssertGreaterThan(Set(points.map(\.x)).count, 2)
        XCTAssertGreaterThan(Set(points.map(\.y)).count, 2)
        let energy = try XCTUnwrap(animations.first { $0.keyPath == "opacity" })
        XCTAssertEqual(energy.values?.first as? NSNumber, 0)
        XCTAssertEqual(energy.values?.last as? NSNumber, 0)

        view.fade(to: 0, duration: 0, completion: nil)
        XCTAssertNil(view.specularPassForTesting)
    }

    func testDisplayPreferencesRemoveThePassWithoutRemovingTheRim() throws {
        let size = CGSize(width: 720, height: 440)
        let view = AgentGlowView(frame: .zero)
        view.configure(windowSize: size, radius: 16, scale: 2)
        let rim = try XCTUnwrap(view.glowLayerForTesting.sublayers?.first)
        for appearance in [CursorAppearance(reducedMotion: true),
                           CursorAppearance(reducedTransparency: true),
                           CursorAppearance(highContrast: true)] {
            view.configure(windowSize: size, radius: 16, scale: 2)
            view.illuminate()
            XCTAssertNotNil(view.specularPassForTesting)
            view.configure(windowSize: size, radius: 16, scale: 2, appearance: appearance)
            XCTAssertNil(view.specularPassForTesting)
            view.illuminate()
            XCTAssertNil(view.specularPassForTesting)
            XCTAssertTrue(view.glowLayerForTesting.sublayers?.first === rim)
            XCTAssertNotNil(rim.contents)
            if appearance.solid { XCTAssertEqual(rim.opacity, 1) }
        }
    }
}
