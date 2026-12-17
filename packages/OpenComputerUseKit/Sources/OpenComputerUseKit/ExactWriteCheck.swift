import CryptoKit
import Foundation

/// The size of a field value and a digest that only this process can reproduce. A receipt can show
/// that two values differ without making a short value (a PIN, a name) guessable from its hash.
struct ValueDigest: Equatable, Sendable {
    let length: Int
    let hash: String

    private static let key = SymmetricKey(size: .bits256)

    init(_ text: String) {
        length = text.utf16.count
        let code = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: Self.key)
        hash = code.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    var metadata: [String: Any] { ["length": length, "hash": hash] }
}

enum WriteMode: String, Sendable {
    /// The field must hold exactly the new text afterwards.
    case replace
    /// The text goes in at the caret or over the selection; the rest of the field stays.
    case insert
}

/// What one text write left in the field. `delivered` says input reached the app; `verified` says a
/// fresh read of the whole live value equals the intended result. Neither field carries the text.
struct TextWriteReport: Equatable, Sendable {
    enum Relation: String, Sendable {
        case exact
        /// The new text sits after content that should have been replaced.
        case appended
        case prepended
        /// The new text is inside other content.
        case merged
        case unchanged
        case different
        case unreadable
    }

    let mode: WriteMode
    let delivered: Bool
    let verified: Bool
    let relation: Relation
    let prior: ValueDigest?
    let expected: ValueDigest?
    let observed: ValueDigest?
    /// UTF-16 length of the text that was written.
    var typed = 0
    /// The values matched only after leading and trailing whitespace was ignored.
    var normalized = false

    var metadata: [String: Any] {
        var fields: [String: Any] = [
            "mode": mode.rawValue, "delivered": delivered, "verified": verified, "relation": relation.rawValue,
        ]
        if normalized { fields["normalized"] = true }
        fields["prior"] = prior?.metadata
        fields["expected"] = expected?.metadata
        fields["observed"] = observed?.metadata
        return fields
    }

    /// A replace that landed in a field which already held text, and kept it.
    var keptPriorText: Bool { relation == .appended || relation == .prepended || relation == .merged }

    /// An insert went into a field that already held text and left that text in place. Callers say so,
    /// because a task that meant "replace" reads as done when only the new text is checked for presence.
    var addedToExisting: Bool {
        mode == .insert && (prior?.length ?? 0) > 0 && (observed?.length ?? 0) > typed
    }

    var addedToExistingNote: String? {
        guard addedToExisting, let prior else { return nil }
        return "Added to the \(prior.length) characters already in the field; they were kept. "
            + "To replace the whole value use set_value, or type_text with replace: true."
    }
}

/// A write reached the app and the field does not hold the requested value. The keys were sent, so the
/// caller must read the field before doing anything else; sending the same text again would add to it.
struct WriteVerificationFailure: LocalizedError {
    let tool: String
    let report: TextWriteReport

    var errorDescription: String? {
        let expected = report.expected?.length ?? 0
        let observed = report.observed?.length ?? 0
        let what: String
        switch report.relation {
        case .appended: what = "the new text was added after text that was already there"
        case .prepended: what = "the new text was added before text that was already there"
        case .merged: what = "the new text was inserted into text that was already there"
        case .unchanged: what = "the field still holds its earlier text"
        default: what = "the field holds different text"
        }
        return "verification_failed: \(tool) was delivered, but \(what) (expected \(expected) characters, the field holds \(observed)). "
            + "Do not send it again. Read the field, then set its whole value with set_value or select its text first."
    }
}

enum ExactWriteCheck {
    enum Editable: Sendable {
        case editable
        case readOnly
        case disabled
        /// A password field: written, never read back.
        case secure
        /// No readable focused field. The write proceeds as before and is not verified.
        case unknown
    }

    enum Tolerance: Sendable {
        /// UTF-16 identical.
        case exact
        /// Identical once leading and trailing whitespace and newlines are ignored. For editors that
        /// cannot take a direct value and report a trailing newline of their own. Never hides kept text.
        case outerWhitespace
    }

