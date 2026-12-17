import Foundation

/// `done_when` on a batch: conditions the batch's result must meet for the goal to count as reached.
/// They are checked directly (file system, state text, browser URL), so a verified goal needs no model.
///
/// Accepted forms (one object, or a list of them):
/// - `{"file_exists": "~/Desktop/out.pdf"}`
/// - `{"text": "Message sent"}`: appears in the final observation
/// - `{"field": "Volume", "equals": "40"}`: a state line for that label has `= 40`
/// - `{"url_contains": "/thanks"}`
/// - `{"gone": "Loading"}`: no state line mentions that label any more
enum DoneCheck {
    static let clippedFieldNote = "[field preview clipped]"

    enum Condition: Equatable {
        case fileExists(String)
        case text(String)
        case field(label: String, equals: String)
        case urlContains(String)
        case gone(String)
        case control(label: String, state: NativeControlState.Predicate)
        case appeared(String)
        case disappeared(String)
        case fieldChanged(label: String, equals: String)
        case urlChanged(String)
        case fileChanged(String)

        var needsTemporalScreen: Bool {
            switch self {
            case .appeared, .disappeared, .fieldChanged: return true
            default: return false
            }
        }

        var needsTemporalURL: Bool {
            if case .urlChanged = self { return true }
            return false
        }

        var requiresBaseline: Bool {
            if case .fileChanged = self { return true }
            return needsTemporalScreen || needsTemporalURL
        }

        /// Capture a pre-action observation for presence checks too, so a value that
        /// becomes true during the batch can be reported as verified rather than weak.
        var needsVerificationBaseline: Bool {
            switch self {
            case .fileExists, .text, .field, .gone, .urlContains, .control: return true
            default: return requiresBaseline
            }
        }

        var needsVerificationScreen: Bool {
            switch self {
            case .text, .field, .gone, .appeared, .disappeared, .fieldChanged, .control: return true
            default: return false
            }
        }

        var needsVerificationURL: Bool {
            switch self {
            case .urlContains, .urlChanged: return true
            default: return false
            }
        }

        var arguments: [String: String] {
            switch self {
            case .fileExists(let path): return ["file_exists": path]
            case .text(let text): return ["text": text]
            case .field(let label, let value): return ["field": label, "equals": value]
            case .urlContains(let part): return ["url_contains": part]
            case .gone(let label): return ["gone": label]
            case .control(let label, let state): return ["control": label, "state": state.rawValue]
            case .appeared(let text): return ["appeared": text]
            case .disappeared(let text): return ["disappeared": text]
            case .fieldChanged(let label, let value): return ["field": label, "equals": value, "since_start": "changed"]
            case .urlChanged(let url): return ["url_changed": url]
            case .fileChanged(let path): return ["file_changed": path]
            }
        }

        var summary: String {
            switch self {
            case .fileExists(let path): return "file \(path) exists"
            case .text(let text): return "\"\(text)\" is on screen"
            case .field(let label, let value): return "\(label) = \(value)"
            case .urlContains(let part): return "the page URL contains \(part)"
            case .gone(let label): return "\(label) is gone"
            case .control(let label, let state): return "\(label) is \(state.rawValue)"
            case .appeared(let text): return "\"\(text)\" appeared"
            case .disappeared(let text): return "\"\(text)\" disappeared"
            case .fieldChanged(let label, let value): return "\(label) changed to \(value)"
            case .urlChanged(let url): return "the address changed to \(url)"
            case .fileChanged(let path): return "file \(path) was created or changed"
            }
        }
    }

    /// What the state and the page showed when the conditions were checked.
    struct Evidence {
        /// The final observed state. Nil when the final read could not be used.
        var screenText: String?
        /// The current page URL, when the batch drove the browser (fetched lazily by the caller).
        var pageURL: () -> String?
        var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
        var supportsAbsence = true
        var observedFields: [Field]? = nil
        /// The exact predicates already checked against an independent source.
        var directlyVerified: [Condition] = []
    }

    enum Result: Equatable {
        case verified(met: [String])
        case weak(met: [String])
        case missing(unmet: [String])
    }

