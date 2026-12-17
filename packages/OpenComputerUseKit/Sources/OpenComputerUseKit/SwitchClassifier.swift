import Foundation

/// Fit a multinomial naive Bayes model and cosine centroids once, entirely in memory.
/// Only the surrounding instruction is classified. The host supplies the exact checked label.
enum SwitchClassifier {
    private static let examples = [
        ["please activate target", "make sure target is enabled", "could you turn target on",
         "please check target", "set target to enabled", "switch target on", "make target active",
         "target should be on", "enable target please", "activate target for me",
         "vink target aan", "kun je target inschakelen", "maak target actief",
         "target moet aan staan", "graag target aanzetten", "activeer target"],
        ["please deactivate target", "make sure target is disabled", "could you turn target off",
         "please uncheck target", "set target to disabled", "switch target off", "make target inactive",
         "target should be off", "disable target please", "deactivate target for me",
         "vink target uit", "kun je target uitschakelen", "maak target inactief",
         "target moet uit staan", "graag target uitzetten", "deactiveer target"]
    ]

    private struct Fit: Sendable {
        let counts: [[String: Int]]
        let vocabulary: Set<String>
        let totals: [Int]
        let norms: [Double]

        init() {
            let bags = examples.map { group in
                group.flatMap(HandoffTool.words).reduce(into: [String:Int]()) { $0[$1,default:0] += 1 }
            }
            counts = bags
            vocabulary = Set(bags.flatMap { $0.keys })
            totals = bags.map { $0.values.reduce(0,+) }
            norms = bags.map { sqrt(Double($0.values.reduce(0) { $0 + $1 * $1 })) }
        }

        func classify(_ words: [String]) -> (on: Bool, score: Double)? {
            guard words.count <= 10, words.filter({ $0 == "target" }).count == 1,
                  Set(words).isSubset(of: vocabulary), Set(words).count == words.count else { return nil }
            let cues = words.filter { (counts[0][$0] == nil) != (counts[1][$0] == nil) }
            guard cues.count == 1, let cue = cues.first else { return nil }
            // Inspection questions and incomplete modality are not assignments.
            if ["is","should","moet","be","staan","sure"].contains(where: words.contains) {
                guard words.starts(with:["make","sure","target","is"]) ||
                      words.starts(with:["target","should","be"]) ||
                      words.starts(with:["target","moet"]) else { return nil }
            }
            if ["on","off","aan","uit"].contains(cue) {
                guard words.contains(where: ["turn","switch","vink","should","moet"].contains),
                      let slot = words.firstIndex(of:"target"), words[slot...].contains(cue) else { return nil }
            }
            if ["enabled","disabled","active","inactive","actief","inactief"].contains(cue) {
                guard words.contains("make") || words.contains("maak") || words.contains("set") else { return nil }
            }
            // Reject incomplete or contradictory fragments even when a cue is strong.
            if cue == "check" { return nil } // "check" also means inspect
            if ["activate","deactivate","enable","disable","uncheck","activeer","deactiveer"].contains(cue) {
                guard let verb = words.firstIndex(of:cue), words.dropFirst(verb+1).first == "target" else { return nil }
            }
            if ["aanzetten","uitzetten","inschakelen","uitschakelen"].contains(cue) {
                guard let slot = words.firstIndex(of:"target"), words.dropFirst(slot+1).first == cue else { return nil }
            }
            let likelihood = counts.indices.map { i in
                words.reduce(0.0) { sum, word in
                    sum + log((Double(counts[i][word,default:0]) + 0.05) /
                              (Double(totals[i]) + 0.05 * Double(vocabulary.count)))
                }
            }
            let cosine = counts.indices.map { i in
                Double(words.reduce(0) { $0 + counts[i][$1,default:0] }) / (norms[i] * sqrt(Double(words.count)))
            }
            let winner = likelihood[0] > likelihood[1] ? 0 : 1
            guard likelihood[winner] - likelihood[1-winner] >= log(9.0),
                  cosine[winner] - cosine[1-winner] > 0.005 else { return nil }
            let posterior = 1 / (1 + exp(likelihood[1-winner] - likelihood[winner]))
            return (winner == 0, posterior)
        }
    }

    private static let fit = Fit()

    static func propose(_ goal: String, checks: [DoneCheck.Condition]) -> IntentProposal? {
        guard goal.utf8.count <= 512, checks.count == 1, case .control(let target, _) = checks[0],
              !target.isEmpty, target.count <= 100, let range = goal.range(of:target,options:.caseInsensitive),
              goal[range.upperBound...].range(of:target,options:.caseInsensitive) == nil,
              range.lowerBound == goal.startIndex || goal[goal.index(before:range.lowerBound)] == " ",
              range.upperBound == goal.endIndex || " .!?".contains(goal[range.upperBound]) else { return nil }
        var masked = goal.replacingCharacters(in:range,with:"target").lowercased()
        if let end = masked.last, ".!?".contains(end) { masked.removeLast() }
        guard masked.allSatisfy({ $0.isLetter || $0 == " " }),
              let prediction = fit.classify(HandoffTool.words(masked)) else { return nil }
        return IntentProposal(operation: prediction.on ? .turnOn : .turnOff, label: target,
                              confidence: prediction.score, runnerUp: 1 - prediction.score)
    }
}
