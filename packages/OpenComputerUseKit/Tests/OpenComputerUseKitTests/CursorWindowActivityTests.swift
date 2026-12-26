import AppKit
import XCTest
@testable import OpenComputerUseKit

@MainActor
final class CursorWindowActivityTests: XCTestCase {
    func testGlowKeepsItsPlaceBesideOtherAgentPanels() {
        func window(_ number: Int, _ owner: pid_t) -> [String: Any] {
            [kCGWindowNumber as String: number, kCGWindowOwnerPID as String: owner]
        }
        let rim = window(12, 4)
        let cursor = window(14, 4)
        let otherApp = window(16, 8)
        XCTAssertTrue(AgentWindowGlowStage.isStableStack(panelNumber: 12, above: [otherApp, rim, cursor], overlayPID: 4))
        XCTAssertFalse(AgentWindowGlowStage.isStableStack(panelNumber: 12, above: [rim, otherApp, cursor], overlayPID: 4))
        XCTAssertFalse(AgentWindowGlowStage.isStableStack(panelNumber: 12, above: [cursor], overlayPID: 4))
    }

    func testOneMissDoesNotRetireTheWindowGlow() {
        var visibility = AgentGlowVisibility()
        XCTAssertEqual(visibility.poll(true), .visible)
        XCTAssertEqual(visibility.poll(nil), .indeterminate)
        XCTAssertEqual(visibility.poll(true), .visible)
        XCTAssertEqual(visibility.poll(false), .hidden)
        XCTAssertEqual(visibility.poll(nil), .indeterminate)
        XCTAssertEqual(visibility.poll(nil), .gone)
    }