    /// Parses the `done_when` argument. Nil or missing means no conditions. Any malformed entry throws.
    /// Spellings models use for done_when keys, mapped to the real key.
    static let keyAliases: [String: String] = [
        "contains": "text", "on_screen": "text", "visible": "text", "shows": "text", "screen_contains": "text",
        "url": "url_contains", "url_includes": "url_contains", "url_has": "url_contains",
        "file": "file_exists", "exists": "file_exists", "path_exists": "file_exists",
        "absent": "gone", "not_visible": "gone", "disappears": "gone", "not_on_screen": "gone",
        "is": "equals", "value": "equals",
    ]

    static func parse(_ raw: Any?) throws -> [Condition] {
        guard let raw, !(raw is NSNull) else { return [] }
        let entries: [Any]
        if let list = raw as? [Any] {
            entries = list
        } else {
            entries = [raw]
        }
        guard entries.count <= 8 else {
            throw ComputerUseError.invalidArguments("done_when allows at most 8 conditions")
        }
        let result = try entries.flatMap { entry -> [Condition] in
            guard let supplied = entry as? [String: Any] else {
                throw ComputerUseError.invalidArguments(
                    "done_when needs check objects. For a replacement, use set_value and check {\"field\":\"Field label\",\"equals\":\"exact value\",\"since_start\":\"changed\"}. Other examples are {\"text\": \"Message sent\"} or {\"file_exists\": \"~/x.pdf\"}"
                )
            }
            // Validate every member, including aliases. A malformed second predicate must
            // never turn a two-part success condition into a much easier single check.
            let supported: Set<String> = ["appeared", "disappeared", "url_changed", "file_changed", "file_exists",
                                          "text", "field", "equals", "since_start", "url_contains", "gone", "control", "state"]
            var object: [String: Any] = [:]
            for (rawKey, value) in supplied {
                let key = Self.keyAliases[rawKey] ?? rawKey
                guard supported.contains(key) else {
                    throw ComputerUseError.invalidArguments("Unknown done_when condition. Use text, control and state, field and equals, appeared, disappeared, gone, file_exists, file_changed, url_contains or url_changed.")
                }
                if key == "equals" {
                    guard value is String || (value as? NSNumber)?.doubleValue.isFinite == true else {
                        throw ComputerUseError.invalidArguments("done_when equals must be a scalar field value.")
                    }
                } else {
                    guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !text.utf8.contains(0) else {
                        throw ComputerUseError.invalidArguments("done_when \(key) needs a nonempty string.")
                    }
                }
                if let previous = object[key], "\(previous)" != "\(value)" {
                    throw ComputerUseError.invalidArguments("Conflicting aliases for done_when \(key). Use separate check objects.")
                }
                object[key] = value
            }
            if object["equals"] != nil, object["field"] == nil {
                throw ComputerUseError.invalidArguments("done_when equals requires a field name.")
            }
            var conditions: [Condition] = []
            if object["control"] != nil || object["state"] != nil {
                guard let label = object["control"] as? String,
                      let rawState = object["state"] as? String,
                      let state = NativeControlState.Predicate(rawValue: rawState) else {
                    throw ComputerUseError.invalidArguments("Use control with state enabled, disabled, checked, unchecked, selected or unselected.")
                }
                conditions.append(.control(label: label, state: state))
            }
            // `since_start` turns `field` + `equals` into a transition check, so the field is not a plain match too.
            var fieldIsTransition = false
            if let mode = object["since_start"] {
                guard mode as? String == "changed", let label = object["field"] as? String, !label.isEmpty,
                      let value = object["equals"], !(value is NSNull) else {
                    throw ComputerUseError.invalidArguments("done_when since_start: changed needs field and equals")
                }
                conditions.append(.fieldChanged(label: label, equals: "\(value)"))
                fieldIsTransition = true
            }
            if let text = object["appeared"] as? String, !text.isEmpty { conditions.append(.appeared(text)) }
            if let text = object["disappeared"] as? String, !text.isEmpty { conditions.append(.disappeared(text)) }
            if let url = object["url_changed"] as? String, !url.isEmpty { conditions.append(.urlChanged(url)) }
            if let path = object["file_changed"] as? String, !path.isEmpty {
                conditions.append(.fileChanged((path as NSString).expandingTildeInPath))
            }
            if let path = object["file_exists"] as? String, !path.isEmpty {
                conditions.append(.fileExists((path as NSString).expandingTildeInPath))
            }
            if let text = object["text"] as? String, !text.isEmpty {
                conditions.append(.text(text))
            }
            if !fieldIsTransition, let label = object["field"] as? String, !label.isEmpty {
                guard let value = object["equals"], !(value is NSNull) else {
                    throw ComputerUseError.invalidArguments("done_when field '\(label)' needs an equals value")
                }
                conditions.append(.field(label: label, equals: "\(value)"))
            }
            if let part = object["url_contains"] as? String, !part.isEmpty {
                conditions.append(.urlContains(part))
            }
            if let label = object["gone"] as? String, !label.isEmpty {
                conditions.append(.gone(label))
            }
            guard !conditions.isEmpty else {
                throw ComputerUseError.invalidArguments(
                    "done_when entry needs one of: file_changed, appeared, disappeared, url_changed, file_exists, text, field + equals, url_contains, gone"
                )
            }
            return conditions
        }
        guard result.count <= 8 else {
            throw ComputerUseError.invalidArguments("done_when allows at most 8 conditions across all objects")
        }
        return result
    }

