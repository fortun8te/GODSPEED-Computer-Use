import Foundation
import XCTest
@testable import OpenComputerUseKit

/// Shadow mode is evidence only: these tests pin the endpoint rules, the host's thresholds, the memory
/// bounds and the content-free row. No network: every transport here is a closure.
final class ShadowEvaluationTests: XCTestCase {
    private let primary = URL(string: "http://127.0.0.1:8765")!

    private func env(url: String = "http://127.0.0.1:8766", name: String = "qwen-next.1",
                     revision: String = "Rev_2026-12") -> [String: String] {
        ["OPEN_COMPUTER_USE_SHADOW_URL": url, "OPEN_COMPUTER_USE_SHADOW_NAME": name,
         "OPEN_COMPUTER_USE_SHADOW_REVISION": revision]
    }

    private var provider: ShadowProvider { ShadowProvider.configured(environment: env(), primary: primary)! }

    private func body(_ ids: [String] = ["a", "b"]) -> [String: Any] {
        ["goal": "g", "done_when": "d", "history": "", "screen": "s", "options": ids.map { ["id": $0, "text": "t" + $0] }]
    }

    private func capture(_ ids: [String] = ["a", "b"], probs: [String: Double] = ["a": 0.9, "b": 0.05, "none": 0.05],
                         at time: TimeInterval = 100, handoff: String = "h1", body custom: [String: Any]? = nil) -> ShadowCapture {
        ShadowCapture(body: custom ?? body(ids), primaryProbabilities: probs, primaryModel: "ranker-v3",
                      optionIDs: ids, capturedAt: time, handoff: handoff)
    }

    private func flush(_ evaluator: ShadowEvaluator, provider: ShadowProvider?, at time: TimeInterval = 101,
                       reply: ShadowReply = .answer(["probs": ["a": 0.9, "b": 0.05, "none": 0.05]]),
                       sent: inout [URL]) -> [ShadowComparison] {
        var rows: [ShadowComparison] = []
        var urls: [URL] = []
        evaluator.flush(provider: provider, send: { url, _, timeout in
            XCTAssertEqual(timeout, 3)
            urls.append(url)
            return reply
        }, now: { time }, wall: { Date(timeIntervalSince1970: 1_800_000_000) }, log: { rows.append($0) })
        sent += urls
        return rows
    }

    // MARK: Provider

    func testProviderValidationMatrix() {
        let valid = ShadowProvider.configured(environment: env(), primary: primary)
        XCTAssertEqual(valid?.name, "qwen-next.1")
        XCTAssertEqual(valid?.revision, "Rev_2026-12")
        XCTAssertEqual(valid?.url, URL(string: "http://127.0.0.1:8766"))
        XCTAssertNotNil(ShadowProvider.configured(environment: env(url: "http://localhost:9000"), primary: nil))
        XCTAssertNotNil(ShadowProvider.configured(environment: env(url: "http://[::1]:9000"), primary: primary))

        let refused: [(String, [String: String])] = [
            ("non-loopback", env(url: "http://192.168.1.5:8766")),
            ("public host", env(url: "http://example.com:8766")),
            ("https", env(url: "https://127.0.0.1:8766")),
            ("same endpoint", env(url: "http://127.0.0.1:8765")),
            ("same port other loopback name", env(url: "http://localhost:8765")),
            ("credentials", env(url: "http://user:pw@127.0.0.1:8766")),
            ("user only", env(url: "http://user@127.0.0.1:8766")),
            ("query", env(url: "http://127.0.0.1:8766?x=1")),
            ("fragment", env(url: "http://127.0.0.1:8766#f")),
            ("port zero", env(url: "http://127.0.0.1:0")),
            ("port too big", env(url: "http://127.0.0.1:70000")),
            ("bad name upper", env(name: "Qwen")),
            ("bad name space", env(name: "qwen next")),
            ("name too long", env(name: String(repeating: "a", count: 49))),
            ("empty name", env(name: "")),
            ("bad revision", env(revision: "rev/1")),
            ("revision too long", env(revision: String(repeating: "r", count: 65))),
            ("not a url", env(url: "::::")),
        ]
        for (label, environment) in refused {
            XCTAssertNil(ShadowProvider.configured(environment: environment, primary: primary), label)
        }
        for key in env().keys {
            var missing = env()
            missing[key] = nil
            XCTAssertNil(ShadowProvider.configured(environment: missing, primary: primary), key)
        }
        XCTAssertNotNil(ShadowProvider.configured(environment: env(name: String(repeating: "a", count: 48),
                                                                   revision: String(repeating: "R", count: 64)), primary: primary))
    }

    // MARK: Decide and agreement

