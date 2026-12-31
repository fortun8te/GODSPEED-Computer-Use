import Foundation

/// Classifies only the text surrounding the caller's checked target. The two
/// classes separate tab navigation from requests to inspect a tab.
enum TabSelectionClassifier {
    private static let navigation = [
        "take me to target tab", "take me to tab target", "bring up target tab",
        "jump to target tab", "jump to tab target", "head to target tab",
        "navigate to target tab", "navigate to tab target", "show me target tab",
        "put me on target tab", "ga naar tab target", "spring naar tabblad target",
        "breng me naar tabblad target", "naar tabblad target springen", "me naar tabblad target brengen", "laat tabblad target zien",
        "laat me tabblad target zien", "wissel naar tabblad target"
    ].map(HandoffTool.words)

    private static let inspection = [
        "show me where target tab is", "show me if target tab is selected",
        "tell me about target tab", "find target tab", "check target tab",
        "is target tab selected", "is tab target open", "where is target tab",
        "laat me weten waar tabblad target is", "is tabblad target geselecteerd",
        "zoek tabblad target", "waar staat tabblad target"
    ].map(HandoffTool.words)

    private static let wrappers = ["could you please ", "can you please ", "could you ", "can you ",
                                   "would you ", "please ", "kun je ", "kan je ", "wil je ", "graag "]
    private static let fillers: Set<String> = ["the", "het", "de", "please", "graag", "even", "me", "mij"]
    private static let equivalentWords = ["hop": "jump", "head": "jump", "navigate": "jump",
                                          "switchen": "wissel", "tab": "tabblad"]
    private static let vocabulary = Set(navigation.flatMap { $0 } + inspection.flatMap { $0 })
        .union(fillers).union(equivalentWords.keys)

    static func propose(_ goal: String, checks: [DoneCheck.Condition]) -> IntentProposal? {
        guard goal.utf8.count <= 512, checks.count == 1, case .control(let target, .selected) = checks[0],
              HandoffTool.safeTabLabel(target), !HandoffTool.words(target).contains("target"),
              !goal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let range = goal.range(of: target, options: .caseInsensitive),
              goal[range.upperBound...].range(of: target, options: .caseInsensitive) == nil,
              range.lowerBound == goal.startIndex || " \"'“‘".contains(goal[goal.index(before: range.lowerBound)]),
              range.upperBound == goal.endIndex || " \"'”’.!?".contains(goal[range.upperBound]) else { return nil }
        var masked = goal.replacingCharacters(in: range, with: "target").lowercased()
            .trimmingCharacters(in: .whitespaces)
        if let wrapper = wrappers.first(where: masked.hasPrefix) { masked.removeFirst(wrapper.count) }
        if let last = masked.last, ".!?".contains(last) { masked.removeLast() }
        for quoted in ["\"target\"", "'target'", "“target”", "‘target’"] {
            masked = masked.replacingOccurrences(of: quoted, with: "target")
        }
        guard masked.allSatisfy({ $0.isLetter || $0 == " " }) else { return nil }
        let words = HandoffTool.words(masked)
        guard words.count <= 12, words.filter({ $0 == "target" }).count == 1,
              Set(words).count == words.count, Set(words).isSubset(of: vocabulary),
              words.filter({ $0 == "tab" || $0 == "tabblad" }).count == 1 else { return nil }
        let score = similarity(words, to: navigation)
        let runnerUp = similarity(words, to: inspection)
        guard score >= 0.9, score - runnerUp >= 0.2 else { return nil }
        return .init(operation: .tab, label: target, confidence: score, runnerUp: runnerUp)
    }

    private static func similarity(_ words: [String], to examples: [[String]]) -> Double {
        func core(_ phrase: [String]) -> [String] {
            phrase.filter { !fillers.contains($0) }.map { equivalentWords[$0] ?? $0 }
        }
        let inputCore = core(words)
        return examples.map { example in
            let exampleCore = core(example)
            if inputCore == exampleCore {
                // Lexical fillers can move without changing the ordered intent.
                return words == example ? 1 : 0.95
            }
            // Penalize structural differences even if many individual words overlap.
            let shared = zip(inputCore, exampleCore).filter { $0.0 == $0.1 }.count
            return 0.9 * Double(shared) / Double(max(inputCore.count, exampleCore.count))
        }.max() ?? 0
    }
}