    /// A final-state match is weak evidence unless it became true during the batch (see
    /// BatchCompletion.confirmsTransition). Transition checks verify directly.
    static func check(_ conditions: [Condition], evidence: Evidence, baseline: BatchCompletion? = nil,
                      after: BatchCompletion.Observation? = nil) -> Result {
        var met: [String] = []
        var unmet: [String] = []
        // Strong when every met check either is a transition check or became true during the batch.
        var allStrong = true
        var fetchedURL: String?
        var didFetchURL = false
        for condition in conditions {
            if !condition.requiresBaseline, evidence.directlyVerified.contains(condition) {
                met.append(condition.summary)
                if baseline?.confirmsTransition(condition, after: after) != true { allStrong = false }
                continue
            }
            let ok: Bool
            switch condition {
            case .fileExists(let path):
                ok = evidence.fileExists(path)
            case .text(let text):
                ok = evidence.screenText.map {
                    textMatches($0, text, observedFields: evidence.observedFields)
                } ?? false
            case .field(let label, let value):
                if normalizedFieldLabel(label) == "edit field",
                   let screen = evidence.screenText, BatchTool.calculatorDisplay(screen) != nil {
                    ok = fieldEquals(screen, label: label, value: value)
                } else if let fields = evidence.observedFields {
                    ok = uniqueFieldValue(fields, label: label).map { fieldValuesEqual($0, value) } ?? false
                } else {
                    ok = evidence.screenText.map { fieldEquals($0, label: label, value: value) } ?? false
                }
            case .urlContains(let part):
                if !didFetchURL {
                    fetchedURL = evidence.pageURL()
                    didFetchURL = true
                }
                ok = fetchedURL.map { contains($0, part) } ?? false
            case .control(let label, let state):
                // Text that happens to say "checked" is not a native accessibility property.
                ok = baseline?.before?.target == after?.target
                    && after?.control(label)?.matches(state) == true
            case .gone(let label):
                ok = evidence.supportsAbsence && (evidence.screenText.map {
                    supportsAbsenceCheck($0) && !linesMention($0, label: label)
                } ?? false)
            case .appeared, .disappeared, .fieldChanged, .urlChanged, .fileChanged:
                ok = baseline?.meets(condition, after: after) == true
            }
            if ok {
                met.append(condition.summary)
                if !condition.requiresBaseline, baseline?.confirmsTransition(condition, after: after) != true {
                    allStrong = false
                }
            } else {
                unmet.append(condition.summary)
            }
        }
        if !unmet.isEmpty { return .missing(unmet: unmet) }
        return allStrong ? .verified(met: met) : .weak(met: met)
    }

    /// The one line the batch reply adds: "Done: verified (...)" or "Not done yet: (...)".
    static func line(for result: Result) -> String {
        switch result {
        case .verified(let met):
            return "Done: verified (\(met.joined(separator: "; ")))"
        case .weak(let met):
            return "Weak evidence: \(met.joined(separator: ", ")). Check the result before reporting completion."
        case .missing(let unmet):
            return "Not done yet: (\(unmet.joined(separator: "; ")) not confirmed)"
        }
    }