    func testDecideThresholds() {
        XCTAssertEqual(ShadowEvaluation.decide(["a": 0.70, "b": 0.35, "none": 0]), "a")
        XCTAssertEqual(ShadowEvaluation.decide(["a": 0.85, "b": 0.50, "none": 0]), "a")
        XCTAssertEqual(ShadowEvaluation.decide(["a": 0.6999, "b": 0.0, "none": 0]), "none")
        XCTAssertEqual(ShadowEvaluation.decide(["a": 0.85, "b": 0.5001, "none": 0]), "none")
        XCTAssertEqual(ShadowEvaluation.decide(["a": 0.05, "none": 0.95]), "none")
        XCTAssertEqual(ShadowEvaluation.decide([:]), "none")
        XCTAssertEqual(ShadowEvaluation.decide(["a": 0.9]), "a")
    }

    func testAgreement() {
        let ids = ["a", "b"]
        let actA: ShadowReply = .answer(["probs": ["a": 0.9, "b": 0.05, "none": 0.05], "model": "x"])
        let actB: ShadowReply = .answer(["probs": ["a": 0.05, "b": 0.9, "none": 0.05]])
        let none: ShadowReply = .answer(["probs": ["a": 0.1, "b": 0.1, "none": 0.8]])
        let primaryA = ["a": 0.9, "b": 0.05, "none": 0.05]
        let primaryNone = ["a": 0.4, "b": 0.3, "none": 0.3]

        var result = ShadowEvaluation.compare(primary: primaryA, reply: actA, optionIDs: ids)
        XCTAssertEqual(result.choice, "act"); XCTAssertEqual(result.primary, "act"); XCTAssertTrue(result.agree)
        result = ShadowEvaluation.compare(primary: primaryNone, reply: none, optionIDs: ids)
        XCTAssertEqual(result.choice, "none"); XCTAssertEqual(result.primary, "none"); XCTAssertTrue(result.agree)
        result = ShadowEvaluation.compare(primary: primaryA, reply: none, optionIDs: ids)
        XCTAssertEqual(result.choice, "none"); XCTAssertFalse(result.agree)
        result = ShadowEvaluation.compare(primary: primaryNone, reply: actA, optionIDs: ids)
        XCTAssertEqual(result.choice, "act"); XCTAssertFalse(result.agree)
        result = ShadowEvaluation.compare(primary: primaryA, reply: actB, optionIDs: ids)
        XCTAssertEqual(result.choice, "act"); XCTAssertFalse(result.agree, "both act but on different ids")
    }

    func testReplyClassification() {
        let ids = ["a", "b"]
        let primaryNone = ["a": 0.1, "b": 0.1, "none": 0.8]
        func choice(_ reply: ShadowReply) -> (String, Bool) {
            let result = ShadowEvaluation.compare(primary: primaryNone, reply: reply, optionIDs: ids)
            return (result.choice, result.agree)
        }
        XCTAssertEqual(choice(.answer(["probs": ["a": 0.1, "b": 0.1, "none": 0.8]])).0, "none")
        XCTAssertEqual(choice(.answer(["probs": ["a": 0.1, "none": 0.9]])).0, "invalid", "missing option id")
        XCTAssertEqual(choice(.answer(["probs": ["a": 0.1, "b": 0.9]])).0, "invalid", "missing none")
        XCTAssertEqual(choice(.answer(["probs": ["a": 1.5, "b": 0.1, "none": 0.1]])).0, "invalid", "out of range")
        XCTAssertEqual(choice(.answer(["probs": ["a": true, "b": 0.1, "none": 0.1]])).0, "invalid", "bool is not a number")
        XCTAssertEqual(choice(.answer([:])).0, "invalid")
        XCTAssertEqual(choice(.none).0, "timeout")
        XCTAssertEqual(choice(.busy).0, "busy")
        XCTAssertFalse(choice(.none).1, "a timeout never agrees, even with a primary none")
        XCTAssertFalse(choice(.busy).1)
        XCTAssertFalse(choice(.answer([:])).1)
    }

    // MARK: Bounds

    func testPerHandoffAndPendingCaps() {
        let evaluator = ShadowEvaluator()
        for _ in 0..<5 { evaluator.capture(capture(handoff: "one")) }
        XCTAssertEqual(evaluator.counters.captured, 4)
        XCTAssertEqual(evaluator.counters.dropped, 1, "the fifth capture of one handoff is dropped")
        for handoff in ["two", "three", "four"] { for _ in 0..<4 { evaluator.capture(capture(handoff: handoff)) } }
        XCTAssertEqual(evaluator.counters.captured, 16)
        evaluator.capture(capture(handoff: "five"))
        XCTAssertEqual(evaluator.counters.captured, 16)
        XCTAssertEqual(evaluator.counters.dropped, 2, "the seventeenth pending capture is dropped")
    }

