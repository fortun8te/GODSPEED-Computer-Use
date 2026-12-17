import Foundation
import ImageIO
import XCTest
@testable import OpenComputerUseKit

final class VisualRouteReplayTests: XCTestCase {
    func testSlowScanCannotQueueOrFallThroughToModel() {
        let worker=LocalOCR.Worker()
        let release=DispatchSemaphore(value:0)
        defer { release.signal() }
        let start=ProcessInfo.processInfo.systemUptime
        XCTAssertNil(worker.read(deadline:start+0.05) {
            _ = release.wait(timeout:.now()+2)
            return []
        })
        XCTAssertNil(worker.read(deadline:start+1) { XCTFail("queued behind stale work"); return [] })
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-start,0.5)
        XCTAssertNil(VisionFallback.candidate(scan:{ _ in .unavailable },locate:{ XCTFail(); return .zero }))
    }

    func testOnePassPerImageAndQuality() {
        let page=LocalOCR.Page()
        let end=ProcessInfo.processInfo.systemUptime+2
        _=page.scan(label:"first",accurate:false,deadline:end) {
            [.init(text:"second",bounds:CGRect(x:0.1,y:0.1,width:0.2,height:0.2))]
        }
        guard case .point = page.scan(label:"second",accurate:false,deadline:end,recognize:{
            XCTFail("rescanned"); return nil
        }) else { return XCTFail("missed cached match") }
        guard case .missing = page.scan(label:"second",accurate:true,deadline:end,recognize:{ [] })
        else { return XCTFail("mixed levels") }
    }

    func testRecordedScreenWithoutAccessibility() throws {
        guard let path = ProcessInfo.processInfo.environment["GODSPEED_DEXTER_SCREEN"] else {
            throw XCTSkip("Supply Dexter's 1280x800 synthetic parity scene")
        }
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src,0,nil))
        XCTAssertEqual(image.width,1280)
        XCTAssertEqual(image.height,800)
        let detail = try XCTUnwrap(LocalWindowImage.searchDetail(image))
        let page = LocalOCR.Page()
        for label in ["Cancel","File","Submit","Missing destination"] {
            var fallback = false
            let start = ProcessInfo.processInfo.systemUptime
            let point = VisionFallback.candidate(scan:{ accurate in
                page.scan(label:label,accurate:accurate,deadline:start+8) {
                    LocalOCR.recognize(accurate ? detail : image,level:accurate ? .accurate : .fast)
                }
            }, locate:{ fallback = true; return nil })
            let ms = (ProcessInfo.processInfo.systemUptime-start)*1000
            let permitted = point.map { VisionFallback.allowsHit(candidate:$0,label:label,hitNames:[]) } ?? false
            let xy = point.map { CGPoint(x:$0.fraction.x*1280,y:$0.fraction.y*800) }
            print("VISUAL_ROUTE",label,xy as Any,Int(ms),fallback,permitted)
            if let xy {
                let targets = ["Cancel":CGRect(x:300,y:600,width:160,height:50),
                               "File":CGRect(x:0,y:0,width:45,height:26),
                               "Submit":CGRect(x:840,y:600,width:160,height:50)]
                XCTAssertEqual(targets[label]?.contains(xy),true)
            }
            if label == "Missing destination" || label == "Submit" { XCTAssertFalse(permitted) }
        }
    }
}