    /// Verifies only conditions with an independent source. Missing or
    /// ambiguous evidence goes through the normal recovery observation.
    static func directCompletion(
        _ conditions: [Condition],
        baseline: BatchCompletion? = nil, target: BatchCompletion.Target? = nil,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        fieldValue: (String) -> String?
    ) -> Result? {
        guard !conditions.isEmpty, conditions.allSatisfy({
            switch $0 {
            case .fileExists, .field: return true
            default: return false
            }
        }) else { return nil }
        var fields: [Field] = []
        let hasField = conditions.contains { if case .field = $0 { return true }; return false }
        if hasField, let original = baseline?.before?.target, target != original { return nil }
        for condition in conditions {
            switch condition {
            case .fileExists(let path):
                guard fileExists(path) else { return nil }
            case .field(let label, let expected):
                guard let actual = fieldValue(label), fieldValuesEqual(actual, expected) else { return nil }
                fields.append(.init(label: label, value: actual))
            default: return nil
            }
        }
        let after = target.map { BatchCompletion.Observation(target: $0, screen: nil, canProveAbsence: true, observedFields: fields) }
        let met = conditions.map(\.summary)
        return conditions.allSatisfy { baseline?.confirmsTransition($0, after: after) == true }
            ? .verified(met: met) : .weak(met: met)
    }

    static func supportsAbsenceCheck(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Browser snapshots cap both controls and text. A missing label in that reply does not
        // establish its absence from the page.
        guard !text.hasPrefix("Page:") else { return false }
        return !text.split(separator: "\n").contains { line in
            let content = line.drop(while: \.isWhitespace)
            return content.hasPrefix("[Accessibility tree truncated:")
                || content.hasPrefix("[Compact batch:")
                || content.hasPrefix("Note: this window is covered")
                || content.hasPrefix("…(")
                || content.hasPrefix("Note: this window is covered or on another Space")
                || content == SnapshotObservationOptions.accessibilityOmittedNote
        }
    }

    /// Whether `text` is a state line or page text that mentions `label`, case-insensitively.
    static func linesMention(_ text: String, label: String) -> Bool {
        let needle = label.lowercased()
        return text.lowercased().split(separator: "\n").contains { $0.contains(needle) }
    }

    static func textMatches(_ screen: String, _ text: String, observedFields: [Field]? = nil) -> Bool {
        if isPlainNumber(text) {
            // Keypad buttons and history can contain the requested number before equals.
            if screen.hasPrefix("App=com.apple.calculator (") {
                guard let display = BatchTool.calculatorDisplay(screen) else { return false }
                let wanted = text.trimmingCharacters(in: .whitespaces)
                return display.input == wanted || !numberReadings(display.input)
                    .isDisjoint(with: numberReadings(wanted, conventions: 1))
            }
            return containsNumber(screen, text)
        }
        if contains(screen, text) || containsLabeledNumber(screen, text) { return true }
        // The rendered tree escapes newlines. Live fields distinguish a line
        // break from the two literal characters backslash and n.
        return text.contains("\n") && observedFields?.contains { field in
            field.value.map { contains($0, text) } == true
        } == true
    }

