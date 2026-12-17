import XCTest
@testable import OpenComputerUseKit

final class CursorTargetGeometryTests: XCTestCase {
    let window = CGRect(x: -790, y: 126, width: 640, height: 420)

    func testEveryPointIsInsideNarrowControls() {
        for quarterPoints in 1...400 {
            let frame = CGRect(x: 17.5, y: 1, width: CGFloat(quarterPoints) / 4, height: 13.5)
            for synthetic in [true, false] {
                let points = localClickActionPoints(frame: frame, isSyntheticText: synthetic)
                XCTAssertFalse(points.isEmpty)
                for point in points { XCTAssertTrue(frame.contains(point)) }
            }
        }
    }

    func testClippedFramesUseVisibleCenterAndFollowWindow() throws {
        let mapping = VisualCursorScreenMapping(
            screenStateFrame: CGRect(x: -1024, y: 0, width: 1024, height: 720),
            appKitFrame: CGRect(x: -1024, y: 180, width: 1024, height: 720))
        for frame in [CGRect(x: -80,y: 0,width: 90,height: 21), CGRect(x: 630,y: 0,width: 230,height: 34),
                      CGRect(x: 20,y: -100,width: 90,height: 108), CGRect(x: 1,y: 415,width: 200,height: 42)] {
            let clipped = try XCTUnwrap(visibleControlFrame(frame,in:window))
            let target = try XCTUnwrap(makeVisualCursorTarget(localFrame:frame,windowBounds:window,
                targetWindowID:21,targetWindowLayer:0,screenMappings:[mapping]))
            let anchor = try XCTUnwrap(target.anchor)
            XCTAssertTrue(clipped.contains(anchor.windowLocalPoint))
            XCTAssertEqual(target.point,CGPoint(x:window.minX+clipped.midX,y:900-window.minY-clipped.midY))
            XCTAssertEqual(anchor.controlSize,clipped.size)
            XCTAssertEqual(anchor.screenStatePoint(liveFrame:window.offsetBy(dx:1200,dy:5)),
                           CGPoint(x:1200+window.minX+clipped.midX,y:5+window.minY+clipped.midY))
        }
    }

    func testOffWindowAndInvalidGeometryCannotInventTarget() {
        for frame in [CGRect.zero,.null,.infinite,CGRect(x:640,y:0,width:10,height:20),
                      CGRect(x:0,y:420,width:10,height:20),CGRect(x:CGFloat.nan,y:0,width:1,height:2)] {
            XCTAssertNil(makeVisualCursorTarget(localFrame:frame,windowBounds:window,
                                               targetWindowID:21,targetWindowLayer:nil,screenMappings:[]))
        }
    }

    func testCaptionExcludesTheActualControlAtLeadingClick() {
        let anchor = CursorRestingAnchor(windowID:21,layer:0,windowLocalPoint:CGPoint(x:90,y:10),
            windowBounds:window,controlSize:CGSize(width:300,height:20),controlCenterOffset:CGPoint(x:60,y:0))
        XCTAssertEqual(anchor.controlBounds(at:CGPoint(x:190,y:210)),CGRect(x:100,y:200,width:300,height:20))
    }

    func testRuntimeDetectionUsesBundledEngineInsteadOfLanguage() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        for (engine,lazy) in [("Electron Framework",true),("Chromium Embedded Framework",true),
                              ("CEF",true),("WebKit",false),("SwiftUI",false),("RustCore",false)] {
            let app=root.appendingPathComponent(engine+".app")
            try FileManager.default.createDirectory(at:app.appendingPathComponent("Contents/Frameworks/"+engine+".framework"),withIntermediateDirectories:true)
            XCTAssertEqual(appHasLazyWebAccessibility(bundleURL:app),lazy)
        }
    }
}
