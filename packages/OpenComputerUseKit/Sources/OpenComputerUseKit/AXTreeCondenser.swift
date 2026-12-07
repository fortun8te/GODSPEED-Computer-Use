import Foundation

/// Shrinks the rendered accessibility tree (GODSPEED's state text) before a model reads it.
///
/// Input is the compact text: one tab per tree level and lines such as `\t\t12 button Play`.
/// Every line the condenser keeps has its element index unchanged. Semantic compaction protects
/// controls and state; the optional hard output budget can omit them with an explicit cut notice.
///
/// Rules, each switchable in `Options`:
/// 1. `dropStructuralNoise`: an unlabeled container line (group, generic, section, scroll area,
///    splitter, layout area) with no text, traits or actions is removed. Its children move up one level.
/// 2. `collapseRuns`: a run of sibling rows, cells, list items or links with the same role and
///    indentation keeps its first `keepRuns` and last `keepLast` blocks. Removable middle blocks become
///    one `…(N more <role>s like these; use query to find one)` line. A block is kept when any of its
///    lines is protected. Fewer than two removable blocks means nothing is collapsed.
/// 3. `truncateText`: text lines longer than `maxTextLength` characters end in `…`.
/// 4. `dedupeText`: a text line with the same indentation and text as the text line directly before it is removed.
/// 5. Header lines (before the first tree line) are never changed.
/// 6. `dropHidden`: lines marked hidden or offscreen, and bare images or separators, go unless they hold state or an action.
/// 7. `maxDescriptionLength`, 8. `dropRepeatedProperties`: shorter lines. 1b. `unwrapSingleChild`: one-child wrappers go.
/// 9. `maxCharacters`: a total budget with a visible cut line. A run's removable middle is folded in separate
/// markers around any row that carries state (selected, checked, a value), and such a row is never folded.
enum AXTreeCondenser {
    struct Options: Equatable {
        /// Rule 1: remove unlabeled container lines and re-indent their children.
        var dropStructuralNoise = true
        /// Rule 2: collapse long runs of sibling rows, cells, list items and links.
        var collapseRuns = true
        /// Rule 2: sibling blocks kept at the start of a run.
        var keepRuns = 6
        /// Rule 2: sibling blocks kept at the end of a run.
        var keepLast = 2
        /// Rule 3: truncate long text lines.
        var truncateText = true
        /// Rule 3: maximum characters of text kept before `…`.
        var maxTextLength = 160
        /// Rule 4: remove consecutive duplicate text lines.
        var dedupeText = true
        /// Rule 6: remove hidden or offscreen lines (and what is under them) that hold no state or action,
        /// plus unnamed decoration (bare image, separator) with nothing under it.
        var dropHidden = true
        /// Rule 1b: remove a neutral group that has one child and no name of its own (or the child's name).
        var unwrapSingleChild = true
        /// Rule 7: cut `Description:` text to this many characters. 0 turns it off.
        var maxDescriptionLength = 80
        /// Rule 8: remove a `Help:` or `Description:` that repeats the previous sibling's.
        var dropRepeatedProperties = true
        /// Rule 9: total size of the output in characters. Beyond it only lines with state or an action stay,
        /// up to 1.5 times the budget, and a visible line says how many were cut. 0 turns it off.
        var maxCharacters = 12_000

        static let `default` = Options()

        /// Aggressive semantic compaction for `get_app_state(compact: true)`:
        /// strictly smaller than standard condensation while preserving interactive controls,
        /// focused elements, and state-bearing rows.
        static let compactState = Options(
            dropStructuralNoise: true,
            collapseRuns: true,
            keepRuns: 4,
            keepLast: 1,
            truncateText: true,
            maxTextLength: 100,
            dedupeText: true,
            dropHidden: true,
            unwrapSingleChild: true,
            maxDescriptionLength: 60,
            dropRepeatedProperties: true,
            maxCharacters: 4_800
        )
    }

    static func condense(_ text: String, options: Options = .default) -> String {
        condenseLines(text, options: options).text
    }