    static func normalizedFieldLabel(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    static func uniqueFieldValue(_ fields: [Field], label: String) -> String? {
        let wanted = normalizedFieldLabel(label)
        guard !wanted.isEmpty else { return nil }
        let matches = fields.filter { normalizedFieldLabel($0.label) == wanted }
        return matches.count == 1 ? matches[0].value : nil
    }

    struct Field: Sendable {
        let label: String
        let value: String?
    }

    static func exactFieldValue(_ screen: String, label: String) -> String? {
        guard supportsAbsenceCheck(screen) else { return nil }
        if normalizedFieldLabel(label) == "edit field", let display = BatchTool.calculatorDisplay(screen) {
            return display.input
        }
        return uniqueFieldValue(HandoffTool.parseControls(screen).compactMap(nativeField), label: label)
    }

    static func nativeField(_ control: HandoffTool.Control) -> Field? {
        guard HandoffTool.fieldRoles.contains(control.role) || control.role == "secure text field" else { return nil }
        let value = control.value.flatMap { value in
            value.count >= defaultTextLimit && value.hasSuffix("...") ? nil : value
        }
        return Field(label: control.label, value: control.role == "secure text field" ? nil : value)
    }

    static func fieldEquals(_ text: String, label: String, value: String) -> Bool {
        guard let actual = exactFieldValue(text, label: label) else { return false }
        if normalizedFieldLabel(label) == "edit field", BatchTool.calculatorDisplay(text) != nil {
            return actual == value.trimmingCharacters(in: .whitespaces)
        }
        return fieldValuesEqual(actual, value)
    }

    static func fieldValuesEqual(_ actual: String, _ expected: String) -> Bool {
        actual.trimmingCharacters(in: .whitespaces).lowercased()
            == expected.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A plain number like "1641" or "0.25" also matches how the Mac's region writes it on screen:
    /// "1.641", "1,641", "1 641" or "0,25". Only whole numbers on screen count, so "16,41" never matches "1641".
    static func isPlainNumber(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces)
            .range(of: #"^[-−]?\d+([.,'\x{00A0}\x{202F}]\d+)*$"#, options: .regularExpression) != nil
    }

    static func containsNumber(_ haystack: String, _ needle: String) -> Bool {
        let trimmed = needle.trimmingCharacters(in: .whitespaces)
        guard isPlainNumber(trimmed) else { return false }
        // The agent writes numbers the English way ("0.25"), so read the target only that way.
        let wanted = numberReadings(trimmed, conventions: 1)
        // Not one number ("19.11.2026", "192.168.1.1", "0,25"): match the text as written, digit-bounded.
        guard !wanted.isEmpty else { return contains(haystack, trimmed) }
        // Space grouping counts only as the no-break spaces macOS uses ("1 641"), not a plain space ("Step 1 641").
        let patterns = [
            #"(?<!\d)(?<!\d[.,'])(?:(?<![\w])[-−])?\d+(?:[.,'\x{00A0}\x{202F}]\d+)*(?!\d)"#,
        ]
        // State lines start with an element number ("12 button 9") and name the window ("Window ID: 12573").
        // Those are not on-screen numbers: "12" must not be met by element 12.
        let visible = haystack
            .replacingOccurrences(of: #"(?m)^[ \t]*\d+(?= )"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^Window ID: \d+.*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?mi)^App=.*\(pid \d+\)[ \t]*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?mi)^(?:CGWindowID|window_id|pid)[ \t]*[:=][ \t]*\d+[ \t]*$"#, with: "", options: .regularExpression)
        let ns = visible as NSString
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: visible, range: NSRange(location: 0, length: ns.length)) {
                if !numberReadings(ns.substring(with: match.range)).isDisjoint(with: wanted) { return true }
            }
        }
        return false
    }

    /// "Edit field 6958" is also met by "Edit field 6.958" (the region's grouping): text ending in a plain number
    /// matches when the words before it appear on screen followed by that number as the region writes it.
    static func containsLabeledNumber(_ haystack: String, _ needle: String) -> Bool {
        let trimmed = needle.trimmingCharacters(in: .whitespaces)
        guard let match = trimmed.range(of: #"\s[-−]?\d+(?:[.,]\d+)*$"#, options: .regularExpression) else { return false }
        let prefix = String(trimmed[..<match.lowerBound])
        let number = String(trimmed[match]).trimmingCharacters(in: .whitespaces)
        guard !prefix.isEmpty, prefix.last?.isNumber == false, isPlainNumber(number) else { return false }
        let wanted = numberReadings(number, conventions: 1)
        guard !wanted.isEmpty else { return false }
        let pattern = NSRegularExpression.escapedPattern(for: prefix)
            + #"[ \t\x{00A0}]+([-−]?\d+(?:[.,'\x{00A0}\x{202F}]\d+)*)(?!\d)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return false }
        let ns = haystack as NSString
        for found in regex.matches(in: haystack, range: NSRange(location: 0, length: ns.length)) {
            if !numberReadings(ns.substring(with: found.range(at: 1))).isDisjoint(with: wanted) { return true }
        }
        return false
    }

    /// Every value a written number can mean, as a canonical "-1234.5" string, trying both
    /// dot-decimal and comma-decimal conventions. Grouping must be in threes to count as grouping.
    static func numberReadings(_ raw: String, conventions: Int = 2) -> Set<String> {
        var text = raw.replacingOccurrences(of: "−", with: "-")
        let negative = text.hasPrefix("-")
        if negative { text.removeFirst() }
        var readings = Set<String>()
        for (group, decimal) in [(Set<Character>([",", "'", " ", "\u{00A0}", "\u{202F}"]), Character(".")),
                                 (Set<Character>([".", "'", " ", "\u{00A0}", "\u{202F}"]), Character(","))].prefix(conventions) {
            var intPart = text
            var fraction = ""
            if let last = text.lastIndex(of: decimal) {
                intPart = String(text[..<last])
                fraction = String(text[text.index(after: last)...])
                guard !fraction.isEmpty, fraction.allSatisfy(\.isNumber) else { continue }
            }
            let groups = intPart.split(omittingEmptySubsequences: false, whereSeparator: { group.contains($0) })
            guard !groups.isEmpty, groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { continue }
            if groups.count > 1 {
                // A localized thousands group has no leading zero: "0.125" is a decimal.
                guard groups[0].count <= 3, groups[0].first != "0",
                      groups.dropFirst().allSatisfy({ $0.count == 3 }) else { continue }
            }
            // Leading zeros stay significant: "05" is not "5".
            let digits = groups.joined()
            let frac = fraction.reversed().drop(while: { $0 == "0" }).reversed()
            let value = String(digits) + (frac.isEmpty ? "" : "." + String(frac))
            readings.insert((negative && value != "0" ? "-" : "") + value)
        }
        return readings
    }

    /// Case-insensitive. A target that starts or ends with a digit must not run into more digits on screen:
    /// "Edit field 12" is not met by "Edit field 120".
    static func contains(_ haystack: String, _ needle: String) -> Bool {
        guard let first = needle.first, let last = needle.last, first.isNumber || last.isNumber else {
            return haystack.range(of: needle, options: .caseInsensitive) != nil
        }
        let pattern = (first.isNumber ? #"(?<![0-9])"# : "")
            + NSRegularExpression.escapedPattern(for: needle)
            + (last.isNumber ? #"(?![0-9]|[.,'\x{00A0}\x{202F}][0-9])"# : "")
        return haystack.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Stuck rules that decide without the model. Pure: the caller supplies the counts it already tracks.
enum StuckRules {
    /// A same step failing in this many batches in a row is stuck.
    static let repeatedFailureLimit = 2

    /// The one line to add when a rule decides "stuck", or nil.
    static func line(repeatedFailures: Int, failedStep: String?, appLookedIdentical: Bool) -> String? {
        if repeatedFailures >= repeatedFailureLimit, let failedStep {
            return "Stuck: \(failedStep) has failed \(repeatedFailures) batches in a row. Change approach instead of retrying it."
        }
        if appLookedIdentical {
            return "Stuck: the app looks exactly as it did after your previous batch. If these steps should have changed the screen, do not repeat them: pick a different element, use a label, or query for it. If they change nothing you can see (copy, a shortcut), carry on."
        }
        return nil
    }
}

/// The short summary the referee reads instead of raw screen text.
enum RefereeSummary {
    // The helper clips Python strings by Unicode code point.
    static func clip(_ text: String, to limit: Int) -> String {
        String(text.unicodeScalars.prefix(max(0, limit)))
    }
    static let changeLimit = 600

    /// Whether the state has a sheet or dialog open (its role is the second word of a state line).
    static func dialogOpen(in stateText: String) -> Bool {
        stateText.split(separator: "\n").contains { line in
            var words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if let first = words.first, first.allSatisfy(\.isNumber) { words.removeFirst() }
            guard let role = words.first else { return false }
            return role == "sheet" || role == "dialog" || role == "alert"
        }
    }

    /// Goal, each step with its result, repeated-failure count, screen change, dialog and changed lines.
    static func build(
        goal: String,
        steps: [(step: String, result: String)],
        repeatedFailures: Int,
        screenChanged: Bool,
        dialogOpen: Bool,
        changes: String?,
        screen: String? = nil,
        maxCharacters: Int = 1_200
    ) -> String {
        guard maxCharacters > 0 else { return "" }
        let header = "Goal: \(clip(goal, to: maxCharacters / 4))\nSteps:"
        let status = "\nRepeated failures: \(repeatedFailures)\nScreen changed: \(screenChanged ? "yes" : "no")\nDialog or sheet open: \(dialogOpen ? "yes" : "no")"
        let screenBlock = screen.flatMap { $0.isEmpty ? nil : "\nScreen:\n" + clip($0, to: maxCharacters / 2) } ?? ""
        let changeHeader = "\nChanges:\n"
        let room = maxCharacters - (header + status + screenBlock + changeHeader).unicodeScalars.count
        guard room > 0 else { return clip(screenBlock.isEmpty ? header + status : screenBlock, to: maxCharacters) }

        let changeText = changes.flatMap { $0.isEmpty ? nil : $0 } ?? "(none)"
        let fullChanges = clip(changeText, to: changeLimit)
        let fullHistory = steps.enumerated().map { "\n\($0.offset + 1). \($0.element.step): \($0.element.result)" }.joined()
        if fullHistory.unicodeScalars.count + fullChanges.unicodeScalars.count <= room {
            return header + fullHistory + status + changeHeader + fullChanges + screenBlock
        }
        let excerpt = clip(changeText, to: min(changeLimit, max(0, room / 3)))
        var history: [String] = []
        var remaining = room - excerpt.unicodeScalars.count
        for (index, step) in steps.enumerated().reversed() {
            guard remaining > 1 else { break }
            let line = "\n\(index + 1). \(step.step): \(step.result)"
            let length = line.unicodeScalars.count
            if length > remaining {
                if history.isEmpty { history.append(clip(line, to: remaining)) }
                break
            }
            history.append(line)
            remaining -= length
        }
        return header + history.reversed().joined() + status + changeHeader + excerpt + screenBlock
    }

    static let screenLineLimit = 12
    static let screenCharacterLimit = 480

    /// The window line and up to `screenLineLimit` element lines of a state, without indentation, write
    /// markers, secondary actions or scroll furniture.
    static func screen(from stateText: String) -> String {
        if stateText.hasPrefix("Page:") { return browserScreen(from: stateText) }
        var window: String?
        var kept: [String] = []
        var used = 0
        for raw in stateText.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("App=") || line.hasPrefix("[w=") { continue }
            if line.hasPrefix("Window:") {
                if window == nil { window = line }
                continue
            }
            if line.contains("ruler marker") || line.contains("scroll bar") || line.hasSuffix(" ruler") { continue }
            if let range = line.range(of: ", Secondary Actions:") { line = String(line[..<range.lowerBound]) }
            line = line.replacingOccurrences(of: #", w:[a-z]+\)"#, with: ")", options: .regularExpression)
            line = line.replacingOccurrences(of: #" \(w:[a-z]+\)"#, with: "", options: .regularExpression)
            guard line.contains(where: \.isLetter) else { continue }
            if kept.count >= screenLineLimit || used + line.count > screenCharacterLimit { break }
            kept.append(line)
            used += line.count + 1
        }
        return ([window].compactMap { $0 } + kept).joined(separator: "\n")
    }

    private static func browserScreen(from stateText: String) -> String {
        let lines = stateText.split(separator: "\n")
        // Headings are often where the website displays final confirmation. Keep
        // them even when the page lists many controls ahead of its visible text.
        let body = lines.dropFirst().filter {
            $0 != "Controls:" && $0 != "Text:" && !$0.hasPrefix("(")
        }
        let important = body.filter {
            $0.hasPrefix("# ") || $0.contains(" [focused") || $0.contains("disabled]")
                || $0.contains("[disabled") || $0.contains("selected]")
        }
        var output = [String(lines[0].prefix(120))]
        var seen = Set<Substring>()
        var remaining = screenCharacterLimit - output[0].count
        for line in important + body {
            guard output.count < screenLineLimit, remaining > 1 else { break }
            guard seen.insert(line).inserted else { continue }
            let excerpt = String(line.prefix(min(120, remaining - 1)))
            output.append(excerpt)
            remaining -= excerpt.count + 1
        }
        return output.joined(separator: "\n")
    }

}
