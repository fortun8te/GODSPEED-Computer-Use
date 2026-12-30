import Foundation
import ImageIO

/// Privacy is applied to the outgoing copy only. Local checks always see the original evidence.
enum PrivateEvidence {
    private static let marker = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z])(?:pass(?:word|code|phrase)|wachtwoord|toegangscode|api[ _-]?key|access[ _-]?token|refresh[ _-]?token|auth[ _-]?token|client[ _-]?secret|private[ _-]?key|one[ _-]?time[ _-]?(?:code|password)|verification[ _-]?code|verificatiecode|otp|2fa|cvv|cvc|bearer|secure text field)(?![a-z])"#)
    private static let credential = try! NSRegularExpression(pattern:
        #"(?i)\b(?:sk-(?:proj-)?|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|AIza)[a-z0-9_-]{8,}|\beyJ[\w-]{6,}\.[\w-]{6,}\.[\w-]{4,}"#)

    private static func has(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func card(_ text: String) -> Bool {
        guard text.utf8.count >= 13 else { return false }
        return LearningScrubber.cardPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { hit in
            guard let range = Range(hit.range, in: text) else { return false }
            return LearningScrubber.isLuhn(String(text[range].filter { $0.isASCII && $0.isNumber }))
        }
    }

    static func requiresMask(_ text: String) -> Bool {
        has(marker, text) || has(credential, text) || card(text)
    }

    static func containsSensitive(_ object: Any, depth: Int = 0) -> Bool {
        guard depth < 32 else { return true }
        if let value = object as? String { return requiresMask(value) }
        if let row = object as? [String: Any] {
            return row.contains { requiresMask($0.key) || containsSensitive($0.value, depth: depth + 1) }
        }
        if let list = object as? [Any] { return list.contains { containsSensitive($0, depth: depth + 1) } }
        if let value = object as? NSNumber { return card(value.stringValue) }
        return false
    }

    static func maskLines(_ text: String) -> String {
        guard requiresMask(text) else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map {
            let line = String($0)
            return requiresMask(line) ? LearningScrubber.redacted : line
        }.joined(separator: "\n")
    }

    /// Page previews repeat page text in the reply's metadata, so they get the same masking as the reply.
    static func maskPages(_ pages: [[String: Any]]) -> [[String: Any]] {
        pages.map { page in page.mapValues { ($0 as? String).map(maskLines) ?? $0 } }
    }

    private static let imageScanner = LocalOCR.Worker()

    /// For a pixel-only read, a missing AX tree cannot be interpreted as a clean screen.
    static func imageOnlyAllowed(_ data: Data) -> Bool {
        let cutoff = ProcessInfo.processInfo.systemUptime + min(1.5, BrowserCallBudget.activeRemaining ?? 1.5)
        let recognized = imageScanner.read(deadline: cutoff, waits: true) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return LocalOCR.recognize(image, level: .fast)
        }
        guard let recognized else { return false }
        return !requiresMask(recognized.map { $0.text }.joined(separator: " "))
    }

    static func presented(_ result: ToolCallResult) -> ToolCallResult {
        guard result.content.contains(where: {
            guard let text = $0.dictionary["text"] as? String else { return false }
            return requiresMask(text)
        }) else { return result }
        let content = result.content.map { item -> ToolResultContentItem in
            if item.dictionary["type"] as? String == "image" { return .text("Image withheld for privacy.") }
            guard let text = item.dictionary["text"] as? String else { return item }
            return .text(maskLines(text))
        }
        return result.replacingContent(content)
    }

    static func queryRow(_ row: [String: Any]) -> [String: Any] {
        guard containsSensitive(row) else { return row }
        var result = row.filter { ["index", "role", "bounds", "hits"].contains($0.key) }
        result["redacted"] = true
        return result
    }
}
