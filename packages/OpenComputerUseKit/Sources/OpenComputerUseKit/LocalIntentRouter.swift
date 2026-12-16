import Foundation

/// Input is a bounded instruction, never a screenshot, UI tree, history or tool handle.
/// This is an in-process interface for reviewed code, not a sandbox for downloaded plugins.
protocol LocalIntentProvider: Sendable {
    var revision: String { get }
    func propose(_ goal: String) -> IntentProposal?
}

struct IntentProposal: Equatable, Sendable {
    enum Operation: String, Sendable { case tab, turnOn, turnOff }
    let operation: Operation
    let label: String
    var confidence: Double = 1
    var runnerUp: Double = 0

    var tabLabel: String? { operation == .tab ? label : nil }
}

/// The established grammar remains the first choice and the rollback path.
struct CoreIntentProvider: LocalIntentProvider {
    let revision = "core-v1"
    func propose(_ input: String) -> IntentProposal? {
        let lower = input.lowercased()
        let english = lower.hasPrefix("turn on ") || lower.hasPrefix("turn off ")
        let dutch = lower.hasPrefix("zet ") && (lower.hasSuffix(" aan") || lower.hasSuffix(" uit"))
        if english || dutch {
            let on = english ? lower.hasPrefix("turn on ") : lower.hasSuffix(" aan")
            let name = english ? input.dropFirst(on ? 8 : 9) : input.dropFirst(4).dropLast(4)
            return .init(operation: on ? .turnOn : .turnOff, label: name.trimmingCharacters(in: .whitespaces))
        }
        let templates = [("switch to the ", " tab"), ("switch to ", " tab"),
                         ("go to the ", " tab"), ("go to ", " tab"),
                         ("open the ", " tab"), ("open ", " tab"),
                         ("switch to tab ", ""), ("ga naar tabblad ", ""),
                         ("open het tabblad ", ""), ("open tabblad ", "")]
        for (prefix, suffix) in templates where lower.hasPrefix(prefix) && lower.hasSuffix(suffix)
            && input.count >= prefix.count + suffix.count {
            var name = input.dropFirst(prefix.count).dropLast(suffix.count)
                .trimmingCharacters(in: .whitespaces)
            if name.count > 2, name.first == "\"", name.last == name.first {
                name = String(name.dropFirst().dropLast())
            }
            return .init(operation: .tab, label: name)
        }
        return nil
    }
}

/// A second provider to exercise integration without any inference or new permissions.
struct SwitchPhraseProvider: LocalIntentProvider {
    let revision = "switch-phrases-v1"
    func propose(_ goal: String) -> IntentProposal? {
        let lower = goal.lowercased()
        let forms: [(String, String, IntentProposal.Operation)] = [
            ("switch on ", "", .turnOn), ("switch off ", "", .turnOff),
            ("set ", " to on", .turnOn), ("set ", " to off", .turnOff),
            ("schakel ", " in", .turnOn), ("schakel ", " uit", .turnOff)
        ]
        for (prefix, suffix, operation) in forms where lower.hasPrefix(prefix) && lower.hasSuffix(suffix)
            && goal.count > prefix.count + suffix.count {
            let label = goal.dropFirst(prefix.count).dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            return .init(operation: operation, label: label)
        }
        return nil
    }
}

enum LocalIntentRouter {
    enum Mode: String { case off, shadow, enabled }

    static func route(_ goal: String, mode: Mode, provider: any LocalIntentProvider,
                      count: (String) -> Void = { _ in }) -> IntentProposal? {
        let input = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseline = CoreIntentProvider().propose(input)
        guard mode != .off, !input.isEmpty, input.utf8.count <= 512,
              !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return baseline }
        guard let proposal = provider.propose(input) else {
            count("intent_abstained")
            return baseline
        }
        // A provider cannot override the core, invent a target, or introduce a
        // new operation. Only checked switch assignments can use this extension.
        guard (0...1).contains(proposal.confidence), (0...1).contains(proposal.runnerUp),
              proposal.confidence >= 0.9, proposal.confidence - proposal.runnerUp >= 0.2,
              proposal.operation != .tab, !proposal.label.isEmpty, proposal.label.count <= 100,
              input.contains(proposal.label) else {
            count("intent_rejected")
            return baseline
        }
        if let baseline {
            count(baseline.operation == proposal.operation && baseline.label == proposal.label
                  ? "intent_agreement" : "intent_conflict")
            return baseline
        }
        count(mode == .shadow ? "intent_shadow_only" : "intent_extension")
        return mode == .enabled ? proposal : nil
    }
}
