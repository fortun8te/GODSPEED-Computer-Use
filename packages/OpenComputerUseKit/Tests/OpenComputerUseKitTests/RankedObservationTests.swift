import Foundation
import XCTest
@testable import OpenComputerUseKit

final class RankedObservationTests: XCTestCase {
    func testRevalidationAndSharedDeadline() {
        var proof = RankedObservation(now:10,deadline:16,maximum:3)
        XCTAssertEqual(proof.remaining(at:12.5),0.5)
        XCTAssertFalse(proof.accepts("A",now:{ 13 },read:{ XCTFail(); return "A" },capture:{ nil }))
        XCTAssertFalse(proof.accepts("A",now:{ 11 },read:{ "B" },capture:{ nil }))
        XCTAssertTrue(proof.accepts("A",now:{ 11 },read:{ "A" },capture:{ XCTFail(); return nil }))
        let pixels = Data("image".utf8)
        proof.recordImage(pixels.base64EncodedString())
        XCTAssertFalse(proof.accepts("A",now:{ 11 },read:{ "A" },capture:{ Data() }))
        XCTAssertTrue(proof.accepts("A",now:{ 11 },read:{ "A" },capture:{ pixels }))
        var clock = 11.0
        XCTAssertFalse(proof.accepts("A",now:{ clock },read:{ "A" },capture:{ clock=14; return pixels }))
    }

    func testStaleChoiceCannotDispatchOrRetry() {
        let request = HandoffTool.Request(app:"Example",goal:"Show sound settings",doneWhen:[.text("Output ready")],
                                          values:[],maxSteps:3,timeBudget:5)
        let state = "App=Example (pid 111)\nWindow: Settings\nWindow ID: 12\n8 button Sound"
        var reviews=0
        let deps = HandoffTool.Dependencies(readState:{ state },act:{ _,_ in
            XCTFail("stale dispatch")
            return .init(ok:false,message:"",delivery:.notSent)
        },choose:{ _,_,_,_,_ in ["a":0.95,"none":0.05] },
        check:{ HandoffTool.check(request.doneWhen,screen:$0) },replay:{ _ in nil },now:{ 0 },
        revalidateRanking:{ _ in reviews+=1; return false })
        let out = HandoffTool.run(request,deps)
        XCTAssertEqual(out.kind,.escalate)
        XCTAssertEqual(out.chooserCalls,1)
        XCTAssertEqual(reviews,1)
        XCTAssertEqual(out.modelActions,0)
        XCTAssertEqual(out.deliveryState,.notSent)
    }

    func testSelectedModelDoesNotWarmAnotherForHint() {
        Referee.resetReadinessForTesting()
        defer { Referee.resetReadinessForTesting() }
        XCTAssertFalse(Referee.helperReady(url:URL(string:"http://127.0.0.1:8765"),now:100,
            warm:{ _ in XCTFail("unnecessary warmup") },health:{ _ in ["selector":1,"loaded":["d1-4"]] }))
    }
}