    func testImageBodyIsNeverCaptured() {
        let evaluator = ShadowEvaluator()
        var withImage = body()
        withImage["image_base64"] = "AAAA"
        evaluator.capture(capture(body: withImage))
        var nested = body()
        nested["extra"] = ["image_base64": "AAAA"]
        evaluator.capture(capture(body: nested))
        XCTAssertEqual(evaluator.counters, ShadowCounters(captured: 0, dropped: 2, replayed: 0, expired: 0))
        var sent: [URL] = []
        XCTAssertTrue(flush(evaluator, provider: provider, sent: &sent).isEmpty)
        XCTAssertTrue(sent.isEmpty)
    }

    func testExpiredCapturesAreDroppedAtFlush() {
        let evaluator = ShadowEvaluator()
        evaluator.capture(capture(at: 100))
        evaluator.capture(capture(at: 125))
        var sent: [URL] = []
        let rows = flush(evaluator, provider: provider, at: 131, sent: &sent)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(evaluator.counters.expired, 1)
        XCTAssertEqual(evaluator.counters.replayed, 1)
    }

    // MARK: Flush

    func testFlushClearsMemory() {
        let evaluator = ShadowEvaluator()
        evaluator.capture(capture())
        evaluator.capture(capture(["c"], probs: ["c": 0.2, "none": 0.8]))
        var sent: [URL] = []
        let rows = flush(evaluator, provider: provider, sent: &sent)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(sent, Array(repeating: URL(string: "http://127.0.0.1:8766/choose")!, count: 2))
        XCTAssertEqual(rows[0].primaryChoice, "act"); XCTAssertEqual(rows[0].shadowChoice, "act"); XCTAssertTrue(rows[0].agree)
        XCTAssertEqual(rows[1].shadowChoice, "invalid", "reply lacks option c")
        XCTAssertEqual(rows[0].latencyMs, 0)
        XCTAssertEqual(rows[0].at, 1_800_000_000)
        sent = []
        XCTAssertTrue(flush(evaluator, provider: provider, sent: &sent).isEmpty)
        XCTAssertTrue(sent.isEmpty, "a second flush has nothing left to send")
    }

    func testNilProviderOnlyClears() {
        let evaluator = ShadowEvaluator()
        evaluator.capture(capture())
        var sent: [URL] = []
        XCTAssertTrue(flush(evaluator, provider: nil, sent: &sent).isEmpty)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(flush(evaluator, provider: provider, sent: &sent).isEmpty)
        XCTAssertTrue(sent.isEmpty, "captures were cleared, not kept for a later provider")
    }

    func testFlushOfOneHandoffLeavesOthers() {
        let evaluator = ShadowEvaluator()
        evaluator.capture(capture(handoff: "mine"))
        evaluator.capture(capture(handoff: "other"))
        var urls: [URL] = []
        evaluator.flush(provider: provider, handoff: "mine", send: { url, _, _ in urls.append(url); return .busy },
                        now: { 101 }, wall: { Date() }, log: { XCTAssertEqual($0.shadowChoice, "busy") })
        XCTAssertEqual(urls.count, 1)
        var sent: [URL] = []
        XCTAssertEqual(flush(evaluator, provider: provider, sent: &sent).count, 1)
    }

    func testLatencyIsMeasuredWithTheInjectedClock() {
        let evaluator = ShadowEvaluator()
        evaluator.capture(capture())
        var clock: TimeInterval = 101
        var rows: [ShadowComparison] = []
        evaluator.flush(provider: provider, send: { _, _, _ in clock += 0.25; return .none },
                        now: { clock }, wall: { Date() }, log: { rows.append($0) })
        XCTAssertEqual(rows.first?.latencyMs, 250)
        XCTAssertEqual(rows.first?.shadowChoice, "timeout")
    }

    /// Rule 1: the API hands nothing back to the handoff path and capture never calls out.
    func testEvaluatorReturnsNothingToTheHandoffPath() {
        let evaluator = ShadowEvaluator()
        let captured: Void = evaluator.capture(capture())
        let flushed: Void = evaluator.flush(provider: provider, send: { _, _, _ in .busy }, now: { 101 },
                                            wall: { Date() }, log: { _ in })
        _ = (captured, flushed)
        XCTAssertEqual(evaluator.counters.replayed, 1)
    }

    // MARK: Content-free rows