    /// Compact state observation for `get_app_state(compact: true)`: strips bare wrappers
    /// and redundant control leaf text, then runs semantic compaction with `Options.compactState`.
    /// Invariant: output is always `<= text.utf8.count` and protects `preserving` indexes.
    static func leanCompactObservation(_ text: String, preserving indexes: Set<String> = []) -> String {
        let stripped = compactObservation(text, preserving: indexes)
        let condensed = condenseLines(stripped, options: .compactState).text
        return condensed.utf8.count <= stripped.utf8.count ? condensed : stripped
    }

    /// Compact native observation retains labelled context and all visible control evidence.
    /// Bare structural wrappers, decoration, and a plain leaf repeating its own control's
    /// exact label are omitted. Distinct controls, repeated rows, offscreen controls and state
    /// survive regardless of their position or output length. Explicitly preserved refs survive.
    static func compactObservation(_ text: String, preserving indexes: Set<String> = []) -> String {
        compactLines(text, preserving: indexes).map { $0.render() }.joined(separator: "\n")
    }

    private static func compactLines(_ text: String, preserving indexes: Set<String>) -> [Line] {
        let lines = text.components(separatedBy: "\n").map(parseLine)
        let packedIndentation = lines.contains { !$0.isTree && $0.raw == "[tab=4 w=settable]" }
        let structure = TreeStructure(lines)
        var output: [Line] = []
        output.reserveCapacity(lines.count)
        var removedDepths: [Int] = []
        for (position, original) in lines.enumerated() {
            guard original.isTree else {
                output.append(original)
                continue
            }

            let depth = packedIndentation ? original.width : original.indent.utf8.count
            while let last = removedDepths.last, last >= depth {
                removedDepths.removeLast()
            }

            let isBare = original.rest == original.role && !indexes.contains(original.index)
            let isLeaf = structure.ends[position] == position + 1
            if isBare && wrapperRoles.contains(original.role) {
                removedDepths.append(depth)
                continue
            }
            if isBare && isLeaf && decorationRoles.contains(original.role) {
                continue
            }
            if isLeaf, !indexes.contains(original.index), original.role == "text",
               !isProtectedLine(original), let parent = structure.parents[position],
               (actionableRoles.contains(lines[parent].role) || lines[parent].role == "link"),
               let payload = textParts(original.rest)?.payload, !payload.isEmpty,
               let name = simpleName(lines[parent]), name[...] == payload {
                continue
            }

            var line = original
            let adjustedDepth = depth - removedDepths.count
            line.indent = packedIndentation
                ? String(repeating: "\t", count: adjustedDepth / 4) + String(repeating: " ", count: adjustedDepth % 4)
                : String(original.indent.prefix(adjustedDepth))
            output.append(line)
        }
        return output
    }

    /// A batch already checked the complete driver observation. Its compact reply can omit
    /// surplus plain text while keeping the controls and state available for recovery.
    static func batchReply(_ text: String, preserving indexes: Set<String> = []) -> String {
        let lines = compactLines(text, preserving: indexes)
        let structure = TreeStructure(lines)
        var controls = Array(repeating: 0, count: lines.count + 1)
        for i in lines.indices {
            controls[i + 1] = controls[i] + (isProtectedLine(lines[i]) || lines[i].role == "link" ? 1 : 0)
        }
        func holdsControl(_ i: Int) -> Bool { controls[structure.ends[i]] > controls[i] }
        var essential = Set<Int>()
        for i in lines.indices where lines[i].isTree {
            if holdsControl(i) {
                // Two adjacent plain labels can be a name plus a validation hint. Keep their
                // original lines, without asserting an association the AX provider did not give.
                for direction in [structure.previousSiblings, structure.nextSiblings] {
                    var neighbor = direction[i]
                    for _ in 0..<2 {
                        guard let n = neighbor, lines[n].role == "text" else { break }
                        essential.insert(n)
                        neighbor = direction[n]
                    }
                }
            }
            if lines[i].role == "text" {
                if holdsControl(i) || statusLikeText(lines[i]) { essential.insert(i) }
                var parent = structure.parents[i]
                while let p = parent {
                    if actionableRoles.contains(lines[p].role) || ["dialog", "sheet", "alert", "status"].contains(lines[p].role) {
                        essential.insert(i); break
                    }
                    parent = structure.parents[p]
                }
            }
        }
        var contextLeft = 6
        var omitted = 0
        var kept: [String] = []
        for (i, line) in lines.enumerated() {
            if line.isTree, line.role == "text", !essential.contains(i), !indexes.contains(line.index),
               !isProtectedLine(line), !holdsStateOrAction(line) {
                if contextLeft == 0 {
                    omitted += 1
                    continue
                }
                contextLeft -= 1
            }
            kept.append(line.render())
        }
        if omitted > 0 {
            kept.append("[Compact batch: \(omitted) text lines omitted. Read the app for all available text.]")
        }
        return kept.joined(separator: "\n")
    }

