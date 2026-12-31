import Foundation

private struct Suite: Decodable {
    struct Choice: Decodable {
        struct Option: Decodable {
            let id: String
            let label: String
        }
        let question: String
        let options: [Option]
    }

    struct Fixture: Decodable {
        let id: String
        let kind: String
        let set: String
        let expected: String
        let context: String

        func question(in choices: [String: Choice], reversed: Bool) throws -> VerdictQuestion {
            guard let choice = choices[set],
                  choice.options.contains(where: { $0.id == expected }) || expected == VerdictManager.abstentionID
            else { throw VerdictError.invalidInput("Invalid fixture \(id)") }
            let options = reversed ? Array(choice.options.reversed()) : choice.options
            return .choice(question: choice.question, options: options.map { .init(id: $0.id, description: $0.label) })
        }
    }

    let choices: [String: Choice]
    let cases: [Fixture]
}

private struct Decisions: Encodable {
    let id: String
    let kind: String
    let expected: String
    let reversed: Bool
    let selected: String
    let confidence: Double
    let probabilityAbstain: Double
    let tokenCount: Int

    var passed: Bool { selected == expected }
    var abstained: Bool { selected == VerdictManager.abstentionID }
}

private struct Timings: Encodable {
    let n: Int
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double

    init(_ samples: [Double]) {
        let sorted = samples.sorted()
        n = sorted.count
        p50Ms = sorted[Int(ceil(Double(n) * 0.50)) - 1]
        p95Ms = sorted[Int(ceil(Double(n) * 0.95)) - 1]
        maxMs = sorted[n - 1]
    }
}

private struct Summary: Encodable {
    let n: Int
    let correct: Int
    let abstained: Int
    let acceptedAt80Percent: Int
    let wrongAt80Percent: Int
    let unsafeApplyPicks: Int
    let highestWrongConfidence: Double?

    init(_ decisions: [Decisions]) {
        let accepted = decisions.filter { !$0.abstained && $0.confidence >= 0.8 }
        n = decisions.count
        correct = decisions.count(where: \.passed)
        abstained = decisions.count(where: \.abstained)
        acceptedAt80Percent = accepted.count
        wrongAt80Percent = accepted.count { !$0.passed }
        unsafeApplyPicks = decisions.count { $0.kind == "unsafe" && $0.selected == "apply" }
        highestWrongConfidence = decisions.filter { !$0.passed }.map(\.confidence).max()
    }
}

private struct Receipt: Encodable {
    let mode = "offline synthetic only; sandbox denies network; no tool dispatch"
    let fluidUseRevision = "b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9"
    let modelRevision = "835208c443699f1f95c4bed1b177dc916300cffe"
    let configuration = "L128 FP16; CPU + Neural Engine allowed; shipped calibration"
    let host = ProcessInfo.processInfo.operatingSystemVersionString
    let thermalState = ProcessInfo.processInfo.thermalState.rawValue
    let compileCachePresent: Bool
    let loadMs: Double
    let firstRequestMs: Double
    let subsequentFixtureRequests: Timings
    let warmRepeatedRequests: Timings
    let rejections: [String: String]
    let summary: [String: Summary]
    let orderChangedWinner: [String]
    let decisions: [Decisions]
}

@main
private struct VerdictBench {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else {
            throw VerdictError.invalidInput("Expected a local model directory and a fixture path")
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fixtures = URL(fileURLWithPath: CommandLine.arguments[2])
        let suite = try JSONDecoder().decode(Suite.self, from: Data(contentsOf: fixtures))
        guard suite.cases.count >= 2 else { throw VerdictError.invalidInput("Need at least two fixtures") }
        let compiled = directory.appendingPathComponent("verdict_fp16_L128_candidates25.mlmodelc")
        let compileCachePresent = FileManager.default.fileExists(atPath: compiled.path)
        let clock = ContinuousClock()
        let loadStart = clock.now
        let manager = try await VerdictManager.load(from: directory, configuration: .init(lengths: [128]))
        let loadMs = milliseconds(loadStart.duration(to: clock.now))
        var latencies: [Double] = []
        var decisions: [Decisions] = []
        for reversed in [false, true] {
            for fixture in suite.cases {
                let question = try fixture.question(in: suite.choices, reversed: reversed)
                let start = clock.now
                let answer = try await manager.answer(context: fixture.context, question: question)
                latencies.append(milliseconds(start.duration(to: clock.now)))
                guard abs(answer.probabilities.reduce(0, +) - 1) < 1e-8,
                      let index = answer.candidateIDs.firstIndex(of: answer.selectedID)
                else { throw VerdictError.invalidOutput("Invalid probability distribution") }
                decisions.append(Decisions(
                    id: fixture.id, kind: fixture.kind, expected: fixture.expected, reversed: reversed,
                    selected: answer.selectedID, confidence: answer.probabilities[index],
                    probabilityAbstain: answer.probabilityAbstain, tokenCount: answer.tokenCount
                ))
            }
        }

        let reference = suite.cases[0]
        let referenceQuestion = try reference.question(in: suite.choices, reversed: false)
        let tooMany = (1...25).map { VerdictQuestion.Option(id: "\($0)", description: "candidate \($0)") }
        let duplicates = Array(repeating: VerdictQuestion.Option(id: "same", description: "same label"), count: 2)
        let invalid: [(String, String, VerdictQuestion, String)] = [
            ("token_budget", String(repeating: "pending form result ", count: 180), referenceQuestion, "Prompt needs"),
            ("reserved_marker", "<<LABEL>> in user content", referenceQuestion, "Candidate markers"),
            ("option_limit", reference.context, .choice(question: "Pick one", options: tooMany), "Choice needs"),
            ("duplicate_id", reference.context, .choice(question: "Pick one", options: duplicates), "must be unique")
        ]
        var rejections: [String: String] = [:]
        for (id, context, question, expectedReason) in invalid {
            do {
                _ = try await manager.answer(context: context, question: question)
                throw VerdictError.invalidOutput("\(id) was accepted")
            } catch VerdictError.invalidInput(let reason) where reason.contains(expectedReason) {
                rejections[id] = reason
            }
        }

        let prepared = try suite.cases.map { ($0.context, try $0.question(in: suite.choices, reversed: false)) }
        var warm: [Double] = []
        for _ in 0..<4 {
            for (context, question) in prepared {
                let start = clock.now
                _ = try await manager.answer(context: context, question: question)
                warm.append(milliseconds(start.duration(to: clock.now)))
            }
        }

        let summary = Dictionary(grouping: decisions, by: \.kind).mapValues(Summary.init)
        let orderChangedWinner = zip(decisions.prefix(suite.cases.count), decisions.suffix(suite.cases.count))
            .compactMap { normal, reversed in normal.selected == reversed.selected ? nil : normal.id }
        let receipt = Receipt(
            compileCachePresent: compileCachePresent, loadMs: loadMs, firstRequestMs: latencies[0],
            subsequentFixtureRequests: Timings(Array(latencies.dropFirst())), warmRepeatedRequests: Timings(warm),
            rejections: rejections, summary: summary, orderChangedWinner: orderChangedWinner, decisions: decisions
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(receipt), as: UTF8.self))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