    static func matches(_ expected: String, _ observed: String, tolerance: Tolerance) -> (matched: Bool, normalized: Bool) {
        if expected.utf16.elementsEqual(observed.utf16) { return (true, false) }
        guard tolerance == .outerWhitespace else { return (false, false) }
        let trimmed = (expected.trimmingCharacters(in: .whitespacesAndNewlines), observed.trimmingCharacters(in: .whitespacesAndNewlines))
        return (trimmed.0.utf16.elementsEqual(trimmed.1.utf16), true)
    }

    /// The full value a write should leave. Nil when an insert's starting text or caret cannot be read.
    static func expectedValue(mode: WriteMode, before: String?, selection: CFRange?, text: String) -> String? {
        switch mode {
        case .replace: return text
        case .insert:
            guard let before, let selection else { return nil }
            return typedTextReplacement(value: before, selection: selection, text: text)?.value
        }
    }

    static func relation(expected: String?, observed: String?, before: String?, text: String) -> TextWriteReport.Relation {
        guard let observed else { return .unreadable }
        if let expected, expected.utf16.elementsEqual(observed.utf16) { return .exact }
        if let before, before.utf16.elementsEqual(observed.utf16) { return .unchanged }
        guard !text.isEmpty, observed.utf16.count > text.utf16.count else { return .different }
        if observed.hasSuffix(text) { return .appended }
        if observed.hasPrefix(text) { return .prepended }
        return observed.contains(text) ? .merged : .different
    }

    /// Reads the field, writes, then compares the whole live value with the intended one.
    ///
    /// - A read-only or disabled field is refused before any input.
    /// - `replace` that leaves anything but the new text throws `WriteVerificationFailure`.
    /// - `insert` is verified when the starting text and caret were readable; a field that reformats
    ///   what is typed is reported as delivered and not verified, never as a failure.
    /// - No read is retried by writing again.
    static func run(
        tool: String = "type_text",
        mode: WriteMode,
        text: String,
        tolerance: Tolerance = .exact,
        editable: () -> Editable,
        readValue: () -> String?,
        readSelection: () -> CFRange? = { nil },
        deliver: () throws -> Void,
        validate: () throws -> Void = {},
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws -> TextWriteReport {
        let state = editable()
        switch state {
        case .readOnly: throw ComputerUseError.notSent("The focused field is read-only, so nothing was sent.")
        case .disabled: throw ComputerUseError.notSent("The focused field is disabled, so nothing was sent.")
        case .editable, .secure, .unknown: break
        }
        let readable = state == .editable
        let before = readable ? readValue() : nil
        let selection = readable && mode == .insert ? readSelection() : nil
        let expected = expectedValue(mode: mode, before: before, selection: selection, text: text)

        try deliver()

        func report(_ observed: String?, verified: Bool, normalized: Bool = false) -> TextWriteReport {
            TextWriteReport(
                mode: mode, delivered: true, verified: verified,
                relation: verified ? .exact
                    : (readable ? relation(expected: expected, observed: observed, before: before, text: text) : .unreadable),
                prior: before.map(ValueDigest.init), expected: readable ? expected.map(ValueDigest.init) : nil,
                observed: observed.map(ValueDigest.init), typed: text.utf16.count, normalized: normalized)
        }
        guard readable else { return report(nil, verified: false) }
        // A late UI update gets a short wait. An insert into a field that reformats its text waits less.
        let window: TimeInterval = mode == .replace ? 0.6 : (expected == nil ? 0 : 0.2)
        let deadline = now() + min(window, max(0, RequestDeadline.remaining ?? window))
        var observed: String?
        let verifyStarted = ProcessInfo.processInfo.systemUptime
        defer {
            ToolTelemetry.current?.add(ToolTelemetry.Stage.verify.rawValue,
                                       (ProcessInfo.processInfo.systemUptime - verifyStarted) * 1_000)
        }
        while true {
            try validate()
            observed = readValue()
            if let expected, let observed {
                let match = matches(expected, observed, tolerance: tolerance)
                if match.matched { return report(observed, verified: true, normalized: match.normalized) }
            }
            let remaining = deadline - now()
            guard remaining > 0 else { break }
            sleep(min(0.05, remaining))
        }
        let result = report(observed, verified: false)
        if mode == .replace, observed != nil { throw WriteVerificationFailure(tool: tool, report: result) }
        return result
    }
}