    /// Same output as `condense`, plus line counts before and after (header included).
    static func condenseWithStats(_ text: String, options: Options = .default) -> (text: String, before: Int, after: Int) {
        condenseLines(text, options: options)
    }

    // MARK: - Pipeline

    private static func condenseLines(_ text: String, options: Options) -> (text: String, before: Int, after: Int) {
        guard !text.isEmpty else { return ("", 0, 0) }

        var parts = text.components(separatedBy: "\n")
        let hasTrailingNewline = parts.count > 1 && parts.last == ""
        if hasTrailingNewline { parts.removeLast() }

        // Rule 5: the header is everything before the first tree line.
        // Each line is parsed once (this ran twice per line before).
        let parsed = parts.map(parseLine)
        let firstTree = parsed.firstIndex(where: \.isTree) ?? parts.count
        let header = Array(parts[..<firstTree])
        var lines = Array(parsed[firstTree...])

        if options.dropHidden { lines = dropHidden(lines) }
        if options.dropStructuralNoise {
            lines = dropStructuralNoise(lines, unwrapSingleChild: options.unwrapSingleChild,
                                        packedIndentation: header.contains("[tab=4 w=settable]"))
        }
        if options.dedupeText { lines = dedupeText(lines) }
        if options.dropRepeatedProperties { lines = dropRepeatedProperties(lines) }
        if options.collapseRuns { lines = collapseRuns(lines, options: options) }
        if options.truncateText { lines = truncateText(lines, limit: options.maxTextLength) }
        if options.maxDescriptionLength > 0 { lines = cutDescriptions(lines, limit: options.maxDescriptionLength) }
        if options.maxCharacters > 0 {
            lines = applyBudget(lines, headerCount: header.reduce(0) { $0 + $1.count + 1 }, budget: options.maxCharacters)
        }

        let output = header + lines.map { $0.render() }
        let joined = output.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        return (joined, parts.count, output.count)
    }

    // MARK: - Parsing

    private struct Line {
        var raw: String = ""
        var isTree = false
        var indent = "" {
            didSet { width = indent.utf8.reduce(0) { $0 + ($1 == 9 ? 4 : 1) } }
        }
        var index = ""
        /// Everything after `<index> `, for example `button Play (selected)`.
        var rest = ""
        var role = ""

        /// Cached ASCII indentation width. Hierarchy passes can compare depth without
        /// rescanning the same String characters at every comparison.
        var width = 0

        func render() -> String { isTree ? indent + index + " " + rest : raw }
    }

    private static func parseLine(_ line: String) -> Line {
        // Byte scan: indentation, then ASCII digits, then one space. Avoids counting the whole line.
        let bytes = line.utf8
        var cursor = bytes.startIndex
        var width = 0
        while cursor < bytes.endIndex, bytes[cursor] == 9 || bytes[cursor] == 32 {
            width += bytes[cursor] == 9 ? 4 : 1
            cursor = bytes.index(after: cursor)
        }
        let digitStart = cursor
        while cursor < bytes.endIndex, (48...57).contains(bytes[cursor]) { cursor = bytes.index(after: cursor) }
        guard cursor > digitStart, cursor < bytes.endIndex, bytes[cursor] == 32 else { return Line(raw: line) }
        let restStart = bytes.index(after: cursor)
        let rest = String(line[restStart...])
        return Line(
            raw: line, isTree: true, indent: String(line[..<digitStart]), index: String(line[digitStart..<cursor]),
            rest: rest, role: roleName(of: rest), width: width
        )
    }

    /// One linear stack pass supplies ancestry, subtree bounds and sibling links. Repeated
    /// scans from every wrapper used to make deeply nested provider trees quadratic.
    private struct TreeStructure {
        var parents: [Int?]
        var ends: [Int]
        var childCounts: [Int]
        var previousSiblings: [Int?]
        var nextSiblings: [Int?]