    func testRepeatedGlowActionsMoveTheRimWithoutPollingVisibility() throws {
        guard NSScreen.screens.first != nil else { throw XCTSkip("A display is required") }
        let targetPanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        let id = CGWindowID(targetPanel.windowNumber)
        let bounds = CGRect(x: 120, y: 120, width: 240, height: 180)
        var liveFrame = bounds
        var visibilityReads = 0
        var onScreen = true
        let target = AgentGlowTarget(windowID: id, layer: 0, bounds: bounds, element: nil)
        let stage = AgentWindowGlowStage(target: target, readWindowInfo: { _ in
            visibilityReads += 1
            return [kCGWindowIsOnscreen as String: onScreen]
        }, onFinished: { _ in })
        CursorWindowFrameTracker.installFrameOverrideForTesting { _ in liveFrame }
        defer { stage.teardown(); CursorWindowFrameTracker.installFrameOverrideForTesting(nil) }

        stage.light(target: target, held: true)
        let number = try XCTUnwrap(stage.panelWindowNumber)
        let rim = try XCTUnwrap(NSApplication.shared.window(withWindowNumber: number))
        let start = rim.frame
        liveFrame = bounds.offsetBy(dx: 20, dy: 35)
        for _ in 0..<8 { stage.light(target: target, held: true) }

        XCTAssertEqual(visibilityReads, 1)
        XCTAssertEqual(stage.panelWindowNumber, number)
        XCTAssertEqual(rim.frame.minX, start.minX + 20, accuracy: 0.5)
        XCTAssertEqual(rim.frame.minY, start.minY - 35, accuracy: 0.5)

        func waitForVisibility(_ visible: Bool) {
            let deadline = Date().addingTimeInterval(0.8)
            while (stage.panelWindowNumber != nil) != visible && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        onScreen = false
        waitForVisibility(false)
        XCTAssertNil(stage.panelWindowNumber)
        onScreen = true
        waitForVisibility(true)
        XCTAssertEqual(stage.panelWindowNumber, number)
    }

    func testResizingKeepsTheSameStaticRimLayer() throws {
        let view = AgentGlowView(frame: .zero)
        view.configure(windowSize: CGSize(width: 350, height: 240), radius: 12, scale: 2)
        let rim = try XCTUnwrap(view.glowLayerForTesting.sublayers?.first)
        view.configure(windowSize: CGSize(width: 430, height: 260), radius: 12, scale: 2)
        XCTAssertEqual(view.glowLayerForTesting.sublayers?.count, 1)
        XCTAssertTrue(view.glowLayerForTesting.sublayers?.first === rim)
        XCTAssertTrue(rim.animationKeys()?.isEmpty ?? true)
        XCTAssertTrue(view.glowLayerForTesting.animationKeys()?.isEmpty ?? true)
    }

    func testGlowArtCachesIdenticalRadiusAndScale() {
        let first = AgentGlowArt.image(radius: 16, scale: 2)
        let second = AgentGlowArt.image(radius: 16, scale: 2)
        XCTAssertTrue(first.image === second.image)
        XCTAssertEqual(first.center, second.center)
    }

    func testOnlyWorkGetsARimAndItsStrengthIsSteady() throws {
        for passive in ["get_app_state", "query", "wait_for", "hover", "browser", "browser_batch"] {
            XCTAssertFalse(AgentWindowGlow.glowTools.contains(passive))
        }
        XCTAssertTrue(AgentWindowGlow.glowTools.contains("click"))
        let view = AgentGlowView(frame: .zero)
        let size = CGSize(width: 350, height: 240)
        view.configure(windowSize: size, radius: 12, scale: 2)
        view.fade(to: 1, duration: 0, completion: nil)
        let rim = try XCTUnwrap(view.glowLayerForTesting.sublayers?.first)
        XCTAssertLessThan(rim.opacity, 0.75)
        view.configure(windowSize: size, radius: 12, scale: 2,
                       appearance: .init(reducedMotion: true, highContrast: true))
        XCTAssertEqual(rim.opacity, 1)
    }

    /// Agents act about once a second. The rim must outlive that gap and stay still, or it flashes.
    func testTheRimStaysLitAndStillBetweenActions() throws {
        XCTAssertGreaterThanOrEqual(AgentWindowGlowStage.linger, 1.5)
        let id: CGWindowID = 987_653
        let target = AgentGlowTarget(windowID: id, layer: 0, bounds: CGRect(x: 125, y: 120, width: 265, height: 190), element: nil)
        var retirements = 0
        let stage = AgentWindowGlowStage(target: target, readWindowInfo: { _ in [kCGWindowIsOnscreen as String: true] },
                                         onFinished: { _ in retirements += 1 })
        defer { stage.teardown() }
        stage.light(target: target, held: false)
        let number = try XCTUnwrap(stage.panelWindowNumber)
        let view = try XCTUnwrap(stage.visiblePanel?.contentView as? AgentGlowView)
        for _ in 0..<2 {
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            stage.light(target: target, held: false)
            XCTAssertEqual(stage.panelWindowNumber, number, "the same rim, not a new one")
            XCTAssertTrue(view.glowLayerForTesting.sublayers?.first?.animationKeys()?.isEmpty ?? true)
        }
        XCTAssertEqual(retirements, 0)
    }

    func testRecordLiveFrameUpdatesTrackerImmediately() {
        let id: CGWindowID = 987654
        CursorWindowFrameTracker.register(windowID: id, element: nil, owner: "test-live-frame")
        defer { CursorWindowFrameTracker.forget(windowID: id, owner: "test-live-frame") }
        let pushed = CGRect(x: 240, y: 180, width: 640, height: 420)
        CursorWindowFrameTracker.recordLiveFrame(pushed, for: id)
        XCTAssertEqual(CursorWindowFrameTracker.liveFrame(for: id), pushed)
    }

    func testWindowFrameKeepsFullGeometryAcrossOffsetDisplays() throws {
        let mappings = [
            VisualCursorScreenMapping(screenStateFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                      appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
            VisualCursorScreenMapping(screenStateFrame: CGRect(x: -1280, y: 220, width: 1280, height: 720),
                                      appKitFrame: CGRect(x: -1280, y: -40, width: 1280, height: 720))
        ]
        let spanning = CGRect(x: -100, y: 300, width: 300, height: 200)
        XCTAssertEqual(CursorWindowActivityGeometry.appKitFrame(for: spanning, mappings: mappings),
                       CGRect(x: -100, y: 400, width: 300, height: 200))
        let second = CGRect(x: -1200, y: 250, width: 400, height: 300)
        XCTAssertEqual(CursorWindowActivityGeometry.appKitFrame(for: second, mappings: mappings),
                       CGRect(x: -1200, y: 350, width: 400, height: 300))
        XCTAssertNil(CursorWindowActivityGeometry.appKitFrame(for: .null, mappings: mappings))
        XCTAssertNil(CursorWindowActivityGeometry.appKitFrame(for: CGRect(x: 5000, y: 0, width: 100, height: 100), mappings: mappings))
    }

    func testRimLeavesDocumentTransparentAndHasASoftOuterFalloff() throws {
        for scale: CGFloat in [1, 2, 3] {
            let image = AgentGlowArt.image(radius: 16, scale: scale).image
            let data = try XCTUnwrap(image.dataProvider?.data)
            let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
            func alpha(_ distance: CGFloat) -> UInt8 {
                let x = Int((AgentWindowGlowStage.margin - distance) * scale)
                return bytes[image.bytesPerRow * (image.height / 2) + x * 4 + 3]
            }
            XCTAssertEqual(alpha(-10), 0)
            XCTAssertEqual(alpha(-1), 0, "The overlay must not dim document contents.")
            XCTAssertGreaterThan(alpha(1.5), 155)
            XCTAssertGreaterThan(alpha(1.5), alpha(6))
            XCTAssertGreaterThan(alpha(6), alpha(18))
            for i in stride(from: 0, to: CFDataGetLength(data), by: 4) {
                guard max(bytes[i], bytes[i + 1], bytes[i + 2]) <= bytes[i + 3] else {
                    return XCTFail("Unpremultiplied pixel at offset \(i)")
                }
            }
        }
    }

    func testTwoClientsAndARealGestureShareOneClickThroughRim() throws {
        guard let screen = NSScreen.main else { throw XCTSkip("A display is required") }
        let frame = CGRect(x: screen.frame.midX - 180, y: screen.frame.midY - 100, width: 360, height: 200)
        let target = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        target.orderCursorFixtureInBackground()
        let center = AgentWindowGlowCenter()
        defer { center.dismiss(client: "one"); center.dismiss(client: "two"); target.orderOut(nil) }
        let window = AgentGlowTarget(windowID: CGWindowID(target.windowNumber), layer: 0, bounds: frame, element: nil)
        center.touch(client: "one", target: window)
        center.touch(client: "two", target: window)
        center.beginGesture(client: "one", target: window)
        // An order sent just before the first read can take a WindowServer commit.
        let deadline = Date().addingTimeInterval(0.7)
        while center.gesturePanel(client: "one") == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let panel = try XCTUnwrap(center.gesturePanel(client: "one"))
        XCTAssertEqual(center.visibleWindowNumbersForTesting, [panel.windowNumber])
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(panel.level, target.level)
        XCTAssertEqual(panel.frame.width, frame.width + 2 * AgentWindowGlowStage.margin, accuracy: 1)
        center.dismiss(client: "one")
        XCTAssertTrue(panel.isVisible)
        center.dismiss(client: "two")
        XCTAssertFalse(panel.isVisible)
    }

    func testCancelResetAndFeedbackPreferenceClearWindowActivity() throws {
        guard let screen = NSScreen.main else { throw XCTSkip("A display is required") }
        SoftwareCursorOverlay.reset()
        let frame = CGRect(x: screen.frame.midX - 180, y: screen.frame.midY - 100, width: 360, height: 200)
        let target = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        target.orderCursorFixtureInBackground()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let stage = CursorStage(client: UUID().uuidString)
        defer { stage.shutdown(); target.orderOut(nil); SoftwareCursorOverlay.reset() }
        let window = CursorTargetWindow(windowID: CGWindowID(target.windowNumber), layer: target.level.rawValue)
        let point = CGPoint(x: frame.midX, y: frame.midY)
        func delivery(_ gesture: UInt64, completion: CursorDeliveredDragFrame.Completion? = nil) -> CursorDeliveredDragFrame {
            CursorDeliveredDragFrame(gesture: gesture, target: VisualCursorTarget(point: point, window: window),
                progress: NativeDragProgress(point: point, phase: .dragged, timestamp: gesture), completion: completion)
        }
        RequestConfiguration.withEnvironment([
            "OPEN_COMPUTER_USE_VISUAL_CURSOR": "1", "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "1",
            "OPEN_COMPUTER_USE_CURSOR_MOTION": "reduced", "OPEN_COMPUTER_USE_APP_GLOW": "1"
        ]) {
            stage.presentDeliveredDrag(delivery(1))
            XCTAssertTrue(stage.activityPanelForTesting?.isVisible == true)
            stage.presentDeliveredDrag(delivery(1, completion: .cancelled))
            XCTAssertFalse(stage.activityPanelForTesting?.isVisible == true)
            stage.presentDeliveredDrag(delivery(2))
            XCTAssertTrue(stage.activityPanelForTesting?.isVisible == true)
            stage.reset()
            XCTAssertFalse(stage.activityPanelForTesting?.isVisible == true)
        }
        RequestConfiguration.withEnvironment([
            "OPEN_COMPUTER_USE_VISUAL_CURSOR": "1", "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "0"
        ]) {
            stage.presentDeliveredDrag(delivery(3))
            XCTAssertTrue(stage.isVisible)
            XCTAssertFalse(stage.activityPanelForTesting?.isVisible == true)
        }
        RequestConfiguration.withEnvironment([
            "OPEN_COMPUTER_USE_VISUAL_CURSOR": "1", "OPEN_COMPUTER_USE_CURSOR_FEEDBACK": "1",
            "OPEN_COMPUTER_USE_APP_GLOW": "0"
        ]) {
            stage.presentDeliveredDrag(delivery(4))
            XCTAssertTrue(stage.isVisible)
            XCTAssertFalse(stage.activityPanelForTesting?.isVisible == true, "No alternate glow when the rim is off")
        }
    }

    func testOnlyFlushEdgesShiftInsideTheDisplay() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let left = CGRect(x: -1200, y: 110, width: 1200, height: 700)
        let edges = CursorWindowActivityGeometry.exposedEdges(of: main, on: [main, left])
        XCTAssertFalse(edges.left)
        XCTAssertTrue(edges.top && edges.bottom && edges.right)
        XCTAssertFalse(edges.fullScreen)
        XCTAssertTrue(CursorWindowActivityGeometry.exposedEdges(of: main, on: [main]).fullScreen)
        XCTAssertEqual(edges.inset(main, by: 2), CGRect(x: 0, y: 2, width: 1438, height: 896))
    }

    func testFadeReacquisitionAndOffscreenRetirement() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Requires animated fades")
        let fixture = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let id = CGWindowID(fixture.windowNumber)
        let start = CGRect(x: 125, y: 120, width: 265, height: 190)
        let target = AgentGlowTarget(windowID: id, layer: 0, bounds: start, element: nil)
        var screenFrame = start, retirements = 0
        var missNextRead = false
        CursorWindowFrameTracker.installFrameOverrideForTesting { _ in screenFrame }
        let stage = AgentWindowGlowStage(target: target, readWindowInfo: { _ in
            if missNextRead { missNextRead = false; return nil }
            return [kCGWindowIsOnscreen as String: true]
        }, onFinished: { _ in retirements += 1 })
        defer { stage.teardown(); CursorWindowFrameTracker.installFrameOverrideForTesting(nil) }
        stage.light(target: target, held: false)
        let number = try XCTUnwrap(stage.panelWindowNumber)
        let rim = try XCTUnwrap(stage.visiblePanel?.contentView as? AgentGlowView).glowLayerForTesting
        // Enter the timer's transition directly so a busy run loop cannot pass both
        // the linger deadline and the fade deadline before we reacquire the window.
        stage.fadeOut()
        XCTAssertEqual(rim.opacity, 0)
        stage.setHeld(true)
        XCTAssertEqual(rim.opacity, 1)
        // A resize can make the first read of the reacquiring action unavailable.
        // The previous fade must not retire this new action, even if it is not held.
        stage.setHeld(false)
        stage.fadeOut()
        missNextRead = true
        stage.light(target: target, held: false)
        XCTAssertFalse(missNextRead)
        XCTAssertEqual(rim.opacity, 1)
        RunLoop.main.run(until: Date().addingTimeInterval(AgentWindowGlowStage.fadeOut + 0.12))
        XCTAssertEqual(retirements, 0)
        XCTAssertEqual(stage.panelWindowNumber, number)
        stage.fadeOut()
        missNextRead = true
        var reduced = target
        reduced.reducedMotion = true
        stage.light(target: reduced, held: true)
        XCTAssertFalse(missNextRead)
        XCTAssertEqual(rim.opacity, 1)
        XCTAssertNil(rim.animation(forKey: "fade"))
        screenFrame = start.offsetBy(dx: 500_000, dy: 100_000)
        stage.light(target: target, held: true)
        XCTAssertNil(stage.panelWindowNumber, "An off-screen window must not leave the old rim in place")
        screenFrame = start
        stage.light(target: target, held: true)
        XCTAssertEqual(stage.panelWindowNumber, number)
    }