    func testRowsAreContentFree() {
        let markers = ["GOALMARK", "SCREENMARK", "OPTTEXTMARK", "OPTIDMARK", "HISTMARK", "DONEMARK", "Safari", "example.org"]
        let ids = ["OPTIDMARK1", "OPTIDMARK2"]
        let marked: [String: Any] = [
            "goal": "GOALMARK open http://example.org in Safari", "done_when": "DONEMARK", "history": "HISTMARK",
            "screen": "SCREENMARK Safari window", "options": ids.map { ["id": $0, "text": "OPTTEXTMARK " + $0] },
        ]
        let evaluator = ShadowEvaluator()
        evaluator.capture(capture(ids, probs: ["OPTIDMARK1": 0.9, "OPTIDMARK2": 0.05, "none": 0.05], body: marked))
        evaluator.capture(ShadowCapture(body: marked, primaryProbabilities: ["none": 1, "OPTIDMARK1": 0, "OPTIDMARK2": 0],
                                        primaryModel: "GOALMARK model with spaces", optionIDs: ids, capturedAt: 100))
        var rows: [ShadowComparison] = []
        var sentBodies: [[String: Any]] = []
        evaluator.flush(provider: provider, send: { _, body, _ in
            sentBodies.append(body)
            return .answer(["probs": ["OPTIDMARK1": 0.9, "OPTIDMARK2": 0.05, "none": 0.05], "model": "SCREENMARK"])
        }, now: { 101 }, wall: { Date(timeIntervalSince1970: 1_800_000_000) }, log: { rows.append($0) })
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(sentBodies.count, 2, "the shadow sees the same text body")
        XCTAssertEqual(rows[1].primaryModel, "unknown")
        for row in rows {
            XCTAssertEqual(Set(row.row.keys), ShadowComparison.keys)
            let data = try! JSONSerialization.data(withJSONObject: row.row, options: [.sortedKeys])
            let text = String(decoding: data, as: UTF8.self)
            for marker in markers { XCTAssertFalse(text.contains(marker), "\(marker) leaked into \(text)") }
            XCTAssertFalse(text.contains("http"), "no URL in the row")
        }
    }

    // MARK: Transport

    func testTransportNeverSeesThePrimaryURL() {
        XCTAssertNil(ShadowProvider.configured(environment: env(url: primary.absoluteString), primary: primary))
        let evaluator = ShadowEvaluator()
        for index in 0..<4 { evaluator.capture(capture(at: 100 + Double(index))) }
        evaluator.flush(provider: provider, send: { url, _, _ in
            XCTAssertNotEqual(url.port, self.primary.port)
            XCTAssertFalse(url.absoluteString.hasPrefix(self.primary.absoluteString))
            return .none
        }, now: { 105 }, wall: { Date() }, log: { _ in })
        XCTAssertEqual(evaluator.counters.replayed, 4)
    }

    // MARK: ShadowLog

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shadow-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private let day = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 UTC

    func testLogWritesPrivateLine() throws {
        let directory = try temporaryDirectory()
        let row = ShadowComparison(provider: "p", revision: "r", primaryModel: "m", options: 2, primaryChoice: "act",
                                   shadowChoice: "none", agree: false, latencyMs: 12, at: 1_800_000_000).row
        XCTAssertTrue(ShadowLog.append(row, directory: directory, now: day))
        XCTAssertTrue(ShadowLog.append(row, directory: directory, now: day))
        let file = directory.appendingPathComponent("shadow/2027-01-15.jsonl")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("{\"agree\":false,\"at\":1800000000,"), "keys are sorted")
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(fileMode, 0o600)
        let folderMode = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int
        XCTAssertEqual(folderMode, 0o700)
    }

    func testLogRefusesSymlinkedFolder() throws {
        let directory = try temporaryDirectory()
        let elsewhere = directory.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("shadow"), withDestinationURL: elsewhere)
        XCTAssertFalse(ShadowLog.append(["agree": true], directory: directory, now: day))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])
    }

    func testLogRefusesSymlinkedFile() throws {
        let directory = try temporaryDirectory()
        let folder = directory.appendingPathComponent("shadow")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("target.txt")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("2027-01-15.jsonl"), withDestinationURL: target)
        XCTAssertFalse(ShadowLog.append(["agree": true], directory: directory, now: day))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep")
    }

    func testLogRefusesPastSizeCap() throws {
        let directory = try temporaryDirectory()
        let folder = directory.appendingPathComponent("shadow")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("2027-01-15.jsonl")
        try Data(count: ShadowLog.maximumBytes - 4).write(to: file)
        XCTAssertFalse(ShadowLog.append(["agree": true], directory: directory, now: day))
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
        XCTAssertEqual(size, ShadowLog.maximumBytes - 4)
    }
}
