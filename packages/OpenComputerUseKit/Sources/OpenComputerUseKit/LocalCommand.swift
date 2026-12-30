import Foundation

/// Finalized, single-turn instructions only. Never feed screen content to this parser.
enum LocalCommand: Equatable {
    case scroll(String)
    case halfPage(String)
    case button(String)
    case keyChord(String)
    case named(String)
    case stop
    case unclear

    static func classify(_ input: String) -> Self? {
        guard input.utf8.count <= 512,
              !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        var dutchQuestion = false
        var body = input.trimmingCharacters(in: .whitespaces)
        if let last = body.last, ".!?".contains(last) { body.removeLast() }
        for prefix in ["could you please ", "can you please ", "could you ", "can you ", "please ",
                       "kun je ", "kan je ", "wil je ", "graag "] where body.lowercased().hasPrefix(prefix) {
            dutchQuestion = ["kun je ", "kan je ", "wil je "].contains(prefix)
            body = String(body.dropFirst(prefix.count))
            break
        }
        if dutchQuestion {
            let question = body.lowercased()
            switch question {
            case "omhoog scrollen", "naar boven scrollen": return .scroll("up")
            case "omlaag scrollen", "naar beneden scrollen": return .scroll("down")
            default: break
            }
            if question.hasSuffix(" aan zetten") || question.hasSuffix(" uit zetten") {
                body = "zet " + body.dropLast(" zetten".count)
            } else if question.hasSuffix(" aanzetten") || question.hasSuffix(" uitzetten") {
                body = "zet " + body.dropLast("zetten".count)
            } else if question.hasPrefix("tabblad ") && (question.hasSuffix(" tonen") || question.hasSuffix(" openen")) {
                body = "open " + body.dropLast(question.hasSuffix(" tonen") ? 6 : 7)
            }
        }
        let lower = body.lowercased()
        if ["stop", "cancel", "annuleer", "stop nu", "stop now"].contains(lower) { return .stop }
        switch lower {
        case "scroll down half a page", "scroll half a page down", "scroll een halve pagina omlaag",
             "scroll een halve pagina naar beneden", "scrol een halve pagina omlaag": return .halfPage("down")
        case "scroll up half a page", "scroll half a page up", "scroll een halve pagina omhoog",
             "scroll een halve pagina naar boven", "scrol een halve pagina omhoog": return .halfPage("up")
        case "scroll down", "scroll one page down", "scroll down one page", "scroll omlaag",
             "scroll naar beneden", "scroll een pagina omlaag": return .scroll("down")
        case "scroll up", "scroll one page up", "scroll up one page", "scroll omhoog",
             "scroll naar boven", "scroll een pagina omhoog": return .scroll("up")
        // Instant navigation chords: exact phrases only, no model, no screenshot.
        case "next tab", "switch to next tab", "volgend tabblad": return .keyChord("cmd+shift+]")
        case "previous tab", "switch to previous tab", "vorig tabblad", "vorig tab": return .keyChord("cmd+shift+[")
        case "zoom in", "inzoomen": return .keyChord("cmd++")
        case "zoom out", "uitzoomen": return .keyChord("cmd+-")
        case "reset zoom", "actual size", "zoom resetten": return .keyChord("cmd+0")
        default: break
        }
        let words = Set(HandoffTool.words(lower))
        // Spoken shortcuts never guess the control language or synthesize a global media key.
        if ["play", "pause", "afspelen", "pauzeren"].contains(lower) { return .button(body) }
        if lower == "pauzeer" { return .button("Pauzeren") }
        if lower == "speel af" { return .button("Afspelen") }
        let buttons = ["klik op de knop ", "druk op de knop ", "klik op ", "druk op ",
                       "click the button ", "press the button ", "click on "]
        if let prefix = buttons.first(where: lower.hasPrefix) {
            let label = String(body.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            let allowed: Set<String> = ["details","show details","hide details","preview","show preview",
                "hide preview","play","pause","afspelen","pauzeren","toon details","verberg details",
                "voorbeeld","toon voorbeeld","verberg voorbeeld","zoom in","zoom out","inzoomen","uitzoomen"]
            guard allowed.contains(label.lowercased()) else { return .unclear }
            return .button(label)
        }
        if lower.hasPrefix("scroll ") || lower == "scroll" || words.contains("scrollen") { return .unclear }
        if lower.hasPrefix("do not scroll ") || lower.hasPrefix("don't scroll ") || lower.hasPrefix("niet scrollen") {
            return .unclear
        }
        let aliases = [("select the ", " tab", "switch to tab "), ("select tab ", "", "switch to tab "),
                       ("ga naar het tabblad ", "", "switch to tab "), ("toon het tabblad ", "", "switch to tab "),
                       ("toon tabblad ", "", "switch to tab "), ("selecteer tabblad ", "", "switch to tab "),
                       ("enable ", "", "turn on "), ("disable ", "", "turn off ")]
        for (prefix, suffix, verb) in aliases where lower.hasPrefix(prefix) && lower.hasSuffix(suffix) {
            guard body.count > prefix.count + suffix.count else { return .unclear }
            body = verb + body.dropFirst(prefix.count).dropLast(suffix.count)
            break
        }
        guard body != input,
              let proposal = CoreIntentProvider().propose(body) ?? SwitchPhraseProvider().propose(body) else { return nil }
        let forbidden = Set(["and", "then", "or", "not", "except", "unless", "if", "instead", "never",
                             "en", "dan", "of", "niet", "behalve", "als", "daarna", "nooit"])
        guard !proposal.label.isEmpty, words.isDisjoint(with: forbidden),
              !proposal.label.contains(where: { ",;!?".contains($0) }) else { return .unclear }
        return .named(body)
    }
}

/// A request can narrow the saved ceiling. A missing setting preserves existing installations.
enum HandoffInference: String, Sendable {
    case rules, text, auto

    static func resolve(_ requested: Any?, saved: String?) throws -> Self {
        let ceiling = saved.map { Self(rawValue: $0) ?? .rules } ?? .auto
        guard let requested else { return ceiling }
        guard let raw = requested as? String, let choice = Self(rawValue: raw) else {
            throw ComputerUseError.invalidArguments("inference must be rules, text or auto")
        }
        if ceiling == .rules || choice == .rules { return .rules }
        if ceiling == .text || choice == .text { return .text }
        return .auto
    }
}