    func testSharedWindowDepartureReleasesOnlyTheMatchingCursor() throws {
        try XCTSkipUnless(LockedUseSession.current().state == .unlocked,
                          "Requires an unlocked desktop for WindowServer visibility transitions.")
        SoftwareCursorOverlay.reset()
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let box = CGRect(x: screen.midX - 200, y: screen.midY - 100, width: 400, height: 200)
        let fixture = NSPanel(contentRect: box, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        fixture.orderCursorFixtureInBackground()
        defer { SoftwareCursorOverlay.reset(); fixture.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        let id = CGWindowID(fixture.windowNumber)
        let scope = CursorTargetWindow(windowID: id, layer: fixture.level.rawValue)
        let bound = SoftwareCursorOverlay.stage(for: UUID().uuidString)
        let other = SoftwareCursorOverlay.stage(for: UUID().uuidString)
        RequestConfiguration.withEnvironment(["OPEN_COMPUTER_USE_CURSOR_SPEED": "instant",
                                              "OPEN_COMPUTER_USE_VISUAL_CURSOR": "1"]) {
            bound.moveCursor(to: CGPoint(x: box.midX, y: box.midY), in: scope)
            other.moveCursor(to: CGPoint(x: box.minX, y: box.minY), in: nil)
        }
        XCTAssertTrue(bound.isVisible)
        XCTAssertTrue(other.isVisible)
        SoftwareCursorOverlay.windowDeparted(id, owner: getpid() + 1)
        XCTAssertTrue(bound.isVisible, "A stale owner may not dismiss a new client's cursor")
        let target = AgentGlowTarget(windowID: id, layer: 0, bounds: box, element: nil, ownerPID: getpid())
        // Keep the fixture on screen so the cursor's separate fallback cannot make this test pass.
        var probes = 0
        let edge = AgentWindowGlowStage(target: target, readWindowInfo: { _ in
            probes += 1
            return [kCGWindowIsOnscreen as String: probes == 1, kCGWindowOwnerPID as String: getpid()]
        }, onFinished: { _ in })
        defer { edge.teardown() }
        edge.light(target: target, held: true)
        XCTAssertNotNil(edge.panelWindowNumber)
        let deadline = Date().addingTimeInterval(0.7)
        while probes == 1 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(edge.panelWindowNumber)
        XCTAssertFalse(bound.isVisible, "A single confirmed disappearance clears the entire presentation")
        XCTAssertTrue(other.isVisible)
    }
}