        init(_ lines: [Line]) {
            parents = Array(repeating: nil, count: lines.count)
            ends = lines.indices.map { $0 + 1 }
            childCounts = Array(repeating: 0, count: lines.count)
            previousSiblings = Array(repeating: nil, count: lines.count)
            nextSiblings = Array(repeating: nil, count: lines.count)
            var stack: [Int] = []
            var lastChild: [Int: Int] = [:]
            for i in lines.indices {
                guard lines[i].isTree else {
                    for parent in stack { ends[parent] = i }
                    stack.removeAll(keepingCapacity: true)
                    lastChild.removeAll(keepingCapacity: true)
                    continue
                }
                while let parent = stack.last, lines[parent].width >= lines[i].width {
                    ends[parent] = i
                    stack.removeLast()
                }
                parents[i] = stack.last
                let family = stack.last ?? -1
                if family >= 0 { childCounts[family] += 1 }
                previousSiblings[i] = lastChild[family]
                if let previous = lastChild[family] { nextSiblings[previous] = i }
                lastChild[family] = i
                stack.append(i)
            }
            for parent in stack { ends[parent] = lines.count }
        }
    }

    /// Exact, deliberately conservative label equivalence. Properties and values do not
    /// count as labels, and an arbitrary parenthesized name is never stripped as a trait.
    private static func simpleName(_ line: Line) -> String? {
        var name = String(line.rest.dropFirst(line.role.count)).trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("("), let end = name.firstIndex(of: ")") {
            let raw = String(name[name.index(after: name.startIndex)..<end])
            let tokens = raw.components(separatedBy: ", ")
            if !tokens.isEmpty, tokens.allSatisfy({ knownTraitNames.contains($0) || $0.hasPrefix("w:") }) {
                name = String(name[name.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !name.isEmpty, !propertyTerminators.contains(where: { name.contains($0) }),
              !name.contains("Description:"), !name.contains("Secondary Actions:") else { return nil }
        return name
    }

    /// This only preserves evidence; it does not declare an action completed or infer a goal.
    private static func statusLikeText(_ line: Line) -> Bool {
        guard let payload = textParts(line.rest)?.payload else { return false }
        let words = payload.prefix(240).lowercased().split { !$0.isLetter }
        return words.prefix(6).contains { statusWords.contains(String($0)) }
    }

    private static let statusWords: Set<String> = [
        "saved", "saving", "completed", "complete", "failed", "failure", "error", "success",
        "successfully", "invalid", "required", "warning", "retry", "cancelled", "canceled",
    ]

    private static let knownTraitNames: Set<String> = [
        "selected", "focused", "checked", "expanded", "collapsed", "disabled", "settable", "hidden",
        "offscreen", "off-screen", "w", "string", "boolean", "float",
    ]

    private static let multiWordRoles = [
        "secure text field", "scroll area", "layout area", "list item", "outline row", "pop up button",
        "radio button", "check box", "combo box", "text field", "text area", "menu item", "menu button",
        "search field", "web area", "split group", "tab group", "color well", "disclosure triangle", "date field",
    ]

    /// A row, button or ordinary text line should not test every multi-word role.
    private static let multiWordRolePrefixes: [String: [(role: String, prefix: String)]] = Dictionary(
        grouping: multiWordRoles.map { (role: $0, prefix: $0 + " ") },
        by: { String($0.role.prefix(while: { $0 != " " })) }
    )

    private static func roleName(of rest: String) -> String {
        let firstWord = String(rest.prefix(while: { $0 != " " && $0 != "\t" }))
        if let candidates = multiWordRolePrefixes[firstWord] {
            for entry in candidates where rest == entry.role || rest.hasPrefix(entry.prefix) { return entry.role }
        }
        if firstWord == "static", rest == "static text" || rest.hasPrefix("static text ") { return "text" }
        return firstWord
    }

    /// For text lines: the prefix kept as-is (`text ` or `static text `) and the text itself.
    private static func textParts(_ rest: String) -> (head: String, payload: Substring)? {
        // "text field ..." and "text area ..." are inputs, not text lines.
        if rest.hasPrefix("text field") || rest.hasPrefix("text area") || rest.hasPrefix("text entry area") { return nil }
        for head in ["static text ", "text "] where rest.hasPrefix(head) {
            return (head, rest.dropFirst(head.count))
        }
        if rest == "static text" { return ("static text", rest[rest.endIndex...]) }
        if rest == "text" { return ("text", rest[rest.endIndex...]) }
        return nil
    }

    /// Parenthesised trait groups, split on ", ". For example `(w:str, selected)` gives `w:str` and `selected`.
    private static func traitTokens(_ rest: String) -> [String] {
        guard rest.utf8.contains(40) else { return [] }
        let pieces = rest.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "(" || $0 == ")" })
        var tokens: [String] = []
        for (offset, piece) in pieces.enumerated() where offset % 2 == 1 {
            tokens += piece.components(separatedBy: ", ")
        }
        return tokens
    }

    // MARK: - Rule 1: structural noise

    // "scroll area" is kept: the model scrolls by its index.
    private static let containerRoles: Set<String> = ["group", "generic", "section", "splitter", "layout area"]

    /// Removes containers that have no label, value, traits or actions, and re-indents what is under them.
    /// Re-indenting removes one tab per removed ancestor (or up to four spaces when a line has no tab).
    private static func dropStructuralNoise(_ lines: [Line], unwrapSingleChild: Bool = false,
                                            packedIndentation: Bool = false) -> [Line] {
        var result: [Line] = []
        result.reserveCapacity(lines.count)
        // Widths of removed containers that still enclose the current line.
        var removedWidths: [Int] = []
        // Bare wrappers never need child-count metadata. Only named candidates can
        // use the single-child rule; avoid building a whole graph when there are none.
        let needsStructure = unwrapSingleChild && lines.contains {
            $0.isTree && wrapperRoles.contains($0.role) && !isUnlabeledContainer($0)
        }
        let structure = needsStructure ? TreeStructure(lines) : nil
        for (position, original) in lines.enumerated() {
            var line = original
            guard line.isTree else {
                result.append(line)
                continue
            }
            let width = line.width
            while let last = removedWidths.last, last >= width { removedWidths.removeLast() }
            if !removedWidths.isEmpty {
                line.indent = outdent(line.indent, levels: removedWidths.count, packed: packedIndentation)
            }
            if isUnlabeledContainer(line) || (unwrapSingleChild && isSingleChildWrapper(lines, position, structure: structure)) {
                removedWidths.append(width)
            } else {
                result.append(line)
            }
        }
        return result
    }

    private static func isUnlabeledContainer(_ line: Line) -> Bool {
        containerRoles.contains(line.role) && line.rest.trimmingCharacters(in: .whitespaces) == line.role
    }

    private static let wrapperRoles: Set<String> = ["group", "generic", "section", "layout area"]

    /// A neutral group with exactly one child, no traits or actions, and no name or the child's own name.
    private static func isSingleChildWrapper(_ lines: [Line], _ position: Int, structure: TreeStructure?) -> Bool {
        let line = lines[position]
        guard let structure, wrapperRoles.contains(line.role), !line.rest.contains("("), !line.rest.contains("Secondary Actions:"),
              position + 1 < lines.count, lines[position + 1].isTree, lines[position + 1].width > line.width else { return false }
        guard structure.childCounts[position] == 1 else { return false }
        let name = String(line.rest.dropFirst(line.role.count)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || simpleName(lines[position + 1]) == name
    }

    private static func outdent(_ indent: String, levels: Int, packed: Bool) -> String {
        if packed {
            let width = max(0, indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } - levels)
            return String(repeating: "\t", count: width / 4) + String(repeating: " ", count: width % 4)
        }
        var result = indent
        for _ in 0..<levels {
            if result.hasPrefix("\t") {
                result.removeFirst()
            } else {
                result.removeFirst(min(4, result.count))
            }
        }
        return result
    }

    // MARK: - Rule 4: duplicate text

    private static func dedupeText(_ lines: [Line]) -> [Line] {
        var result: [Line] = []
        result.reserveCapacity(lines.count)
        for line in lines {
            if line.isTree, let current = textParts(line.rest),
               let previous = result.last, previous.isTree, previous.indent == line.indent,
               let before = textParts(previous.rest), before.payload == current.payload, !isProtectedLine(line) {
                continue
            }
            result.append(line)
        }
        return result
    }

    // MARK: - Rule 2: runs of siblings

    private static let collapsibleRoles: Set<String> = ["row", "cell", "list item", "link"]

    /// Controls and inputs. A block that holds one of these (or a settable, selected or focused line) is never removed.
    private static let actionableRoles: Set<String> = [
        "button", "textfield", "text field", "secure text field", "text area", "search field", "check box",
        "radio button", "pop up button", "combo box", "slider", "menu button", "menu item", "tab", "switch",
        "toggle", "incrementor", "disclosure triangle", "color well", "date field",
        // macOS names a check box "checkbox" and a stepper "stepper"; a row holding only an unchecked one has no
        // other mark, so without these it was folded away as "rows like these".
        "checkbox", "stepper",
    ]

    private static func collapseRuns(_ lines: [Line], options: Options) -> [Line] {
        var result: [Line] = []
        result.reserveCapacity(lines.count)
        var i = 0
        while i < lines.count {
            let head = lines[i]
            guard head.isTree, collapsibleRoles.contains(head.role) else {
                result.append(head)
                i += 1
                continue
            }

            // Sibling blocks: a row and its deeper children, repeated at the same indentation and role.
            var blocks: [Range<Int>] = []
            var start = i
            while true {
                let end = blockEnd(lines, from: start)
                blocks.append(start..<end)
                guard end < lines.count, lines[end].isTree,
                      lines[end].role == head.role, lines[end].indent == head.indent else { break }
                start = end
            }
            let runEnd = blocks[blocks.count - 1].upperBound

            let keepStart = max(0, options.keepRuns)
            let keepEnd = blocks.count - max(0, options.keepLast)
            var removable = Set<Int>()
            if keepEnd > keepStart {
                for k in keepStart..<keepEnd where !isProtected(lines, blocks[k]) {
                    removable.insert(k)
                }
            }

            guard removable.count >= 2 else {
                result.append(contentsOf: lines[i..<runEnd])
                i = runEnd
                continue
            }

            // Each stretch of removable blocks (two or more) becomes its own marker; a block with state splits it.
            var k = 0
            while k < blocks.count {
                guard removable.contains(k) else {
                    result.append(contentsOf: lines[blocks[k]])
                    k += 1
                    continue
                }
                var stretchEnd = k
                while stretchEnd < blocks.count, removable.contains(stretchEnd) { stretchEnd += 1 }
                if stretchEnd - k >= 2 {
                    result.append(collapsedMarker(count: stretchEnd - k, role: head.role, indent: head.indent))
                } else {
                    result.append(contentsOf: lines[blocks[k]])
                }
                k = stretchEnd
            }
            i = runEnd
        }
        return result
    }

    /// A block is the line at `start` plus every following line indented deeper than it.
    private static func blockEnd(_ lines: [Line], from start: Int) -> Int {
        let width = lines[start].width
        var end = start + 1
        while end < lines.count, lines[end].isTree, lines[end].width > width {
            end += 1
        }
        return end
    }

    private static func isProtected(_ lines: [Line], _ block: Range<Int>) -> Bool {
        block.contains { isProtectedLine(lines[$0]) }
    }

    private static func isProtectedLine(_ line: Line) -> Bool {
        guard line.isTree else { return false }
        if actionableRoles.contains(line.role) { return true }
        if line.role == "text", statusLikeText(line) { return true }
        if line.rest.contains("Secondary Actions:") { return true }
        if traitTokens(line.rest).contains(where: { token in
            token == "selected" || token == "focused" || token == "settable" || token == "checked" || token == "expanded"
                || token == "collapsed" || token == "disabled"
                || token == "w" || token.hasPrefix("w:")
        }) { return true }
        // A value (`= 40` or `Value: 40`) is state too, except in plain text.
        return line.role != "text" && (line.rest.contains(" = ") || line.rest.contains(" Value: "))
    }

    private static func collapsedMarker(count: Int, role: String, indent: String) -> Line {
        Line(raw: "\(indent)…(\(count) more \(role)s like these; use query to find one)")
    }

    // MARK: - Rule 3: long text

    private static func truncateText(_ lines: [Line], limit: Int) -> [Line] {
        let cap = max(0, limit)
        return lines.map { line in
            guard line.isTree, !isProtectedLine(line),
                  let parts = textParts(line.rest), parts.payload.count > cap else { return line }
            var copy = line
            copy.rest = parts.head + String(parts.payload.prefix(cap)) + "…"
            return copy
        }
    }

    // MARK: - Rule 6: hidden and unnamed leftovers

    private static let decorationRoles: Set<String> = ["image", "separator", "unknown", "value indicator"]

    private static func isHiddenMarked(_ line: Line) -> Bool {
        traitTokens(line.rest).contains { $0 == "hidden" || $0 == "offscreen" || $0 == "off-screen" }
    }

    /// Whether a line holds state or an action that makes it worth keeping even when hidden.
    private static func holdsStateOrAction(_ line: Line) -> Bool {
        guard line.isTree else { return false }
        if line.rest.contains("Secondary Actions:") { return true }
        if line.role != "text", line.rest.contains(" = ") || line.rest.contains(" Value: ") { return true }
        return traitTokens(line.rest).contains {
            $0 == "selected" || $0 == "focused" || $0 == "checked" || $0 == "settable"
                || $0 == "expanded" || $0 == "collapsed" || $0 == "disabled" || $0 == "w" || $0.hasPrefix("w:")
        }
    }

    private static func dropHidden(_ lines: [Line]) -> [Line] {
        // Most observations have neither hidden nodes nor bare decoration. Do not
        // construct ancestry and scan every line's state just to return the same tree.
        guard lines.contains(where: {
            $0.isTree && (isHiddenMarked($0) || (decorationRoles.contains($0.role)
                && $0.rest.trimmingCharacters(in: .whitespaces) == $0.role))
        }) else { return lines }
        var result: [Line] = []
        result.reserveCapacity(lines.count)
        let structure = TreeStructure(lines)
        var stateCounts = Array(repeating: 0, count: lines.count + 1)
        for i in lines.indices { stateCounts[i + 1] = stateCounts[i] + (holdsStateOrAction(lines[i]) ? 1 : 0) }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            guard line.isTree else {
                result.append(line)
                i += 1
                continue
            }
            let end = structure.ends[i]
            if isHiddenMarked(line), stateCounts[end] == stateCounts[i] {
                i = end
                continue
            }
            // An unnamed image or separator with nothing under it says nothing and cannot be acted on.
            if decorationRoles.contains(line.role), end == i + 1,
               line.rest.trimmingCharacters(in: .whitespaces) == line.role {
                i += 1
                continue
            }
            result.append(line)
            i += 1
        }
        return result
    }

    // MARK: - Rules 7 and 8: shorter lines

    private static let propertyTerminators = [
        ", Help: ", " Help: ", ", URL: ", " ID: ", " Secondary Actions: ", ", Secondary Actions: ",
        " = ", " Value: ", " Placeholder: ", ", Placeholder: ", " Frame: ",
    ]

    /// Range of the text after `Description: ` up to the next property, or nil without a description.
    private static func descriptionPayload(_ rest: String) -> Range<String.Index>? {
        guard let marker = rest.range(of: "Description: ") else { return nil }
        let start = marker.upperBound
        var end = rest.endIndex
        for terminator in propertyTerminators {
            if let found = rest.range(of: terminator, range: start..<rest.endIndex), found.lowerBound < end {
                end = found.lowerBound
            }
        }
        return start..<end
    }

    private static func cutDescriptions(_ lines: [Line], limit: Int) -> [Line] {
        lines.map { line in
            guard line.isTree, line.rest.utf8.contains(58),
                  let range = descriptionPayload(line.rest), line.rest[range].count > limit else { return line }
            var copy = line
            let cut = line.rest[range].prefix(limit)
            copy.rest = String(line.rest[..<range.lowerBound]) + cut + "…" + String(line.rest[range.upperBound...])
            return copy
        }
    }

    private static func helpPayload(_ rest: String) -> Range<String.Index>? {
        guard let marker = rest.range(of: "Help: ") else { return nil }
        let start = marker.upperBound
        var end = rest.endIndex
        for terminator in propertyTerminators where !terminator.contains("Help") {
            if let found = rest.range(of: terminator, range: start..<rest.endIndex), found.lowerBound < end {
                end = found.lowerBound
            }
        }
        return start..<end
    }

    /// Removes a `Help:` or `Description:` that equals the previous sibling's of the same role, when the line keeps a name.
    private static func dropRepeatedProperties(_ lines: [Line]) -> [Line] {
        guard lines.contains(where: {
            $0.isTree && $0.rest.utf8.contains(58) && ($0.rest.contains("Help: ") || $0.rest.contains("Description: "))
        }) else { return lines }
        var previous: [Int: (role: String, help: String?, description: String?)] = [:]
        return lines.map { line in
            guard line.isTree else { return line }
            let width = line.width
            // Forget deeper levels: a new row starts a new family.
            for key in previous.keys where key > width { previous[key] = nil }
            guard line.rest.utf8.contains(58) else {
                previous[width] = (line.role, nil, nil)
                return line
            }
            var copy = line
            var help: String?
            var description: String?
            for (name, payload) in [("Help", helpPayload), ("Description", descriptionPayload)] as [(String, (String) -> Range<String.Index>?)] {
                guard let range = payload(copy.rest) else { continue }
                let value = String(copy.rest[range])
                if name == "Help" { help = value } else { description = value }
                guard let before = previous[width], before.role == line.role,
                      (name == "Help" ? before.help : before.description) == value,
                      hasName(copy.rest, before: range.lowerBound, role: line.role) else { continue }
                // Take the whole segment: its leading separator, label and payload.
                var segmentStart = copy.rest.range(of: name + ": ", options: .backwards, range: copy.rest.startIndex..<range.lowerBound)?.lowerBound ?? range.lowerBound
                if copy.rest[..<segmentStart].hasSuffix(", ") { segmentStart = copy.rest.index(segmentStart, offsetBy: -2) }
                else if copy.rest[..<segmentStart].hasSuffix(" ") { segmentStart = copy.rest.index(before: segmentStart) }
                copy.rest.removeSubrange(segmentStart..<range.upperBound)
            }
            previous[width] = (line.role, help, description)
            return copy
        }
    }

    /// True when something other than the role and trait groups comes before `index` in the line.
    private static func hasName(_ rest: String, before index: String.Index, role: String) -> Bool {
        var head = String(rest[..<index])
        if head.hasPrefix(role) { head.removeFirst(role.count) }
        var outside = ""
        var depth = 0
        for ch in head {
            if ch == "(" { depth += 1 } else if ch == ")" { depth = max(0, depth - 1) } else if depth == 0 { outside.append(ch) }
        }
        let name = outside
            .replacingOccurrences(of: "Description:", with: "")
            .replacingOccurrences(of: "Help:", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        return !name.isEmpty
    }

    // MARK: - Rule 9: budget

    private static func applyBudget(_ lines: [Line], headerCount: Int, budget: Int) -> [Line] {
        let sizes = lines.map { $0.render().count + 1 }
        let total = headerCount + sizes.reduce(0, +)
        guard total > budget else { return lines }

        let hardCap = budget + budget / 2
        let structure = TreeStructure(lines)
        var used = headerCount
        var selected = Set<Int>()
        for i in lines.indices {
            var needed: [Int] = []
            var cursor: Int? = i
            while let candidate = cursor, !selected.contains(candidate) {
                needed.append(candidate)
                cursor = structure.parents[candidate]
            }
            let size = needed.reduce(0) { $0 + sizes[$1] }
            let protected = isProtectedLine(lines[i]) || holdsStateOrAction(lines[i])
            guard !lines[i].isTree || used + size <= budget || (protected && used + size <= hardCap) else { continue }
            used += size
            selected.formUnion(needed)
        }
        // Render in original order. A retained child always brings its real ancestry with it;
        // it can never appear underneath the last unrelated group that happened to fit.
        var kept = lines.indices.filter { selected.contains($0) }.map { lines[$0] }
        let cut = lines.count - selected.count
        if cut > 0 {
            kept.append(Line(raw: "…(\(cut) more lines cut to fit; use query to find a control)"))
        }
        return kept
    }
}
