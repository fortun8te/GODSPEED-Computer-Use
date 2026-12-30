import ApplicationServices
import CoreFoundation
import Foundation

/// One call, many steps. Runs tool calls in order, stops at the first failure, and reads the final
/// state once. Replies group ordinary successes while keeping explicit reads and recovery details.
enum BatchTool {
    static let name = "batch"
    static let maxSteps = 40
    static let maxExtendedSteps = 120
    /// Seconds a batch may run before it stops between steps.
    static let timeBudget: TimeInterval = 75

    /// Spellings small models commonly use for our tools.
    static let toolAliases: [String: String] = [
        "type": "type_text", "write": "type_text", "input": "type_text", "enter_text": "type_text",
        "key": "press_key", "press": "press_key", "keypress": "press_key", "hotkey": "press_key", "shortcut": "press_key",
        "set": "set_value", "fill": "set_value",
        "state": "get_app_state", "look": "get_app_state", "observe": "get_app_state", "read": "get_app_state",
        "find": "query", "search": "query",
        "secondary_action": "perform_secondary_action",
        "tap": "click", "left_click": "click", "press_button": "click",
        "apps": "list_apps",
        "wait_until": "wait", "wait_for_window": "wait", "sleep": "wait", "pause": "wait",
        "double_click": "click", "doubleclick": "click", "right_click": "click", "rightclick": "click",
        "key_press": "press_key", "send_key": "press_key",
        "menu": "press_menu", "menu_item": "press_menu", "select_menu": "press_menu", "click_menu": "press_menu",
    ]

    /// Tools whose text result is the answer itself, so the batch reply keeps it.
    static let informationalTools: Set<String> = ["query", "list_apps", "browser", LocalDecisionTool.name]

    /// Tools that only read; a batch made only of these never triggers the unchanged-screen note.
    static let readOnlyTools: Set<String> = ["query", "list_apps", "get_app_state", "wait_for", LocalDecisionTool.name]

    static func checkpointFieldLabel(_ kind: BatchEffects.Wait.Kind, preceding: ArraySlice<Step>,
                                     receipts: [TrajectoryLog.BatchReceipt.Step]) -> String? {
        guard case .text(let text) = kind, text.contains("\n"),
              let index = preceding.lastIndex(where: { $0.tool == "set_value" }),
              receipts.indices.contains(index), receipts[index].deliveryState == .verified,
              receipts[index].failureCode == nil, preceding[index].arguments["value"] as? String == text else { return nil }
        return preceding[index].arguments["label"] as? String
    }

    static func verifiedWritesOnly(_ steps: [Step], receipt: TrajectoryLog.BatchReceipt) -> Bool {
        guard !steps.isEmpty, receipt.stop == nil, steps.count == receipt.totalSteps,
              steps.count == receipt.steps.count else { return false }
        return zip(steps, receipt.steps).allSatisfy { step, row in
            step.tool == "set_value" && row.deliveryState == .verified && row.failureCode == nil && row.observation == nil
        }
    }

    static func validateAutomaticPin(_ steps: [Step], app: String, background: Bool) throws {
        guard background else {
            throw ComputerUseError.backgroundUnsupported("pin_window requires background-only delivery.")
        }
        let allowed: Set<String> = ["click", "set_value", "wait_for", "scroll", waitName]
        for (offset, step) in steps.enumerated() {
            guard allowed.contains(step.tool), (step.arguments["app"] as? String) == app,
                  step.arguments["window_id"] == nil, step.arguments["ref"] == nil,
                  step.arguments["element_index"] == nil, step.arguments["x"] == nil,
                  step.arguments["y"] == nil else {
                throw ComputerUseError.invalidArguments("Step \(offset + 1): pin_window accepts named clicks, writes, scrolls and waits in one app.")
            }
            if step.tool == waitName {
                _ = try BatchEffects.Wait(arguments: step.arguments)
                if step.arguments["window"] != nil || BatchEffects.Wait.keyAliases.contains(where: {
                    $0.value == "window" && step.arguments[$0.key] != nil
                }) {
                    throw ComputerUseError.invalidArguments("A pinned batch cannot wait for another window.")
                }
            } else {
                guard let label = step.arguments["label"] as? String,
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      step.tool == "wait_for" || step.tool == "scroll" || !ActionOptions.usesStrictRoute(step.tool, step.arguments) else {
                    throw ComputerUseError.invalidArguments("Step \(offset + 1): pin_window requires an ordinary label target.")
                }
            }
        }
    }

    /// Use the same binding before claiming a continuation and when building
    /// its execution plan. The plan pin also binds waits and final checks.
    static func binding(_ steps: [Step], to windowID: UInt32?, app: String?) throws -> [Step] {
        guard let windowID else { return steps }
        guard let app, !app.isEmpty else {
            throw ComputerUseError.invalidArguments("A window-bound batch requires an app.")
        }
        let windowTools = ArgumentNormalizer.windowBoundTools.union(["query", "get_app_state", HandoffTool.name])
        return try steps.map { step in
            var args = step.arguments
            // A wait can observe its existing window, but cannot switch to a
            // newly opened window while carrying the old window binding.
            if step.tool == waitName {
                if args["window"] != nil || BatchEffects.Wait.keyAliases.contains(where: { $0.value == "window" && args[$0.key] != nil }) {
                    throw ComputerUseError.invalidArguments("A window-bound batch cannot wait for another window. Drop window_id to wait for a new window.")
                }
                if let targetApp = args["app"] as? String, targetApp != app {
                    throw ComputerUseError.invalidArguments("A wait in a window-bound batch reads its own app.")
                }
                args["app"] = app
                return Step(tool: step.tool, arguments: args)
            }
            guard (args["app"] as? String) == app, windowTools.contains(step.tool) else {
                throw ComputerUseError.invalidArguments("A window-bound batch accepts \(step.tool) only as one of: \(windowTools.sorted().joined(separator: ", ")), wait, on \(app). Drop window_id to use other steps.")
            }
            if let override = try validatedQueryWindowID(args["window_id"]), override != windowID {
                throw ComputerUseError.invalidArguments("A batch step cannot override the pinned window.")
            }
            args["window_id"] = windowID
            return Step(tool: step.tool, arguments: args)
        }
    }

    private static let readOnlyBrowserActions: Set<String> = [
        "read", "state", "look", "snapshot", "screenshot", "see", "look_at", "location", "info", "page", "page_info",
        "outline", "frames", "read_text", "link_destination", "control_state", "value", "tabs", "list",
        "wait", "wait_load", "wait_for", "peek", "read_many", "open_many",
    ]

    static func needsTrailingBrowserRead(finalStepReturnedImage: Bool, hasFinalCheck: Bool,
                                         explicitState: Bool, stopped: Bool) -> Bool {
        !finalStepReturnedImage || hasFinalCheck || explicitState || stopped
    }

    /// Only a plain, checked arithmetic expression can skip optional per-key observations.
    /// Keep explicit routes, shortcuts, recipes and continuations on their original path.
    static func calculatorKeySequence(_ steps: [Step], app: String?, checks: [DoneCheck.Condition]) -> Bool {
        guard let app, ["calculator", "com.apple.calculator"].contains(app.lowercased()),
              checks.count == 1, case .text(let expected) = checks[0], DoneCheck.isPlainNumber(expected),
              (4...maxSteps).contains(steps.count) else { return false }
        var expression = ""
        for step in steps {
            guard step.tool == "press_key", step.arguments["app"] as? String == app,
                  step.arguments.keys.allSatisfy({ $0 == "app" || $0 == "key" }),
                  let key = step.arguments["key"] as? String, key.utf8.count == 1 else { return false }
            expression += key
        }
        return expression.range(of: #"^[0-9]+(?:[+*/-][0-9]+)+=$"#, options: .regularExpression) != nil
    }

    static func calculatorDisplay(_ state: String) -> (input: String, expression: String?)? {
        guard state.hasPrefix("App=com.apple.calculator (") else { return nil }
        let lines = state.split(separator: "\n")
        func value(after marker: String) -> String? {
            let matches = lines.compactMap { line -> String? in
                guard let range = line.range(of: marker) else { return nil }
                return line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            }
            guard matches.count == 1, let value = matches.first, !value.isEmpty else { return nil }
            return value
        }
        guard let input = value(after: " text Description: Edit field ") else { return nil }
        return (input, value(after: " text Description: Last Expression "))
    }

    static func calculatorEqualsApplied(before: String, after: String) -> Bool {
        guard let window = HandoffTool.observedWindowID(in: before),
              HandoffTool.observedWindowID(in: after) == window,
              before.split(separator: "\n").first == after.split(separator: "\n").first,
              let old = calculatorDisplay(before), let new = calculatorDisplay(after),
              new.expression != old.expression, new.expression == old.input,
              new.input != old.input, DoneCheck.isPlainNumber(new.input) else { return false }
        return true
    }

    /// The structured receipt still contains every step, including its original number and duration.
    static func compactRepeatedSuccesses(_ lines: [String]) -> [String] {
        var output: [String] = []
        var index = 0
        func hasAttachedNote(after index: Int) -> Bool {
            lines.indices.contains(index + 1) && lines[index + 1].first?.isWhitespace == true
        }
        while index < lines.count {
            let line = lines[index]
            guard !hasAttachedNote(after: index), !line.contains("\n"), line.hasSuffix(": ok"),
                  let separator = line.range(of: ". "),
                  let first = Int(line[..<separator.lowerBound]), (1...maxExtendedSteps).contains(first) else {
                output.append(line)
                index += 1
                continue
            }
            let description = line[separator.upperBound...]
            var end = index + 1
            while end < lines.count, !hasAttachedNote(after: end), lines[end] == "\(first + end - index). \(description)" {
                end += 1
            }
            output.append(end == index + 1 ? line : "\(first)–\(first + end - index - 1). \(description)")
            index = end
        }
        return output
    }

    /// Group consecutive successful steps and omit effects that the final state or goal check supersedes.
    /// Keep notices, unconfirmed steps and informational results at their original positions.
    static func compactSuccessfulLines(_ lines: [String], successfulCheckpoints: [Int: Int] = [:]) -> [String] {
        var output: [String] = []
        var first: Int?
        var last: Int?
        func appendRun() {
            guard let start = first, let end = last else { return }
            output.append(start == end ? "Step \(start) ok" : "Steps \(start)–\(end) ok")
            first = nil
            last = nil
        }
        for (offset, line) in lines.enumerated() {
            if line.hasPrefix("   effect: ") || line.hasPrefix("   new: ") || line.hasPrefix("   gone: ")
                || line.hasPrefix("   screen changed a lot: ") || line == "   no visible change" { continue }
            let stepNumber: Int?
            if let checkpoint = successfulCheckpoints[offset] {
                stepNumber = checkpoint
            } else if !line.contains("\n"), line.hasSuffix(": ok"), let separator = line.range(of: ". ") {
                stepNumber = Int(line[..<separator.lowerBound])
            } else {
                stepNumber = nil
            }
            if let number = stepNumber, (1...maxExtendedSteps).contains(number) {
                if let last, last + 1 != number { appendRun() }
                if first == nil { first = number }
                last = number
                continue
            }
            appendRun()
            output.append(line)
        }
        appendRun()
        if successfulCheckpoints.count == 1 { output.append("1 checkpoint passed.") }
        else if !successfulCheckpoints.isEmpty { output.append("\(successfulCheckpoints.count) checkpoints passed.") }
        return output
    }

    struct Step {
        let tool: String
        let arguments: [String: Any]

        var isReadOnly: Bool {
            let action = (arguments["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return BatchTool.readOnlyTools.contains(tool) || tool == BatchTool.waitName
                || (tool == "browser" && action.map {
                    BatchTool.readOnlyBrowserActions.contains(ComputerUseToolDispatcher.canonicalBrowserAction($0))
                } == true)
                || (tool == "clipboard" && action == "read")
        }
    }

    /// Whether the state this agent last saw for `app` had a sheet or dialog open. Steps in a dialog need the
    /// app in front (keys and typing do not reach a background sheet), so the batch borrows focus for them.
    /// The app's front window, read from the window list only (one query, no accessibility tree).
    /// Pid of the running app a step names, for AX change tracking. Nil when it cannot be resolved.
    static func runningPid(_ app: String) -> pid_t? {
        (try? AppDiscovery.resolveRunning(app))?.pid
    }

    static func windowIdentity(app: String) -> BatchEffects.WindowIdentity? {
        guard let pid = (try? AppDiscovery.resolveRunning(app))?.pid,
              let window = WindowCapture.resolve(for: pid, titleHint: nil, capture: false) else { return nil }
        return BatchEffects.WindowIdentity(id: window.windowID, bounds: window.bounds)
    }

    static func dialogWasShown(app: String) -> Bool {
        BatchObservationMemory.shared.shownText(app: app).map(RefereeSummary.dialogOpen(in:)) ?? false
    }

    static let waitName = "wait"

    static func canonicalToolName(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return toolAliases[key] ?? key
    }

    /// Expand named native actions and optional checkpoints before dispatch.
    /// Only value and checkpoint text can substitute the range number.
    static func expandTemplates(_ raw: Any?, definitions: Any, limit: Int = BatchTool.maxSteps) throws -> [Any] {
        guard let definitions = definitions as? [String: [[String: String]]],
              !definitions.isEmpty, definitions.count <= maxSteps,
              let steps = raw as? [Any], !steps.isEmpty, steps.count <= maxSteps else {
            throw ComputerUseError.invalidArguments("templates requires a map of native step lists and at most \(maxSteps) steps.")
        }
        var templates: [String: [(tool: String, label: String)]] = [:]
        for (name, commands) in definitions {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !commands.isEmpty, commands.count <= maxSteps else {
                throw ComputerUseError.invalidArguments("Each template needs a name and 1–\(maxSteps) actions.")
            }
            templates[name] = try commands.map { command in
                guard command.count == 1, let (tool, label) = command.first,
                      tool == "click" || tool == "set_value",
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ComputerUseError.invalidArguments("Template '\(name)' accepts only {\"click\":\"Label\"} and {\"set_value\":\"Label\"}.")
                }
                return (tool, label)
            }
        }
        var expanded: [Any] = []
        for (offset, rawStep) in steps.enumerated() {
            if let step = rawStep as? [String: Any], let use = step["use"] {
                guard Set(step.keys).isSubset(of: ["use", "values", "range", "checkpoint"]),
                      let name = use as? String, let commands = templates[name],
                      let values = step["values"] as? [String] else {
                    throw ComputerUseError.invalidArguments("Step \(offset + 1) requires a known template name in use and an array of string values.")
                }
                let expected = commands.count { $0.tool == "set_value" }
                guard values.count == expected else {
                    throw ComputerUseError.invalidArguments("Step \(offset + 1): template '\(name)' requires \(expected) values.")
                }
                let range: ClosedRange<Int>?
                if let rawRange = step["range"] {
                    guard let bounds = rawRange as? [Any], bounds.count == 2,
                          let start = templateInteger(bounds[0]), let end = templateInteger(bounds[1]),
                          start <= end, end - start < limit else {
                        throw ComputerUseError.invalidArguments("Step \(offset + 1): range needs two inclusive integer bounds spanning at most \(limit) iterations.")
                    }
                    range = start...end
                } else {
                    range = nil
                }
                let checkpoint: (every: Int, pattern: String, timeout: Any?)?
                if let rawCheckpoint = step["checkpoint"] {
                    guard range != nil, let check = rawCheckpoint as? [String: Any],
                          Set(check.keys).isSubset(of: ["every", "text", "timeout_ms"]),
                          let every = templateInteger(check["every"]), (1...limit).contains(every),
                          let pattern = check["text"] as? String, !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ComputerUseError.invalidArguments("Step \(offset + 1): checkpoint requires a range, a positive every and text.")
                    }
                    checkpoint = (every, pattern, check["timeout_ms"])
                } else {
                    checkpoint = nil
                }
                let count = range?.count ?? 1
                let checks = checkpoint.map { count / $0.every } ?? 0
                guard expanded.count + count * commands.count + checks <= limit else {
                    throw ComputerUseError.invalidArguments("Templates expand past \(limit) actions. Split the work into several batches.")
                }
                for iteration in 0..<count {
                    func render(_ pattern: String) -> String {
                        guard let range else { return pattern }
                        return pattern.replacingOccurrences(of: "{n}", with: String(range.lowerBound + iteration))
                    }
                    var nextValue = values.makeIterator()
                    for (tool, label) in commands {
                        var action = ["tool": tool, "label": label]
                        if tool == "set_value" { action["value"] = nextValue.next().map(render) }
                        expanded.append(action)
                    }
                    if let checkpoint, (iteration + 1).isMultiple(of: checkpoint.every) {
                        var wait: [String: Any] = ["tool": waitName, "text": render(checkpoint.pattern)]
                        wait["timeout_ms"] = checkpoint.timeout
                        expanded.append(wait)
                    }
                }
            } else {
                expanded.append(rawStep)
            }
            guard expanded.count <= limit else {
                throw ComputerUseError.invalidArguments("Templates expand past \(limit) actions. Split the work into several batches.")
            }
        }
        return expanded
    }

    private static func templateInteger(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value >= Double(Int32.min), value <= Double(Int32.max), value.rounded() == value else { return nil }
        return Int(value)
    }

    static func parseSteps(_ raw: Any?, defaultApp: String?, limit: Int = BatchTool.maxSteps) throws -> [Step] {
        guard let array = raw as? [Any], !array.isEmpty else {
            throw ComputerUseError.invalidArguments(
                "steps must be a non-empty array like [{\"tool\": \"click\", \"label\": \"Send\"}]"
            )
        }
        guard array.count <= limit else {
            throw ComputerUseError.invalidArguments(
                "steps allows at most \(limit) entries; split the work into several batch calls"
            )
        }

        let known = Set(ToolDefinitions.all.map(\.name)).subtracting([name])
            .union(ToolDefinitions.batchOnlyTools).union([waitName, "form", "fill_form"])

        let expanded: [Step] = try array.enumerated().flatMap { offset, item -> [Step] in
            let number = offset + 1
            guard let object = item as? [String: Any] else {
                throw ComputerUseError.invalidArguments("step \(number) must be an object with a tool")
            }

            var arguments: [String: Any] = [:]
            func mergeArgument(_ field: String, _ value: Any) throws {
                // Resolve app aliases before routing or applying the batch default.
                let key = ArgumentNormalizer.appAliases[field] ?? field
                if let prior = arguments[key] {
                    // Compare only collisions. Foundation equality conflates true and 1.
                    let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed]
                    guard let left = try? JSONSerialization.data(withJSONObject: prior, options: options),
                          let right = try? JSONSerialization.data(withJSONObject: value, options: options),
                          left == right else {
                        throw ComputerUseError.invalidArguments("step \(number): conflicting argument values")
                    }
                    return
                }
                arguments[key] = value
            }
            if let envelope = object["args"] ?? object["arguments"] {
                guard !(object["args"] != nil && object["arguments"] != nil),
                      let nested = envelope as? [String: Any] else {
                    throw ComputerUseError.invalidArguments("step \(number): provide one argument object")
                }
                for (key, value) in nested { try mergeArgument(key, value) }
            }
            for (key, value) in object where !["tool", "name", "args", "arguments"].contains(key) {
                try mergeArgument(key, value)
            }

            var rawTool = (object["tool"] as? String) ?? (object["name"] as? String)
            if rawTool == nil, let action = arguments["action"] as? String {
                // url/urls mean web; a bare index means web only when no app is named for this step.
                let looksLikeWeb = arguments["url"] != nil || arguments["urls"] != nil
                    || (arguments["index"] != nil && arguments["app"] == nil && defaultApp == nil)
                if looksLikeWeb {
                    // A nested browser action must not become a native click
                    // inferred from a sibling label or shorthand command.
                    if object["action"] == nil, object.keys.contains(where: { known.contains(canonicalToolName($0)) }) {
                        throw ComputerUseError.invalidArguments("step \(number): conflicting browser and shorthand actions")
                    }
                    guard known.contains("browser") else {
                        throw ComputerUseError.invalidArguments("step \(number): browser action requires the browser tool")
                    }
                    rawTool = "browser"
                } else if object["action"] != nil, known.contains(canonicalToolName(action)) {
                    rawTool = action
                    arguments.removeValue(forKey: "action")
                }
            }
            // {"type": "click", ...}: models (GPT-6 Luna in the race) name the tool "type" too. Only a known
            // tool name counts, so a type_text step's own "text" or a "type" value meant as text is never taken.
            if rawTool == nil, let kind = object["type"] as? String, known.contains(canonicalToolName(kind)) {
                rawTool = kind
                arguments.removeValue(forKey: "type")
            }
            // Shorthand steps (seen from GPT-6 Luna): {"type_text": "69104"}, {"press_key": "cmd+s"}, {"click": "Save"}
            // name the tool as the key; {"key": "cmd+a"}, {"text": "hi"}, {"label": "Save"} name only the argument.
            if rawTool == nil {
                // Dictionary order cannot decide which target receives input.
                let commands = object.filter { known.contains(canonicalToolName($0.key)) }
                guard commands.count <= 1 else {
                    throw ComputerUseError.invalidArguments("step \(number): ambiguous shorthand. Specify one tool explicitly.")
                }
                if let (key, value) = commands.first {
                    let tool = canonicalToolName(key)
                    // Never discard a false flag and execute its key as a command.
                    if tool == "click", !(value is String), !(value is [String: Any]) {
                        throw ComputerUseError.invalidArguments("step \(number): click shorthand needs a label or arguments. Use an explicit click tool for flags.")
                    }
                    // Preserve click modifiers until the native defaults are applied.
                    rawTool = tool == "click" ? key : tool
                    arguments.removeValue(forKey: key)
                    if let text = value as? String {
                        let field: String
                        switch tool {
                        case "type_text": field = "text"
                        case "press_key": field = "key"
                        case "press_menu", "open", "save_as": field = "path"
                        default: field = "label"
                        }
                        try mergeArgument(field, text)
                    } else if let nested = value as? [String: Any] {
                        for (field, entry) in nested { try mergeArgument(field, entry) }
                    }
                }
            }
            if rawTool == nil {
                // A control plus text reads as "write this there", but was run as a click that dropped the text.
                if object["text"] != nil, object["label"] != nil || object["element_index"] != nil,
                   !["key", "path", "value"].contains(where: { object[$0] != nil }) {
                    throw ComputerUseError.invalidArguments("step \(number) names a control and text but no tool. To put the text in that field use set_value with label and value; to press it use click with label only.")
                }
                if object["key"] != nil { rawTool = "press_key" }
                else if object["text"] != nil, object["label"] == nil, object["element_index"] == nil { rawTool = "type_text" }
                else if object["path"] is String, (object["path"] as? String)?.contains(">") == true { rawTool = "press_menu" }
                else if object["value"] != nil, object["label"] != nil || object["element_index"] != nil { rawTool = "set_value" }
                else if object["label"] != nil || object["element_index"] != nil { rawTool = "click" }
            }
            guard let rawTool, !rawTool.isEmpty else {
                throw ComputerUseError.invalidArguments("step \(number) needs a tool, e.g. {\"tool\": \"click\", ...}")
            }

            // "form" / "fill_form", or "fill" with fields, is the whole-form macro; a plain "fill" stays an
            // alias of set_value for one field.
            let lowered = rawTool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // Resolve both routing flags before forms expand into individual writes.
            var webIntent: Bool?
            for key in ["web", "browser"] {
                guard let raw = arguments[key] else { continue }
                let flag = (raw as? Bool) ?? (raw as? String).flatMap {
                    Bool($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                }
                guard let flag, webIntent == nil || webIntent == flag else {
                    throw ComputerUseError.invalidArguments("step \(number): invalid or conflicting browser flags")
                }
                webIntent = flag
            }
            if let webIntent {
                arguments["browser"] = nil
                arguments["web"] = webIntent
            }
            if webIntent == true, !known.contains("browser") {
                throw ComputerUseError.invalidArguments("step \(number): browser action requires the browser tool")
            }
            if ["form", "fill_form"].contains(lowered) || (lowered == "fill" && arguments["fields"] != nil) {
                // The form macro sends its own targets and cannot consume a ref.
                _ = try NativeSnapshotRefs.argument(in: arguments, tool: "fill_form")
                return try expandFill(arguments, number: number, defaultApp: defaultApp, known: known)
            }

            // {"tool": "select", "web": true, ...}: a browser action named as the tool. Browser-only names
            // Hover with an app belongs to the native tool.
            let browserOnly: Set<String> = ["select", "check", "uncheck", "go", "goto", "navigate", "back",
                                            "forward", "reload", "tabs", "use_tab", "close_tab", "upload", "peek", "outline", "frames"]
            let browserShared: Set<String> = ["click", "type", "key", "read", "hover", "drag", "gesture", "scroll", "scroll_into_view", "select_text", "wait", "wait_for", "open", "screenshot"]
            let isWeb = webIntent == true
            // With "web": true, the native names a model reaches for mean the browser action of the same job. Without
            // this, {"tool": "type_text", "web": true} would type into the app named, which may be the user's own Chrome.
            let webSpellings = ["type_text": "type", "press_key": "key", "get_app_state": "read",
                                "tap": "click", "write": "type", "input": "type", "enter_text": "type"]
            let browserName = isWeb ? (webSpellings[lowered] ?? lowered) : lowered
            if isWeb, lowered != "browser", !browserShared.contains(browserName), !browserOnly.contains(browserName) {
                throw ComputerUseError.invalidArguments("step \(number): unsupported browser action")
            }
            let nativeWait = (arguments["condition"] as? String).flatMap(ControlWait.Condition.init(rawValue:)) != nil
            let namedApp = (arguments["app"] as? String) ?? defaultApp
            let tabWait = lowered == "wait_for" && (namedApp == nil
                || (!nativeWait && (arguments["label"] != nil || !BatchEffects.Wait.namesTarget(arguments)
                                    || namedApp.map(ActionPolicy.namesBrowser) == true)))
            let tabHover = lowered == "hover" && defaultApp == nil && arguments["app"] == nil
            // An explicit web step must never fall through to a native app when Chrome is unavailable.
            if lowered != "browser",
               (isWeb && browserShared.contains(browserName)) || (known.contains("browser")
                   && (browserOnly.contains(lowered) || tabHover || tabWait
                       || (lowered == "scroll_into_view" && defaultApp == nil && arguments["app"] == nil))) {
                arguments["web"] = nil
                if arguments["action"] == nil {
                    arguments["action"] = ["goto": "go", "navigate": "go"][browserName] ?? browserName
                }
                arguments["app"] = nil
                return [Step(tool: "browser", arguments: arguments)]
            }

            // {"tool": "wait_for", "text": "Done"} in a native app names no control or condition: it is the batch's own wait.
            let textWait = lowered == "wait_for" && arguments["condition"] == nil && arguments["label"] == nil
                && BatchEffects.Wait.namesTarget(arguments)
            let tool = textWait ? waitName : canonicalToolName(rawTool)
            let spelling = rawTool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if tool == "click" {
                try ArgumentNormalizer.validateClickIntent(arguments, spelling: spelling, number: number)
            }
            switch spelling {
            case "double_click", "doubleclick": arguments["click_count"] = arguments["click_count"] ?? 2
            case "right_click", "rightclick": arguments["mouse_button"] = arguments["mouse_button"] ?? "right"
            default: break
            }
            // press_menu with {"menu": "Go", "item": "Go to Folder…"} names the path in two parts.
            // Resolve nested paths in the same order as standalone calls
            // before the single-label fallback consumes any path segments.
            if tool == "press_menu" { ArgumentNormalizer.mergeMenuPath(&arguments) }
            if tool == "press_menu", arguments["path"] == nil {
                let parts = [arguments["menu"], arguments["item"], arguments["submenu"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
                if !parts.isEmpty { arguments["path"] = parts.joined(separator: " > ") }
                if parts.isEmpty, let label = arguments["label"] as? String { arguments["path"] = label }
                for key in ["menu", "item", "submenu"] { arguments.removeValue(forKey: key) }
            }
            // {"tool": "wait", "seconds": 1}: a plain pause is a settle wait.
            if tool == waitName, arguments["window"] == nil, arguments["text"] == nil, arguments["gone"] == nil, arguments["settle"] == nil {
                if let seconds = (arguments["seconds"] as? Double) ?? (arguments["seconds"] as? Int).map(Double.init) {
                    arguments["timeout_ms"] = try BatchEffects.Wait.milliseconds(seconds, perUnit: 1000)
                }
                arguments["settle"] = true
                // The caller asked for time to pass, not for a still screen: a playing video never settles.
                arguments["pause"] = true
                arguments.removeValue(forKey: "seconds")
            }
            guard tool != name else {
                throw ComputerUseError.invalidArguments("step \(number): a batch cannot contain another batch")
            }
            if tool == waitName {
                // Not an app tool: the batch itself polls the app's state (see BatchEffects.Wait).
                _ = try BatchEffects.Wait(arguments: arguments)
                if arguments["app"] == nil, let defaultApp { arguments["app"] = defaultApp }
                return [Step(tool: tool, arguments: arguments)]
            }
            guard known.contains(tool) else {
                throw ComputerUseError.invalidArguments(
                    "step \(number): unknown tool '\(rawTool)'. Use one of: \(known.sorted().joined(separator: ", "))"
                )
            }

            if arguments["app"] == nil, let defaultApp {
                arguments["app"] = defaultApp
            }
            return [Step(tool: tool, arguments: arguments)]
        }
        guard expanded.count <= limit else {
            throw ComputerUseError.invalidArguments(
                "these steps expand to \(expanded.count) actions; at most \(limit) per batch, so split the work"
            )
        }
        return expanded
    }

    /// `{"tool": "fill", "fields": {"To": "sam@x.com", "Subject": "Hi"}, "submit": "Send"}` becomes one
    /// set_value per field (by label) plus a click on `submit`. With `"web": true` it becomes browser
    /// type steps and a browser click instead. `fields` may also be an ordered list of
    /// {"label": ..., "value": ...}; an object's fields are filled in alphabetical order.
    static func expandFill(_ arguments: [String: Any], number: Int, defaultApp: String?, known: Set<String>) throws -> [Step] {
        var pairs: [(label: String, value: String)] = []
        if let list = arguments["fields"] as? [Any] {
            for entry in list {
                guard let field = entry as? [String: Any],
                      let label = (field["label"] ?? field["field"] ?? field["name"]) as? String, !label.isEmpty
                else {
                    throw ComputerUseError.invalidArguments("step \(number): each fill field needs a label and a value")
                }
                guard let value = field["value"], !(value is NSNull) else {
                    throw ComputerUseError.invalidArguments("step \(number): fill field '\(label)' needs a value (use \"\" to clear it)")
                }
                pairs.append((label, "\(value)"))
            }
        } else if let object = arguments["fields"] as? [String: Any] {
            for label in object.keys.sorted() {
                pairs.append((label, object[label].map { "\($0)" } ?? ""))
            }
        }
        guard !pairs.isEmpty else {
            throw ComputerUseError.invalidArguments(
                "step \(number): fill needs fields, e.g. {\"tool\": \"fill\", \"fields\": {\"To\": \"sam@x.com\"}, \"submit\": \"Send\"}"
            )
        }

        let web = (arguments["web"] as? Bool) == true || (arguments["browser"] as? Bool) == true
        if web, !known.contains("browser") {
            throw ComputerUseError.invalidArguments("step \(number): web fill needs the browser tool, which is not available")
        }
        let app = (arguments["app"] as? String) ?? defaultApp
        func appScoped(_ base: [String: Any]) -> [String: Any] {
            var scoped = base
            if let app { scoped["app"] = app }
            return scoped
        }

        var steps: [Step] = pairs.map { pair in
            web
                ? Step(tool: "browser", arguments: ["action": "type", "label": pair.label, "text": pair.value])
                : Step(tool: "set_value", arguments: appScoped(["label": pair.label, "value": pair.value]))
        }
        if let submit = arguments["submit"] as? String, !submit.isEmpty {
            steps.append(web
                ? Step(tool: "browser", arguments: ["action": "click", "label": submit])
                : Step(tool: "click", arguments: appScoped(["label": submit])))
        }
        return steps
    }

    /// `click "Send"`, `type_text "running late"`, `press_key Return`, `scroll #12 down`.
    /// One `step` row per executed step and one `episode` row for the batch. Receipt steps are appended in order and
    /// only the last one can be a stop, so receipt.steps[i] is steps[i]. Labels come from observed results only.
    /// Typed values and before/after text are never written.
    /// `doneWhen` and `window` (the window the batch started in, when recipes read it) add the batch's done_when and
    /// its window identity to every row. Both are optional, so older callers still write the same rows.
    static func learn(receipt: TrajectoryLog.BatchReceipt, steps: [Step], goal: String, app: String?, log: LearningLog,
                      doneWhen: [DoneCheck.Condition] = [], window: BatchRecipes.Window? = nil) {
        guard log.isEnabled else { return }
        LearningLog.$episodeID.withValue(UUID().uuidString) {
            let learningWindow = window.map(LearningWindow.init)
            for (index, executed) in receipt.steps.enumerated() where index < steps.count {
                let step = steps[index]
                let isLast = index == receipt.steps.count - 1
                log.append(LearningStepRow(
                    app: step.arguments["app"] as? String ?? app, tool: step.tool,
                    target_label: step.arguments["label"] as? String,
                    delivery_state: executed.deliveryState.rawValue,
                    failure_code: executed.failureCode?.rawValue,
                    verification: executed.observation?.rawValue,
                    done_when: isLast ? doneLabel(receipt.doneCheck) : nil,
                    n: receipt.number(at: index),
                    window: learningWindow
                ))
            }
            log.append(LearningEpisodeRow(
                app: app, goal: goal, outcome: episodeOutcome(receipt),
                done_when: LearningDoneWhen.rows(doneWhen), done: doneLabel(receipt.doneCheck), window: learningWindow
            ))
        }
    }

    private static func doneLabel(_ check: TrajectoryLog.BatchReceipt.DoneCheck) -> String? {
        switch check {
        case .verified: return "verified"
        case .weakEvidence: return "weak"
        case .unmet: return "unmet"
        case .notRequested, .skipped: return nil
        }
    }

    /// A stop wins; otherwise the done_when result. A batch with no done_when is "unchecked", never a success.
    private static func episodeOutcome(_ receipt: TrajectoryLog.BatchReceipt) -> String {
        if let stop = receipt.stop { return "stopped_" + stop.rawValue }
        return doneLabel(receipt.doneCheck) ?? "unchecked"
    }

    static func describe(_ step: Step) -> String {
        if step.tool == waitName, let wait = try? BatchEffects.Wait(arguments: step.arguments) {
            return "wait " + wait.summary
        }
        var parts = [step.tool]
        let arguments = step.arguments
        if step.tool == "browser", let action = arguments["action"] as? String {
            parts.append(action)
            if let url = arguments["url"] as? String { parts.append(url) }
        }
        if let label = arguments["label"] as? String {
            parts.append(quoted(label))
        } else if let labels = arguments["labels"] as? [String], !labels.isEmpty {
            parts.append(quoted(labels.joined(separator: " / ")))
        } else if let index = normalizedElementIndexArgument(arguments["element_index"]) {
            parts.append("#\(index)")
        } else if let x = arguments["x"], let y = arguments["y"] {
            parts.append("at \(x),\(y)")
        }
        if let key = arguments["key"] as? String { parts.append(key) }
        if let text = arguments["text"] as? String { parts.append(quoted(text)) }
        if let value = arguments["value"] as? String { parts.append("= " + quoted(value)) }
        if let direction = arguments["direction"] as? String { parts.append(direction) }
        return parts.joined(separator: " ")
    }

    /// The observation's state text, without settle notes ("Settled: ... (waited N ms)") whose numbers
    /// change on every read and would make an unchanged screen look changed.
    static func stateText(of observation: ToolCallResult) -> String {
        stateText(ofText: observation.textContent)
    }

    static func stateText(ofText text: String) -> String {
        text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("Settled:") && !$0.hasPrefix("Not settled:") && !$0.hasPrefix("Settle skipped:") }
            .joined(separator: "\n")
    }

    /// Whether any step uses a snapshot index, ref or coordinates (these go stale between reads,
    /// so such steps are not saved as recipes).
    static func usesPositionalTargets(_ steps: [Step]) -> Bool {
        steps.contains { step in
            ["element_index", "index", "ref", "from_index", "to_index", "x", "y", "from_x", "from_y", "to_x", "to_y"].contains { step.arguments[$0] != nil }
        }
    }

    static func firstLine(_ text: String, limit: Int = 300) -> String {
        let line = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? "no details"
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    static func clipped(_ text: String, limit: Int = 2_000) -> String {
        text.count > limit ? String(text.prefix(limit)) + "\n… (cut; use query for more)" : text
    }

    private static func quoted(_ text: String) -> String {
        let short = text.count > 40 ? String(text.prefix(40)) + "…" : text
        return "\"\(short)\""
    }
}

/// Defaults that keep each reply small enough for weak models. Each one can be switched back.
enum LeanDefaults {
    /// get_app_state returns a screenshot only when asked (`include_screenshot: true`): the numbered
    /// element list is usually enough and a screenshot costs far more tokens.
    /// `OPEN_COMPUTER_USE_DEFAULT_SCREENSHOT=1` restores a screenshot on every read.
    static var includeScreenshot: Bool {
        let value = GodspeedSettings.environment["OPEN_COMPUTER_USE_DEFAULT_SCREENSHOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "0"
        return ["1", "true", "yes", "on"].contains(value)
    }

    /// How long a batch's final look waits while the window shows a busy sign (spinner, page loading).
    /// A window showing none is read at once.
    static let batchSettleMs = 1_500
}

/// Remembers the last observation per app so a batch that changed nothing can say so.
final class BatchObservationMemory: @unchecked Sendable {
    /// Per agent (see `ClientScope`): "unchanged since your last batch" and failure counts are this agent's own.
    static var shared: BatchObservationMemory { scoped.current }
    private static let scoped = ScopedStore<BatchObservationMemory>(make: { _ in BatchObservationMemory() })

    private let lock = NSLock()
    private var lastObservationHash: [String: Int] = [:]
    private var lastStateText: [String: String] = [:]

    /// The last full state text the model saw for `app` (set by top-level reads and batch replies).
    func shownText(app: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return lastStateText[app.lowercased()]
    }

    /// Records the full diff baseline for the last observation delivered to the model.
    func recordShown(app: String, text: String) {
        lock.lock()
        defer { lock.unlock() }
        lastStateText[app.lowercased()] = text
    }

    func clearShown(app: String) {
        lock.lock()
        defer { lock.unlock() }
        lastStateText[app.lowercased()] = nil
    }

    private var lastPicture: [String: (hash: Int, window: UInt32, at: TimeInterval, repeated: Bool)] = [:]
    static let pictureLifetime: TimeInterval = 180

    /// The same picture of the same window says nothing new and costs more than most replies, so a line takes its
    /// place. An agent that asks once more gets it: its first copy may be gone from the conversation.
    func withoutRepeatedPicture(_ reply: ToolCallResult, app: String, fresh: Bool,
                                now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ToolCallResult {
        let pictures = reply.content.compactMap { $0.dictionary["type"] as? String == "image" ? $0.dictionary["data"] as? String : nil }
        guard !reply.isError, pictures.count == 1, let state = LeanOutput.stateText(of: reply),
              let window = HandoffTool.observedWindowID(in: state) else { return reply }
        lock.lock()
        defer { lock.unlock() }
        let key = app.lowercased(), hash = pictures[0].hashValue
        if !fresh, let last = lastPicture[key], !last.repeated, last.hash == hash, last.window == window,
           now - last.at < Self.pictureLifetime {
            lastPicture[key]?.repeated = true
            return reply.replacingContent(reply.content.map {
                $0.dictionary["type"] as? String == "image"
                    ? .text("Screenshot identical to the last one you got of this window. Ask again to get it anyway.") : $0
            })
        }
        lastPicture[key] = (hash, window, now, false)
        return reply
    }
    private var failures: [String: (step: String, count: Int)] = [:]

    /// Stores `hash` for `app` and returns the hash stored before it.
    func exchange(app: String, hash: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let previous = lastObservationHash[app]
        lastObservationHash[app] = hash
        return previous
    }

    /// Records how a batch on `app` ended and returns how many batches in a row failed on this same
    /// step (1 for a first failure, 0 when the batch succeeded).
    func recordOutcome(app: String, failedStep: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let failedStep else {
            failures[app] = nil
            return 0
        }
        let count = failures[app]?.step == failedStep ? (failures[app]?.count ?? 0) + 1 : 1
        failures[app] = (failedStep, count)
        return count
    }
}

extension ComputerUseToolDispatcher {
    /// Whether a step opens a dialog or editor that only takes input while its app is in front: a
    /// press_menu of such an item (Save, Export, New Folder, a title ending "…"), or a command chord that
    /// presses one.
    func stepOpensDialog(_ step: BatchTool.Step, pid: pid_t) -> Bool {
        opensDialog(tool: step.tool, arguments: step.arguments, pid: pid)
    }

    /// The same test for a tool and its arguments, whether a batch step or a direct press_menu / press_key call.
    func opensDialog(tool: String, arguments: [String: Any], pid: pid_t) -> Bool {
        if tool == "press_menu" {
            if let path = arguments["path"] as? String, let titles = try? menuPathTitles(path) {
                return FocusBorrow.menuPathOpensDialog(titles)
            }
            if let titles = arguments["path"] as? [String] {
                return FocusBorrow.menuPathOpensDialog(titles)
            }
            return false
        }
        if tool == "press_key", let key = arguments["key"] as? String, let title = FocusBorrow.menuTitle(forKey: key, pid: pid) {
            return FocusBorrow.menuTitleOpensDialog(title)
        }
        return false
    }

    /// One structural check for a new plan and for a reconstructed continuation.
    /// Continuations must pass it before consuming their single-use checkpoint.
    static func preflightBatchTargets(_ steps: [BatchTool.Step], continuing record: BatchResume.Record? = nil,
                                      visit: (Int) -> Void = { _ in }) throws {
        // Check explicit target arguments before any step can change an app or a page.
        for (offset, step) in steps.enumerated() {
            visit(offset)
            do {
                if step.tool != BatchTool.waitName, step.tool != "browser" {
                    try NativeStepValidation.validate(step.tool, arguments: step.arguments)
                }
                if step.tool == BatchTool.waitName { _ = try BatchEffects.Wait(arguments: step.arguments) }
                if step.tool == HandoffTool.name { _ = try HandoffTool.parse(step.arguments) }
                _ = try NativeSnapshotRefs.argument(in: step.arguments, tool: step.tool)
                if try validatedQueryWindowID(step.arguments["window_id"]) != nil,
                   !ArgumentNormalizer.windowBoundTools.contains(step.tool),
                   step.tool != "query", step.tool != "get_app_state", step.tool != HandoffTool.name {
                    throw ComputerUseError.invalidArguments("\(step.tool) cannot be bound to a native window")
                }
                if step.tool == "browser" {
                    let tabID = try Self.validatedBrowserTabID(step.arguments["tab_id"])
                    let action = (step.arguments["action"] as? String)?
                        .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                    if ["close_tab", "use_tab", "claim", "claim_tab", "switch"].contains(action), tabID == nil {
                        throw ComputerUseError.invalidArguments("browser \(action) needs an explicit tab_id")
                    }
                }
            } catch let error as ComputerUseError {
                let number = record?.pending[offset].number ?? offset + 1
                if case .backgroundUnsupported(let why) = error {
                    throw ComputerUseError.backgroundUnsupported("step \(number): \(why)")
                }
                if case .invalidArguments(let detail) = error {
                    throw ComputerUseError.invalidArguments("step \(number): \(detail)")
                }
                throw ComputerUseError.invalidArguments("step \(number): \(error.errorDescription ?? String(describing: error))")
            }
        }
    }

    func runBatch(arguments: [String: Any], inheritedDeadline: TimeInterval? = nil,
                  validatedHandoffRecipe: BatchRecipes.Recipe? = nil) throws -> ToolCallResult {
        if let raw = arguments["inspect_resume"] {
            guard let token = raw as? String, !token.isEmpty,
                  Set(arguments.keys).isSubset(of: ["inspect_resume", "strict_background"]) else {
                throw ComputerUseError.invalidArguments("Send only inspect_resume with the checkpoint token. Inspection does not run steps or consume the token.")
            }
            try BatchResume.checkRequest(deadline: inheritedDeadline)
            let inspection = try BatchResume.inspect(token)
            try BatchResume.checkRequest(deadline: inheritedDeadline)
            return try BatchResume.inspection(of: inspection.record, consumed: inspection.consumed)
        }
        guard arguments["resume"] != nil else {
            return try runBatchPlan(arguments: arguments, inheritedDeadline: inheritedDeadline,
                                    validatedHandoffRecipe: validatedHandoffRecipe)
        }
        // A resumed batch keeps the stopped batch's goal, done_when and window pin, and runs only the steps
        // that never ran. A step that may have been sent is never included (see BatchResume).
        let allowed: Set<String> = ["resume", "values", "strict_background", "screenshot", "compact", "effects", "return_state"]
        guard let token = arguments["resume"] as? String, Set(arguments.keys).isSubset(of: allowed),
              arguments["values"] == nil || arguments["values"] is [String: Any] else {
            throw ComputerUseError.invalidArguments("A resume takes its steps, app and window from the stopped batch. Send only resume, plus values if the batch needs them.")
        }
        try BatchResume.checkRequest(deadline: inheritedDeadline)
        let record = try BatchResume.load(token)
        try record.requireClearHistory()
        guard !record.pending.isEmpty, let app = record.app, app != "browser",
              !record.pending.contains(where: { $0.tool == "browser" }),
              !record.sent.contains(where: { $0.tool == "browser" }) else {
            throw ComputerUseError.notSent("Read the target again and send the remaining steps explicitly; this token has no native window binding.")
        }
        let resumedValues = arguments["values"] as? [String: Any] ?? [:]
        let resumedCompletion = try BatchResume.completionArguments(of: record, values: resumedValues)
        let strict = StrictBackground.enabled() || record.strictBackground == true
        let background = backgroundOnlyMode() || record.backgroundOnly == true
        return try BackgroundContinuation.$required.withValue(background) {
            try StrictBackground.$requested.withValue(strict) {
                let steps = try BatchTool.binding(BatchResume.steps(of: record, values: resumedValues),
                                                 to: record.targetWindowID, app: app)
                try Self.preflightBatchTargets(steps, continuing: record)
                let live = BatchResume.liveState(app: record.app, windowID: record.targetWindowID)
                try BatchResume.check(record, now: Date(), liveProcessID: live.processID, liveWindowID: live.windowID,
                                      liveProcessLaunchDate: live.processLaunchDate)
                for step in steps {
                    let normalized = ArgumentNormalizer.normalize(tool: step.tool, arguments: step.arguments, lastApp: app)
                    if let window = try validatedQueryWindowID(normalized["window_id"]), window != live.windowID {
                        throw ComputerUseError.windowChanged(window)
                    }
                }
                // A fresh read before anything is sent. A failed read keeps the token for another try.
                var readArguments: [String: Any] = ["app": app, "include_screenshot": false]
                if let windowID = record.windowID ?? record.originalWindowID { readArguments["window_id"] = NSNumber(value: windowID) }
                let monitor = AXChangeMonitor.shared
                let tracksBaseline = BatchEffects.isEnabled && (arguments["effects"] as? Bool) != false
                    && record.windowID == nil
                    && !steps.contains { $0.arguments["window_id"] != nil || $0.arguments["ref"] != nil }
                let generation = tracksBaseline ? live.processID.map { monitor.track($0) } : nil
                let read = callToolAsResult(name: "get_app_state", arguments: readArguments)
                if read.isError { return read }
                let preflightState = LeanOutput.stateText(of: read)
                if let pid = live.processID, let generation {
                    monitor.finishRead(pid: pid, startedAt: generation,
                                       complete: preflightState.map(BatchEffects.Watch.isComplete) ?? false)
                }
                let afterRead = BatchResume.liveState(app: app, windowID: record.targetWindowID)
                try BatchResume.check(record, now: Date(), liveProcessID: afterRead.processID, liveWindowID: afterRead.windowID,
                                      liveProcessLaunchDate: afterRead.processLaunchDate)
                try BatchResume.claim(token, deadline: inheritedDeadline, expected: record)
                var planArguments: [String: Any] = ["goal": record.safeGoal, "remember": false]
                if let app = record.app { planArguments["app"] = app }
                if let windowID = record.targetWindowID { planArguments["window_id"] = NSNumber(value: windowID) }
                if let resumedCompletion { planArguments["done_when"] = resumedCompletion }
                for key in ["screenshot", "compact", "effects", "return_state"] { planArguments[key] = arguments[key] }
                let result = try OperationJournal.withBatchGoal(record.safeGoal) {
                    try runBatchPlan(arguments: planArguments, inheritedDeadline: inheritedDeadline,
                                     resumed: (record, steps, preflightState, generation))
                }
                if let receipt = result.batchReceipt {
                    do { try BatchResume.closeClaim(record, receipt: receipt) }
                    catch {
                        // This is a storage error *after* input. Never turn delivery into a retryable failure.
                        return result.replacingContent(result.content + [.text("The consumed checkpoint could not save its final receipt. Keep this reply and inspect the app before continuing.")])
                    }
                }
                return result
            }
        }
    }

    private func runBatchPlan(arguments: [String: Any], inheritedDeadline: TimeInterval? = nil,
                              validatedHandoffRecipe: BatchRecipes.Recipe? = nil,
                              resumed: (record: BatchResume.Record, steps: [BatchTool.Step], state: String?, generation: UInt64?)? = nil) throws -> ToolCallResult {
        let clock = ProcessInfo.processInfo
        let startedAt = clock.systemUptime
        let startedOnDisk = Date()
        let deadline = min(startedAt + BatchTool.timeBudget, inheritedDeadline ?? .infinity)
        // Leave a small portion of the same budget for recovery and completion evidence.
        let duration = max(0, deadline - startedAt)
        let actionDeadline = deadline - min(3, duration / 10)
        let defaultApp = (arguments["app"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let wantsScreenshot = (arguments["screenshot"] as? Bool) ?? false
        let goal = (arguments["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let foreground = (arguments["foreground"] as? Bool) ?? false
        if foreground && backgroundOnlyMode() {
            throw ComputerUseError.backgroundUnsupported("This Godspeed connection is background-only and will never bring an app in front.")
        }
        var pinnedWindow = try validatedQueryWindowID(arguments["window_id"])
        let automaticPin: Bool
        if let value = arguments["pin_window"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw ComputerUseError.invalidArguments("pin_window must be true or false.")
            }
            automaticPin = flag.boolValue
        } else {
            automaticPin = false
        }
        let stepLimit: Int
        if let value = arguments["extended"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw ComputerUseError.invalidArguments("extended must be true or false.")
            }
            if flag.boolValue {
                guard automaticPin, arguments["templates"] != nil else {
                    throw ComputerUseError.invalidArguments("extended requires pin_window: true and templates.")
                }
                stepLimit = BatchTool.maxExtendedSteps
            } else {
                stepLimit = BatchTool.maxSteps
            }
        } else {
            stepLimit = BatchTool.maxSteps
        }
        if automaticPin {
            guard pinnedWindow == nil, defaultApp != nil, !foreground, resumed == nil,
                  (arguments["steps"] as? [Any])?.isEmpty == false else {
                throw ComputerUseError.invalidArguments("pin_window requires app and explicit steps. Omit window_id and foreground.")
            }
        }
        if pinnedWindow != nil {
            let hasSteps = resumed.map { !$0.steps.isEmpty }
                ?? ((arguments["steps"] as? [Any]).map { !$0.isEmpty } ?? false)
            guard defaultApp != nil, !foreground, hasSteps else {
                throw ComputerUseError.invalidArguments("A window-bound batch requires app and explicit steps, and must run in the background.")
            }
        }
        // Parsed first: a malformed done_when fails the call before any step runs.
        var doneConditions = try DoneCheck.parse(arguments["done_when"])

        var lines: [String] = []
        var successfulCheckpoints: [Int: Int] = [:]
        if let resumed {
            lines.append("Resumed steps \(BatchResume.ranges(resumed.record.pending.map(\.number))) of \(resumed.record.total).")
        }
        // Focus borrowed for this batch: whole-batch (foreground: true) or per dialog step (see FocusBorrow).
        let focus = FocusBorrowSession()
        defer { focus.close() }

        // Preserve a policy refusal if a recipe cannot inspect its saved target.
        var recipeReadRefusal: ToolCallResult?
        let recipeRun = BatchRecipes.Run(goal: goal, values: arguments["values"], app: defaultApp) { [self] app in
            guard clock.systemUptime < actionDeadline else { return nil }
            var readArgs: [String: Any] = ["app": app, "include_screenshot": false]
            if automaticPin { readArgs["window_id"] = pinnedWindow }
            let result = callToolAsResult(name: "get_app_state", arguments: readArgs)
            if result.failureCode?.isActionRefusal == true { recipeReadRefusal = result }
            return result.isError ? nil : LeanOutput.stateText(of: result)
        }
        recipeRun.store = recipeStore
        // A goal with no steps replays the recipe saved for it.
        var rawSteps = arguments["steps"]
        if let definitions = arguments["templates"] {
            guard automaticPin else {
                throw ComputerUseError.invalidArguments("templates requires pin_window: true.")
            }
            rawSteps = try BatchTool.expandTemplates(rawSteps, definitions: definitions, limit: stepLimit)
        }
        var replayed: BatchRecipes.Recipe?
        if resumed == nil, (rawSteps == nil || (rawSteps as? [Any])?.isEmpty == true), !goal.isEmpty, BatchRecipes.isEnabled {
            // Both entry points check the current window, version and slots before loading steps.
            let lookup = recipeRun.lookup(app: defaultApp)
            if let recipeReadRefusal { return recipeReadRefusal }
            switch lookup {
            case .blocked(let reason):
                throw ComputerUseError.invalidArguments(reason)
            case .match(let recipe):
                guard !foreground, defaultApp != nil,
                      pinnedWindow == nil || pinnedWindow == recipe.window?.id,
                      validatedHandoffRecipe == nil || validatedHandoffRecipe?.version == recipe.version,
                      doneConditions.isEmpty || doneConditions == recipe.doneWhen else {
                    throw ComputerUseError.invalidArguments("Confirm the original app, background mode and done_when, or provide fresh steps.")
                }
                doneConditions = recipe.doneWhen
                recipeRun.doneWhen = doneConditions
                if let alreadySatisfied = recipeRun.alreadySatisfied() { return alreadySatisfied }
                replayed = recipe
                rawSteps = try recipeRun.replaySteps(recipe)
                lines.append("Replaying the verified recipe for \"\(recipe.goal)\".")
            case .missing:
                // No steps and no recipe, but an app: the model wants to look. Read it instead of failing a turn.
                if let app = defaultApp, clock.systemUptime < deadline {
                    let state = callToolAsResult(name: "get_app_state", arguments: ["app": app])
                    return ToolCallResult(
                        content: [.text("No steps and no saved recipe for \"\(goal)\", so this is the app's current state.")] + state.content,
                        isError: state.isError,
                        batchReceipt: .init(
                            totalSteps: 0, observation: state.isError ? .failed : .returned,
                            doneCheck: doneConditions.isEmpty ? .notRequested : .skipped
                        ),
                        failureCode: state.failureCode
                    )
                }
                throw ComputerUseError.invalidArguments(
                    "No replay is available. Provide the app and fresh steps with a deterministic done_when."
                )
            }
        }
        recipeRun.doneWhen = doneConditions
        let parsedSteps: [BatchTool.Step]
        if let resumed { parsedSteps = resumed.steps }
        else { parsedSteps = try BatchTool.parseSteps(rawSteps, defaultApp: defaultApp, limit: stepLimit) }
        if replayed != nil, let defaultApp, !parsedSteps.allSatisfy({ HandoffTool.isSafeRecipeStep($0, app: defaultApp) }) {
            throw ComputerUseError.invalidArguments("Some saved steps need fresh instructions. Read the app and provide explicit steps.")
        }
        if doneConditions.contains(where: { if case .control = $0 { return true }; return false }),
           parsedSteps.last?.tool == "browser" {
            throw ComputerUseError.invalidArguments("A control state check needs a native target. Use browser control_state on a page.")
        }
        // A bad later step must be rejected before the first window lookup or write.
        // Validate window-bound structure here, then apply the live auto-pin after its read.
        if resumed == nil {
            let inspection = try BatchTool.binding(parsedSteps, to: pinnedWindow, app: defaultApp)
            var candidate = 0
            do {
                try Self.preflightBatchTargets(inspection) { candidate = $0 }
            } catch let error as ComputerUseError {
                // An invalid reference never entered the step executor. Preserve
                // the argument error and never fabricate a step receipt for it.
                guard error.deliveryState == .notSent, inspection[candidate].arguments["ref"] == nil else { throw error }
                let rejected = TrajectoryLog.BatchReceipt.Step(failureCode: TrajectoryLog.failureCode(error: error), observation: .notSent,
                                                               deliveryState: .notSent)
                let receipt = TrajectoryLog.BatchReceipt(totalSteps: inspection.count, steps: [rejected], stop: .stepFailure,
                    doneCheck: doneConditions.isEmpty ? .notRequested : .skipped,
                    originalStepNumbers: [candidate + 1], originalTotalSteps: inspection.count)
                return ToolCallResult(content: ToolCallResult.failureReply(error).content, isError: true,
                                      batchReceipt: receipt, deliveryState: .notSent)
            }
        }
        var pinObservation: BatchCompletion.Observation?
        var checkpointSnapshot: AppSnapshot?
        let pinArithmetic = backgroundOnlyMode() && !foreground && pinnedWindow == nil
            && arguments["pin_window"] == nil && arguments["effects"] == nil
            && (arguments["compact"] as? Bool) == true && goal.isEmpty
            && resumed == nil && replayed == nil && arguments["remember"] == nil
            && BatchTool.calculatorKeySequence(parsedSteps, app: defaultApp, checks: doneConditions)
        if automaticPin || pinArithmetic, let app = defaultApp {
            if automaticPin {
                try BatchTool.validateAutomaticPin(parsedSteps, app: app, background: backgroundOnlyMode())
            }
            try RequestCancellation.check()
            guard clock.systemUptime < actionDeadline else {
                throw ComputerUseError.notSent("The batch budget expired before observing the window.")
            }
            try authorizeNativeAction(name: "get_app_state", arguments: ["app": app, "include_screenshot": false])
            let (id, snapshot) = try ToolTelemetry.measure(.verify) {
                try service.observeWindowForBatch(app: app)
            }
            if pinArithmetic {
                guard snapshot.app.bundleIdentifier == "com.apple.calculator",
                      BatchTool.calculatorDisplay(snapshot.renderedText) != nil else {
                    throw ComputerUseError.notSent("Cannot bind a unique Calculator display. Read the window first.")
                }
                ToolTelemetry.current?.add("calculator_pinned_keys", Double(parsedSteps.count))
            }
            pinnedWindow = id
            if (arguments["return_state"] as? Bool) == false, replayed == nil, resumed == nil {
                checkpointSnapshot = snapshot
            }
            if doneConditions.contains(where: \.needsVerificationScreen) {
                pinObservation = BatchCompletion.native(snapshot: snapshot)
            }
        }
        let steps = try BatchTool.binding(parsedSteps, to: pinnedWindow, app: defaultApp)
        // Ref steps already own an exact observation. Background focus and
        // effect reads must not replace it before the ref can be used.
        let hasPinnedSteps = pinnedWindow != nil || steps.contains { $0.arguments["window_id"] != nil || $0.arguments["ref"] != nil }
        if hasPinnedSteps && foreground {
            throw ComputerUseError.invalidArguments("A window-bound step requires a background batch.")
        }
        // Only a validated, mutating batch with a goal and no deterministic check can ask for a hint.
        let mayUseReferee = Referee.isEnabled && !goal.isEmpty && doneConditions.isEmpty
            && steps.contains { !$0.isReadOnly }
        if mayUseReferee { Referee.warmInBackground() }
        let remember = arguments["remember"] as? Bool
        let savePinned = automaticPin && recipeRun.active && remember == true && resumed == nil
            && arguments["values"] == nil && arguments["templates"] == nil
            && BatchRecipes.canRememberPinned(app: defaultApp ?? "", goal: goal, steps: parsedSteps,
                                              checks: doneConditions)
        recipeRun.recordedPin = savePinned ? pinnedWindow : nil
        recipeRun.canSave = (!hasPinnedSteps || savePinned) && !BatchTool.usesPositionalTargets(steps)
            && (remember == true || (remember != false && !doneConditions.isEmpty))
            && steps.contains { !BatchTool.readOnlyTools.contains($0.tool) && $0.tool != BatchTool.waitName }
        let resumeApps = steps.compactMap { step in
            ArgumentNormalizer.normalize(tool: step.tool, arguments: step.arguments, lastApp: defaultApp)["app"] as? String
        }
        let resumeApp = defaultApp ?? resumeApps.first
        let resumeStart = BatchResume.liveState(app: resumeApp, windowID: pinnedWindow ?? replayed?.window?.id)
        var receipt = TrajectoryLog.BatchReceipt(
            totalSteps: steps.count, doneCheck: doneConditions.isEmpty ? .notRequested : .skipped,
            originalStepNumbers: resumed?.record.pending.map(\.number), originalTotalSteps: resumed?.record.total
        )
        func remainingNumbers(from offset: Int) -> String {
            if let original = receipt.originalStepNumbers { return BatchResume.ranges(Array(original.dropFirst(offset))) }
            return "\(offset + 1)-\(steps.count)"
        }
        func markStepObservation(_ observation: BatchEffects.Receipt) {
            receipt.steps[receipt.steps.count - 1].observation = observation
        }
        // Per-click outcome for the step receipt (ClickVerifier). Never triggers a retry.
        func markStepVerdict(_ verdict: ClickVerifier.Verdict?) {
            guard let verdict, !receipt.steps.isEmpty else { return }
            receipt.steps[receipt.steps.count - 1].verification = verdict
        }
        var failed = false
        var lastApp = defaultApp
        var changedSomething = false
        var trailingObservation: ToolCallResult?
        var browserImages: [ToolResultContentItem] = []
        var lastStepReturnedBrowserImage = false
        var lastStepText = ""
        var lastResultText = ""
        // Learning rows for this batch, written on every exit below (see learn). Reads only what the batch computed.
        // The window comes from the batch's starting state, when recipes read it. done_when is the batch's final value.
        defer {
            BatchTool.learn(receipt: receipt, steps: steps, goal: goal, app: defaultApp ?? lastApp, log: LearningLog.shared,
                            doneWhen: doneConditions, window: BatchRecipes.Window(state: recipeRun.startingState))
        }
        var lastAttemptedStep: BatchTool.Step?
        var localHandoffMetrics: [String: Int] = [:]
        var lastBrowserContinuationTab: Int?
        var stepResults: [(step: String, result: String)] = []
        // One batch holds the shared agent, so other agents wait for it; a batch that runs long is cut short
        // between steps and says which steps are left.
        var stoppedForTime = false
        func stopIfOutOfTime(before offset: Int) -> Bool {
            guard clock.systemUptime >= actionDeadline else { return false }
            lines.append("The action budget elapsed before step \(receipt.number(at: offset)). Steps \(remainingNumbers(from: offset)) were not run.")
            stoppedForTime = true
            receipt.stop = .timeBudget
            return true
        }

        // Preserve existing step rows and report the first step that never ran.
        // A batch that stopped with steps left keeps them under a resume token (see BatchResume).
        var resumeAppended = false
        var resumeBrowserTabs: [Int: Int] = [:]
        func appendResumeToken() {
            guard !resumeAppended, receipt.stop != nil else { return }
            resumeAppended = true
            let singleApp = resumeApp.flatMap { candidate in
                resumeApps.allSatisfy { BatchRecipes.sameApp(candidate, $0) } ? candidate : nil
            }
            guard let record = BatchResume.record(steps: steps, receipt: receipt, goal: goal, doneWhen: arguments["done_when"],
                                                  app: singleApp, windowID: pinnedWindow, processID: resumeStart.processID,
                                                  originalWindowID: resumeStart.windowID, browserTabs: resumeBrowserTabs,
                                                  requiresFreshSteps: replayed != nil, continuing: resumed?.record,
                                                  processLaunchDate: resumeStart.processLaunchDate) else {
                lines.append("Checkpoint unavailable. Inspect the app and the step receipts before continuing.")
                return
            }
            do { try BatchResume.save(record) } catch {
                lines.append("Checkpoint unavailable. Progress could not be saved. Inspect the app and the step receipts before continuing.")
                return
            }
            lines += BatchResume.replyLines(for: record)
        }
        func stopIfCancelled() -> Bool {
            guard RequestCancellation.requested else { return false }
            if receipt.stop != .cancelled {
                lines.append("Request cancelled.")
                let next = receipt.steps.count
                if next < steps.count { lines.append("Steps \(remainingNumbers(from: next)) were not run.") }
                receipt.stop = .cancelled
                stoppedForTime = true
            }
            return true
        }

        // Per-step effects and window continuity (BatchEffects). One extra read of the app per mutating step,
        // switched off for the batch when the app reads slowly or with effects: false.
        // An intermediate snapshot must not replace the observation used by a pinned action.
        let clickApp = defaultApp ?? (steps.first?.arguments["app"] as? String)
        let simpleClicks = steps.count > 1 && steps.allSatisfy {
            $0.tool == "click" && !ActionOptions.usesStrictRoute($0.tool, $0.arguments)
                && ($0.arguments["app"] as? String) == clickApp
        }
        // A clean click sequence needs only its final state. A verified goal can omit that state too.
        let compactReply = (arguments["compact"] as? Bool) ?? (simpleClicks || !doneConditions.isEmpty)
        let calculatorLabelSequence = simpleClicks
            && ["calculator", "com.apple.calculator"].contains(clickApp?.lowercased() ?? "")
            && steps.allSatisfy { ($0.arguments["label"] as? String)?.isEmpty == false }
        let effectsOn = !hasPinnedSteps && BatchEffects.isEnabled
            && ((arguments["effects"] as? Bool) ?? !calculatorLabelSequence)
        var effectBudget = BatchEffects.ReadBudget()
        var watchApp: String?
        var watchState: String?
        var boundWindow: BatchEffects.WindowSig?
        var movedTo: String?
        /// The window the batch's element numbers belong to, read from the window list. Kept current while the
        /// effect reads run, and checked before element steps once they stop.
        var boundIdentity: BatchEffects.WindowIdentity?
        var goneReported = Set<Int>()
        // The last input step and the app's sheet and dialog count before it ran (PreInputGuard).
        var surfaceBaseline: PreInputGuard.Baseline?
        var pendingLastEffect: (app: String, before: String, position: Int, line: Int, tool: String, target: String)?
        var failedNumber = 0
        var calculatorEqualsBefore: String?
        var calculatorTimeoutLine: Int?
        func windowID(_ app: String) -> UInt32? {
            (try? AppDiscovery.resolveRunning(app)).flatMap { ElementNumbering.forApp(pid: $0.pid).currentWindowID }
        }
        func resumeEffectBaseline(app: String) -> (text: String, sig: BatchEffects.WindowSig)? {
            guard let resumed, let resumeApp = resumed.record.app, BatchRecipes.sameApp(resumeApp, app),
                  let state = resumed.state, let pid = resumed.record.processID,
                  let token = resumed.generation, BatchTool.runningPid(app) == pid,
                  let current = BatchTool.windowIdentity(app: app),
                  let sig = BatchEffects.Watch.resumeSignature(
                    state: state, liveWindowID: current.id,
                    quiet: AXChangeMonitor.shared.mayReuseQuietRead(pid: pid, purpose: .effectCheck, generation: token)
                  ) else { return nil }
            return (state, sig)
        }
        var waitReadRefusal: ToolCallResult?
        func readWatch(_ app: String, settleMs: Int, optionalEffect: Bool = true) -> BatchEffects.Watch? {
            if optionalEffect, effectBudget.exhausted || clock.systemUptime >= actionDeadline { return nil }
            let began = clock.systemUptime
            var readArguments: [String: Any] = ["app": app, "include_screenshot": NSNumber(value: false)]
            let targetWindowID = app == defaultApp ? pinnedWindow ?? replayed?.window?.id : nil
            if let targetWindowID { readArguments["window_id"] = targetWindowID }
            if settleMs > 0 { readArguments["settle_ms"] = settleMs }
            // Track the app so a notification after this read marks it dirty for a later quiet-read check.
            let readPid = BatchTool.runningPid(app)
            let readToken = readPid.map { AXChangeMonitor.shared.track($0) }
            let read = ToolTelemetry.measure(.settle) {
                TimingLog.measure(optionalEffect ? "batch.effect_read" : "batch.wait_read") {
                    callToolAsResult(name: "get_app_state", arguments: readArguments)
                }
            }
            if !optionalEffect, read.failureCode?.isActionRefusal == true { waitReadRefusal = read }
            let text = read.isError ? nil : LeanOutput.stateText(of: read)
            if optionalEffect {
                effectBudget.record(seconds: clock.systemUptime - began, settleMs: settleMs, observed: text != nil)
                if effectBudget.exhausted {
                    lines.append("   (optional effect checks paused for the rest of this batch)")
                }
            }
            if let readPid, let readToken {
                AXChangeMonitor.shared.finishRead(pid: readPid, startedAt: readToken,
                                                  complete: text.map(BatchEffects.Watch.isComplete) ?? false)
            }
            guard let text else { return nil }
            return .init(text: text, sig: BatchEffects.windowSig(state: text, id: targetWindowID ?? windowID(app)), result: read)
        }
        /// Effect and window lines for a step that took `before` to `after`; follows a dialog, remembers a move.
        /// `noEffect` is true when the step should have changed something and nothing visible did: the step
        /// line then ends with "no effect seen" instead of a separate "no visible change" line.
        /// Click-like steps are judged by ClickVerifier instead: "no effect" needs complete, same-window reads.
        func effectLines(before: String, after: String, sig: BatchEffects.WindowSig, tool: String, target: String = "")
            -> (lines: [String], noEffect: Bool, verdict: ClickVerifier.Verdict?) {
            var raw = BatchEffects.effectLines(before: before, after: after, reportedGone: &goneReported)
            var noEffect = BatchEffects.sawNoChange(raw) && BatchEffects.expectsVisibleChange(tool: tool)
            var verdict: ClickVerifier.Verdict?
            if ClickVerifier.applies(tool: tool) {
                let windowChanged = boundWindow.map { BatchEffects.compare(bound: $0, now: sig) != .same } ?? false
                let judged = ClickVerifier.verdict(
                    before: before, after: after, beforeWindowID: boundWindow?.id, afterWindowID: sig.id,
                    windowChanged: windowChanged, effectLines: raw,
                    events: SemanticChanges.events(before: before, after: after))
                verdict = judged
                noEffect = judged == .noEffectSeen
                if BatchEffects.sawNoChange(raw) { raw = [] }
            }
            if noEffect { raw = [] }
            var result = raw.map { "   " + $0 }
            if noEffect, ClickVerifier.applies(tool: tool) {
                result.append("   " + ClickVerifier.noEffectLine(tool: tool, target: target))
            }
            if let bound = boundWindow {
                switch BatchEffects.compare(bound: bound, now: sig) {
                case .same:
                    movedTo = nil
                case .dialog(let note):
                    result.append("   " + note)
                    boundWindow = sig
                    movedTo = nil
                case .moved(let title):
                    movedTo = title
                    result.append("   windows: now \"\(title)\", not the window this batch started in")
                }
            }
            return (result, noEffect, verdict)
        }

        // These private baseline reads leave the caller's window and element references in place.
        let needsVerificationScreen = doneConditions.contains(where: \.needsVerificationScreen)
        let needsVerificationURL = doneConditions.contains(where: \.needsVerificationURL)
        let needsVerificationFields = doneConditions.contains {
            switch $0 {
            case .field, .fieldChanged: return true
            default: return false
            }
        }
        func completionObservation(step: BatchTool.Step?, app: String?, window: UInt32?, tab: Int?) -> BatchCompletion.Observation? {
            guard clock.systemUptime < deadline else { return nil }
            if step?.tool == "browser", needsVerificationScreen || needsVerificationURL {
                return BatchCompletion.browser(tabID: tab, needsText: needsVerificationScreen,
                                               needsFields: needsVerificationFields, deadline: min(deadline, clock.systemUptime + 4))
            }
            guard needsVerificationScreen, let app, !RequestCancellation.requested,
                  (try? requireUsableComputerUseSession()) != nil,
                  (try? authorizeNativeAction(name: "get_app_state", arguments: ["app": app, "include_screenshot": false])) != nil
            else { return nil }
            return BatchCompletion.native(app: app, windowID: window)
        }
        let completionBaseline: BatchCompletion?
        if doneConditions.contains(where: \.needsVerificationBaseline), clock.systemUptime < actionDeadline {
            let finalStep = steps.last
            let finalApp = steps.reversed().compactMap { $0.arguments["app"] as? String }.first ?? lastApp
            let window = replayed?.window?.id ?? pinnedWindow ?? (try? validatedQueryWindowID(finalStep?.arguments["window_id"]))
                ?? finalStep.flatMap { observedNativeRefWindow(in: $0.arguments) }
            let tab = try? Self.validatedBrowserTabID(finalStep?.arguments["tab_id"])
            // The pin read was taken before input, on the same target.
            let before = pinObservation ?? ToolTelemetry.measure(.verify) {
                    completionObservation(step: finalStep, app: finalApp, window: window, tab: tab)
                }
            completionBaseline = BatchCompletion(conditions: doneConditions, startedAt: startedOnDisk, before: before)
        } else {
            completionBaseline = nil
        }

        for (offset, plannedStep) in steps.enumerated() {
            let number = receipt.number(at: offset)
            if stopIfCancelled() || stopIfOutOfTime(before: offset) { break }
            if let resumed {
                let live = BatchResume.liveState(app: resumed.record.app, windowID: resumed.record.targetWindowID)
                do {
                    try BatchResume.check(resumed.record, now: Date(), liveProcessID: live.processID,
                                          liveWindowID: live.windowID, liveProcessLaunchDate: live.processLaunchDate)
                } catch {
                    lines.append("The original batch target is unavailable. Step \(resumed.record.pending[offset].number) was not sent. Inspect the app before continuing.")
                    receipt.stop = .windowChanged
                    stoppedForTime = true
                    break
                }
            }
            OperationJournal.markBatchStep(number)
            // A wait or read in the plan means the caller expected the window to change, so a sheet
            // that appears before it is not a surprise for the steps after it.
            if plannedStep.tool == "browser" || plannedStep.tool == BatchTool.waitName
                || BatchTool.readOnlyTools.contains(plannedStep.tool) {
                surfaceBaseline = nil
            }
            if plannedStep.tool == BatchTool.waitName {
                let step = plannedStep
                lastAttemptedStep = step
                if let app = step.arguments["app"] as? String, !app.isEmpty { lastApp = app }
                let app = (step.arguments["app"] as? String) ?? lastApp
                lastStepText = BatchTool.describe(step)
                trailingObservation = nil
                lastStepReturnedBrowserImage = false
                guard let app, !app.isEmpty, var wait = try? BatchEffects.Wait(arguments: step.arguments) else {
                    lines.append("\(number). \(lastStepText): FAILED: wait needs an app (pass app on the batch or the step)")
                    stepResults.append((lastStepText, "FAILED: no app"))
                    lastResultText = "failed: wait needs an app"
                    failed = true
                    failedNumber = number
                    receipt.steps.append(.init(failureCode: .invalidArguments, observation: .notSent, deliveryState: .notSent))
                    receipt.stop = .stepFailure
                    break
                }
                waitReadRefusal = nil
                let waitStart = clock.systemUptime
                // Never past the batch's own time budget: three 30 s waits must not run 90 s.
                let limit = wait.pollSeconds(elapsedInBatch: clock.systemUptime - startedAt, budget: actionDeadline - startedAt)
                let waitDeadline = min(actionDeadline, waitStart + limit)
                let budgetCut = limit < Double(wait.timeoutMs) / 1000
                var met = false
                var observed = false
                // A receipt-only intermediate text wait can verify the exact
                // value of a recently written field without building a tree.
                // A refusal, stale root, or uncertain match takes the full path.
                if offset + 1 < steps.count, !wantsScreenshot, remember != true,
                   waitDeadline - clock.systemUptime > 0.3,
                   let snapshot = checkpointSnapshot, let root = snapshot.windowElement, let pinnedWindow,
                   case .text(let expected) = wait.kind,
                   let field = BatchTool.checkpointFieldLabel(wait.kind, preceding: steps[..<offset], receipts: receipt.steps) {
                    let value = TimingLog.measure("batch.wait_direct_field") {
                        guard !snapshot.app.runningApplication.isTerminated,
                              (try? requireUsableComputerUseSession()) != nil,
                              (try? authorizeNativeAction(name: "get_app_state", arguments: ["app": app])) != nil,
                              let context = try? SnapshotBuilder.resolveTargetWindow(
                                for: snapshot.app, windowID: pinnedWindow, matchingRoot: root),
                              CFEqual(context.windowElement, root) else { return nil as String? }
                        // The targeted scan gives its nodes a 50 ms read budget.
                        // Restore the window resolver's timeout on this retained root.
                        defer { AXUIElementSetMessagingTimeout(root, 0.1) }
                        return SnapshotBuilder.directFieldValue(field, in: context)
                    }
                    met = value == expected && clock.systemUptime < waitDeadline
                        && (try? requireUsableComputerUseSession()) != nil
                    if met { ToolTelemetry.current?.add("native_checkpoint_direct") }
                }
                // Shallow checks can defer an expensive read. Only full state
                // can satisfy the original wait predicate or bind its window.
                let fallbackInterval = BatchEffects.WaitReadGate.fallbackInterval
                let smallPinnedTextWait: Bool
                if automaticPin, case .text = wait.kind, let pinnedWindow {
                    smallPinnedTextWait = service.hasSmallPinnedObservation(
                        app: app, windowID: pinnedWindow, limit: BatchEffects.WaitReadGate.shallowNodeLimit
                    )
                } else {
                    smallPinnedTextWait = false
                }
                // A shallow probe may walk an entire small tree anyway. Try a full
                // read first, then use the ordinary polling schedule on a miss.
                let firstFullRead = smallPinnedTextWait || limit <= fallbackInterval ? waitStart : waitStart + fallbackInterval
                var readGate = BatchEffects.WaitReadGate(nextFullRead: firstFullRead)
                // A notification for this app ends the poll sleep early. Without one, the sleep is unchanged.
                let waitPid = BatchTool.runningPid(app)
                while !met, !RequestCancellation.requested, clock.systemUptime < waitDeadline {
                    let waitToken = waitPid.map { AXChangeMonitor.shared.track($0) }
                    let shouldRead = readGate.shouldRead(at: clock.systemUptime) {
                        TimingLog.measure("batch.wait_readiness") {
                            BatchEffects.waitMayBeReady(wait.kind, app: app, windowID: replayed?.window?.id ?? pinnedWindow)
                        }
                    }
                    if shouldRead, clock.systemUptime < waitDeadline,
                       let read = readWatch(app, settleMs: 0, optionalEffect: false),
                       clock.systemUptime < waitDeadline,
                       replayed == nil || BatchRecipes.Window(state: read.text) == replayed?.window {
                        observed = true
                        let busy = wait.kind == .settle
                            && BatchEffects.waitMayBeReady(.settle, app: app, windowID: read.sig.id) != true
                        if clock.systemUptime < waitDeadline,
                           wait.isMet(state: busy ? "" : read.text, id: read.sig.id, observedFields: read.result.observedFields),
                           clock.systemUptime < waitDeadline {
                            met = true
                            if !wantsScreenshot { trailingObservation = read.result }
                            watchApp = app
                            watchState = read.text
                            if case .window = wait.kind { boundWindow = read.sig; movedTo = nil; boundIdentity = BatchTool.windowIdentity(app: app) }
                            else if boundWindow == nil { boundWindow = read.sig }
                            break
                        }
                    }
                    if waitReadRefusal != nil { break }
                    let remaining = waitDeadline - clock.systemUptime
                    if remaining <= 0 { break }
                    if let waitPid, let waitToken {
                        AXChangeMonitor.shared.awaitChange(pid: waitPid, since: waitToken, upTo: min(0.2, remaining))
                    } else {
                        Thread.sleep(forTimeInterval: min(0.2, remaining))
                    }
                }
                if RequestCancellation.requested {
                    receipt.steps.append(.init(failureCode: .cancelled, observation: .notSent, deliveryState: .notSent))
                    lines.append("\(number). \(lastStepText): cancelled during wait")
                    _ = stopIfCancelled()
                    break
                }
                let waited = Int((clock.systemUptime - waitStart) * 1000)
                if met {
                    successfulCheckpoints[lines.count] = number
                    lines.append("\(number). \(lastStepText): ok (\(waited) ms)")
                    lastResultText = "ok"
                    stepResults.append((lastStepText, "ok"))
                    receipt.steps.append(.init(durationMs: Double(waited)))
                    continue
                }
                // A plain pause is over when its time is, unless the batch budget cut it short.
                if wait.isPause, waitReadRefusal == nil, !budgetCut {
                    successfulCheckpoints[lines.count] = number
                    lines.append("\(number). \(lastStepText): ok (\(waited) ms, the screen is still changing)")
                    lastResultText = "ok"
                    stepResults.append((lastStepText, "ok"))
                    receipt.steps.append(.init(durationMs: Double(waited)))
                    continue
                }
                let detail = observed ? wait.timeoutReason : "the app state could not be read"
                let reason = waitReadRefusal?.primaryText
                    ?? "timed out after \(waited) ms: \(detail)" + (budgetCut ? " (the batch action budget was nearly used up)" : "")
                lines.append("\(number). \(lastStepText): FAILED: \(reason)")
                if offset + 1 < steps.count { lines.append("Steps \(remainingNumbers(from: offset + 1)) were not run.") }
                lastResultText = "failed: \(reason)"
                stepResults.append((lastStepText, "FAILED: \(reason)"))
                failed = true
                failedNumber = number
                receipt.steps.append(.init(failureCode: waitReadRefusal?.failureCode ?? .timeout,
                                           observation: waitReadRefusal == nil ? nil : .notSent, deliveryState: .notSent))
                receipt.stop = .stepFailure
                break
            }

            let isMutating = plannedStep.tool != "browser" && !BatchTool.readOnlyTools.contains(plannedStep.tool)
            let stepApp = (plannedStep.arguments["app"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // The person came back to this window: wait until they pause, then look again before going on.
            if isMutating, stepApp != nil,
               !SharedWorkspace.accessibilityOnlyEligible(tool: plannedStep.tool, arguments: plannedStep.arguments) {
                let waitBegan = clock.systemUptime
                let pin = normalizedElementIndexArgument(plannedStep.arguments["window_id"]).flatMap(UInt32.init)
                let pause = BrowserCallBudget.withDeadline(actionDeadline) {
                    (try? waitForPerson(name: plannedStep.tool, arguments: plannedStep.arguments, pinnedWindowID: pin)) ?? .notNeeded
                }
                if pause == .sameAsBefore || pause == .changed {
                    watchState = nil
                    surfaceBaseline = nil
                    ToolTelemetry.current?.add("person_pauses")
                    lines.append("Waited \(Int((clock.systemUptime - waitBegan).rounded())) s for the person to pause in this window.")
                }
                if pause == .changed, SharedWorkspace.needsUnchangedWindow(tool: plannedStep.tool, arguments: plannedStep.arguments) {
                    lines.append("\(SharedWorkspace.changedByPerson) Steps \(remainingNumbers(from: offset)) were not run.")
                    stoppedForTime = true
                    receipt.stop = .windowChanged
                    break
                }
            }
            // The batch's numbers belong to the window it started in: stop before an element step that
            // would act on another window (a dialog the previous step opened itself is followed, not a stop).
            let elementStep = normalizedElementIndexArgument(plannedStep.arguments["element_index"]) != nil
                || plannedStep.arguments["ref"] != nil
            // Once the effect budget is spent nothing refreshes movedTo, so an element step checks the window itself.
            if movedTo == nil, elementStep, let app = watchApp, BatchEffects.elementStepMovedWindow(
                effectsOn: effectsOn, budgetExhausted: effectBudget.exhausted, start: boundIdentity,
                now: { BatchTool.windowIdentity(app: app) }) {
                movedTo = "another window"
            }
            if let title = movedTo, replayed != nil || elementStep {
                lines.append("window changed after \(offset) steps (now \"\(title)\"). Steps \(remainingNumbers(from: offset)) were not run; read the app before continuing.")
                stoppedForTime = true
                receipt.stop = .windowChanged
                break
            }
            // Replays always rebind against a fresh read, even when effect checks are disabled.
            let binding = replayed == nil ? nil : recipeRun.prepareReplay(plannedStep, number: offset + 1)
            if effectsOn, !effectBudget.exhausted, isMutating, let app = stepApp, watchApp != app || watchState == nil {
                // A successful replay binding already observed this window before input.
                let read: (text: String, sig: BatchEffects.WindowSig)?
                if let binding, BatchEffects.Watch.isComplete(binding.state),
                   let id = HandoffTool.observedWindowID(in: binding.state) {
                    read = (binding.state, BatchEffects.windowSig(state: binding.state, id: id))
                    ToolTelemetry.current?.add("recipe_rebind_reads_reused")
                } else if offset == 0, let baseline = resumeEffectBaseline(app: app) {
                    read = baseline
                    ToolTelemetry.current?.add("resume_preflight_reads_reused")
                } else if replayed == nil || binding != nil, let fallback = readWatch(app, settleMs: 0) {
                    read = (fallback.text, fallback.sig)
                } else {
                    read = nil
                }
                if let read {
                    watchApp = app
                    watchState = read.text
                    boundWindow = read.sig
                    boundIdentity = BatchTool.windowIdentity(app: app)
                    movedTo = nil
                    goneReported = []
                }
            }

            let scoped = replayed != nil
                ? binding?.step
                : recipeRun.prepared(plannedStep, number: offset + 1, before: stepApp == watchApp ? watchState : nil)
            guard let step = scoped else {
                lastAttemptedStep = plannedStep
                lastBrowserContinuationTab = nil
                if let stepApp { lastApp = stepApp }
                trailingObservation = nil
                lastStepReturnedBrowserImage = false
                lastStepText = BatchTool.describe(plannedStep)
                let refusal = recipeReadRefusal
                let reason = refusal?.primaryText ?? "the saved target could not be confirmed. Read the app before continuing."
                lastResultText = "failed: \(reason)"
                lines.append("\(number). \(lastStepText): FAILED: \(reason)")
                if offset + 1 < steps.count { lines.append("Steps \(remainingNumbers(from: offset + 1)) were not run.") }
                receipt.steps.append(.init(failureCode: refusal?.failureCode ?? .stateUnavailable,
                                           observation: .notSent, deliveryState: .notSent))
                receipt.stop = refusal == nil ? .recipeVerification : .stepFailure
                failedNumber = number
                failed = true
                break
            }

            if stopIfCancelled() || stopIfOutOfTime(before: offset) { break }
            let guardPid = isMutating ? stepApp.flatMap(BatchTool.runningPid) : nil
            if let baseline = surfaceBaseline, PreInputGuard.shouldStop(
                after: baseline, nextPid: guardPid, nextIsInput: isMutating,
                current: guardPid.flatMap { AXChangeMonitor.shared.surfaceGeneration($0) }) {
                lines.append(PreInputGuard.stopLine(app: stepApp ?? "the app", afterStep: baseline.number,
                                                    description: baseline.description, notRun: remainingNumbers(from: offset)))
                TimingLog.count("batch.surface_stop", 1)
                ToolTelemetry.current?.add("surface_stops")
                stoppedForTime = true
                receipt.stop = .windowChanged
                break
            }
            lastAttemptedStep = step
            if step.tool != "browser", let app = step.arguments["app"] as? String, !app.isEmpty {
                lastApp = app
            }
            trailingObservation = nil
            lastStepReturnedBrowserImage = false
            // Notes a step collects (a dialog that opened, a Cancel press, an element that moved) are kept here,
            // so the batch reply shows them. A step's own result alone would drop them.
            let stepLog = SmartLog()
            let previousStep = offset > 0 ? steps[offset - 1] : nil
            let awaitsPathEditor = !hasPinnedSteps && step.tool == "type_text" && stepApp != nil
                && previousStep?.tool == "press_key" && (previousStep?.arguments["app"] as? String) == stepApp
                && (previousStep?.arguments["key"] as? String).map(ComputerUseService.canonicalKey) == "cmd+shift+g"
            let isLastStep = offset == steps.count - 1
            if isLastStep, step.tool == "click", let stepApp,
               !ActionOptions.usesStrictRoute(step.tool, step.arguments),
               step.arguments["click_count"] == nil, step.arguments["mouse_button"] == nil,
               ["calculator", "com.apple.calculator"].contains(stepApp.lowercased()),
               clock.systemUptime < actionDeadline {
                let label = (step.arguments["label"] as? String)?.lowercased()
                let index = (step.arguments["element_index"] as? NSNumber)?.stringValue
                    ?? step.arguments["element_index"] as? String
                let indexedEquals = label == nil && index.map { index in
                    watchState?.split(separator: "\n").contains {
                        $0.trimmingCharacters(in: .whitespaces) == "\(index) button Equals ID: Equals"
                    } == true
                } == true
                if label == "equals" || label == "=" || indexedEquals {
                    calculatorEqualsBefore = SnapshotBuilder.$publishesElementNumbers.withValue(false) {
                        readWatch(stepApp, settleMs: 0, optionalEffect: false)?.text
                    }
                }
            }
            let nextStep = steps.dropFirst(offset + 1).first
            // The explicit read supplies the page evidence. Keep click delivery,
            // authorization and tab tracking, but skip the speculative text diff.
            let currentTab = Self.browserTabID(step.arguments["tab_id"])
            let nextReadsBrowser = currentTab != nil && nextStep?.tool == "browser"
                && (nextStep?.arguments["action"] as? String) == "read"
                && Self.browserTabID(nextStep?.arguments["tab_id"]) == currentTab
            let defersNavigationRead = step.tool == "browser"
                && (isLastStep || ((step.arguments["action"] as? String) == "click" && nextReadsBrowser))
            var stepArguments = step.arguments
            if let originalWindow = resumed?.record.targetWindowID,
               ArgumentNormalizer.windowBoundTools.contains(step.tool) || ["query", "get_app_state", HandoffTool.name].contains(step.tool) {
                stepArguments["window_id"] = originalWindow
            }
            if isLastStep, step.tool == "get_app_state", wantsScreenshot {
                stepArguments["include_screenshot"] = true
            }
            // A directly verified AX write can use the next explicit read or
            // the batch's final screenshot read. Other writes keep readback.
            let nextReadsSameApp = nextStep?.tool == "get_app_state"
                && (nextStep?.arguments["app"] as? String) == stepApp
                && (nextStep?.arguments["include_ax"] as? Bool) != false
                && nextStep?.arguments["window_id"] == nil
            let deferValueRead = step.tool == "set_value"
                && ((isLastStep && wantsScreenshot) || (!effectsOn && nextReadsSameApp))
            let dispatchStarted = clock.systemUptime
            // Observe the app before a mutating step, so its notifications are not missed.
            let actionPid = isMutating ? stepApp.flatMap(BatchTool.runningPid) : nil
            let actionGeneration = actionPid.map { AXChangeMonitor.shared.track($0) }
            surfaceBaseline = actionPid.flatMap { pid in
                AXChangeMonitor.shared.surfaceGeneration(pid).map {
                    PreInputGuard.Baseline(number: number, description: BatchTool.describe(step), pid: pid, tool: step.tool,
                                           opensSurface: PreInputGuard.mayOpenSurface(tool: step.tool, arguments: step.arguments),
                                           surfaceGeneration: $0)
                }
            }
            // Preparing a private baseline or resolving an app can consume the
            // remaining budget. Recheck immediately before native dispatch too;
            // BrowserCallBudget is not enforced by every native action route.
            if stopIfCancelled() || stopIfOutOfTime(before: offset) { break }
            let result = BrowserCallBudget.withDeadline(actionDeadline) {
                Self.$defersBrowserNavigationObservation.withValue(defersNavigationRead) {
                    Self.$clipsBrowserStepObservation.withValue(step.tool == "browser" && !isLastStep) {
                        ComputerUseService.$awaitsModalTextFocus.withValue(awaitsPathEditor) {
                            ComputerUseService.$defersVerifiedSetValueObservation.withValue(deferValueRead) {
                                ComputerUseService.$skipsVerifiedSelectionSettle.withValue(
                                    (arguments["effects"] as? Bool) == false && backgroundOnlyMode()
                                ) {
                                    ComputerUseService.$mayResolvePinnedLabelBeforeValidation.withValue(automaticPin) {
                                        callStepAsResult(name: step.tool, arguments: stepArguments, log: stepLog, notesInResult: false) {
                                            // An authorized step may borrow focus. Strict and window-bound steps skip this hook.
                                            guard !backgroundOnlyMode(), replayed == nil, validatedHandoffRecipe == nil,
                                              !hasPinnedSteps, resumed == nil, FocusBorrow.isEnabled,
                                              !ActionOptions.usesStrictRoute(step.tool, step.arguments),  // L9: checked actions never borrow focus
                                                  let app = step.arguments["app"] as? String, !app.isEmpty,
                                                  let pid = (try? AppDiscovery.resolveRunning(app))?.pid,
                                                  foreground || self.stepOpensDialog(step, pid: pid) || BatchTool.dialogWasShown(app: app) else { return }
                                            if !focus.ensure(pid: pid) {
                                                stepLog.note("Could not bring \(app) to the front. The step ran in the background.")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let durationMs = ((clock.systemUptime - dispatchStarted) * 1000).rounded()
            // Cancelled and failed writes can reach the app before their result returns.
            if let actionPid, let actionGeneration {
                let delivery = result.deliveryState
                AXChangeMonitor.shared.noteAction(actionPid, startedAt: actionGeneration, deliveryState: delivery)
            }
            lastBrowserContinuationTab = result.browserContinuationTabID
            if step.tool == "browser" { resumeBrowserTabs[offset] = result.browserContinuationTabID }
            if step.tool == HandoffTool.name {
                localHandoffMetrics["calls", default: 0] += 1
                for (key, value) in result.handoffMetrics ?? [:] where key != "calls" {
                    localHandoffMetrics[key, default: 0] += value
                }
            }
            if RequestCancellation.requested {
                let delivery = step.isReadOnly ? .notSent : result.deliveryState
                let unknown = delivery == .outcomeUnknown
                receipt.steps.append(.init(failureCode: .cancelled, observation: unknown ? .outcomeUnknown : nil,
                                           durationMs: durationMs, deliveryState: delivery))
                lines.append(BatchEffects.cancelledStepLine(number: number, description: BatchTool.describe(step), delivery: delivery))
                _ = stopIfCancelled()
                break
            }
            let stepNotes = stepLog.notes
            lastStepText = BatchTool.describe(step)
            // A handoff can return a useful escalation receipt without a tool error.
            // Dependent steps must still wait for a verified local outcome.
            let unverifiedHandoff = step.tool == HandoffTool.name && result.handoffMetrics?["verified"] != 1
            if result.isError || result.deliveryState == .outcomeUnknown || unverifiedHandoff {
                lastResultText = "failed: \(BatchTool.firstLine(result.textContent))"
                stepResults.append((BatchTool.describe(step), "FAILED: \(BatchTool.firstLine(result.textContent))"))
                // Never retried here: a failure that may have reached the app says "outcome unknown".
                let failureReceipt = BatchEffects.failureReceipt(result.deliveryState)
                receipt.steps.append(.init(
                    failureCode: result.failureCode ?? .toolError,
                    observation: failureReceipt, durationMs: durationMs, deliveryState: result.deliveryState
                ))
                receipt.stop = .stepFailure
                failedNumber = number
                if calculatorEqualsBefore != nil, result.failureCode == .timeout, result.deliveryState == .outcomeUnknown {
                    calculatorTimeoutLine = lines.count
                }
                lines.append(BatchEffects.line(
                    "\(number). \(BatchTool.describe(step)): FAILED: \(BatchTool.firstLine(result.textContent))",
                    receipt: failureReceipt
                ))
                if unverifiedHandoff, let newline = result.textContent.firstIndex(of: "\n") {
                    let details = result.textContent[result.textContent.index(after: newline)...]
                    lines.append(String(details.prefix(2_000)))
                }
                lines += stepNotes
                if offset + 1 < steps.count {
                    lines.append("Steps \(remainingNumbers(from: offset + 1)) were not run.")
                }
                failed = true
                break
            }

            lastResultText = "ok"
            receipt.steps.append(.init(durationMs: durationMs, deliveryState: result.deliveryState))
            stepResults.append((BatchTool.describe(step), "ok"))
            let browserAction = ((step.arguments["action"] as? String) ?? "").lowercased()
            if !step.isReadOnly {
                changedSomething = true
            }

            let isPageRead = step.tool == "browser" && ["read", "state", "look", "snapshot"].contains(browserAction)
            if step.tool == "browser", ["screenshot", "see", "look_at"].contains(browserAction) {
                let images = result.content.filter { $0.dictionary["type"] as? String == "image" }
                if !images.isEmpty {
                    browserImages.append(.text("Browser screenshot from step \(number)."))
                    browserImages.append(contentsOf: images)
                    lastStepReturnedBrowserImage = true
                }
            }
            let stepLineIndex = lines.count
            if BatchTool.informationalTools.contains(step.tool), !isPageRead || !isLastStep {
                // A page read in the middle of a batch keeps its numbered list; the last one becomes the state.
                lines.append("\(number). \(BatchTool.describe(step)): ok\n\(BatchTool.clipped(result.textContent))")
            } else if ActionOptions.usesStrictRoute(step.tool, step.arguments) {
                // Keep the action's own receipt even when general effect reads are disabled.
                lines.append("\(number). \(BatchTool.describe(step)): \(BatchTool.firstLine(result.textContent))")
            } else {
                // Keep successful writes on one line so a compact verified
                // receipt can group them without repeating the submitted value.
                let description = compactReply && step.tool == "set_value"
                    ? "set_value" : BatchTool.describe(step)
                lines.append("\(number). \(description): ok")
            }
            lines += stepNotes
            // Typing into a field that already held text keeps that text. A compact reply would otherwise
            // read as a clean write, which is how an appended note was once reported as a replacement.
            if let note = result.writeReport?.addedToExistingNote { lines.append("   " + note) }

            // What this step changed. The last step is judged against the final read below.
            if effectsOn, !effectBudget.exhausted, isMutating, let app = stepApp, watchApp == app, let before = watchState {
                if isLastStep {
                    pendingLastEffect = (app, before, lines.count, stepLineIndex, step.tool, ClickVerifier.target(arguments: step.arguments))
                } else {
                    var quietSkip = false
                    let check = BatchEffects.Watch.afterAction(
                        snapshot: stepLog.afterActionSnapshot, before: before, tool: step.tool,
                        fallback: {
                            // Nothing reported since a complete read: reuse that read. No change is claimed either way.
                            if let pid = BatchTool.runningPid(app),
                               AXChangeMonitor.shared.mayReuseQuietRead(pid: pid, purpose: .effectCheck) {
                                quietSkip = true
                                return nil
                            }
                            return readWatch(app, settleMs: 600)
                        })
                    if let read = check {
                        let effect = effectLines(before: before, after: read.text, sig: read.sig, tool: step.tool,
                                                 target: ClickVerifier.target(arguments: step.arguments))
                        if effect.noEffect {
                            lines[stepLineIndex] = BatchEffects.line(lines[stepLineIndex], receipt: .noEffectSeen)
                            markStepObservation(.noEffectSeen)
                        }
                        markStepVerdict(effect.verdict)
                        lines += effect.lines
                        watchState = read.text
                    } else if quietSkip {
                        TimingLog.count("batch.effect_read_skipped", 1)
                    } else {
                        // The step ran, but the check read failed or timed out, so its result is not known.
                        lines[stepLineIndex] = BatchEffects.line(lines[stepLineIndex], receipt: .outcomeUnknown)
                        markStepObservation(.outcomeUnknown)
                    }
                }
            } else if step.tool == "get_app_state", effectsOn, let app = stepApp, let text = LeanOutput.stateText(of: result) {
                // An explicit read: the model now knows this window, so it is the one to stay in.
                watchApp = app
                watchState = text
                boundWindow = BatchEffects.windowSig(state: text, id: windowID(app))
                boundIdentity = BatchTool.windowIdentity(app: app)
                movedTo = nil
            }

            // Smart steps may have a newer observation than the action reply. Menu and keyboard
            // shortcuts still use the final settle path because they can open a delayed dialog.
            if step.tool == "get_app_state" || isPageRead {
                trailingObservation = result
            } else if isLastStep, !hasPinnedSteps, stepApp != nil,
                      ["click", "type_text", "set_value", "scroll"].contains(step.tool),
                      let snapshot = stepLog.afterActionSnapshot, snapshot.observedWindowID != nil,
                      DoneCheck.supportsAbsenceCheck(snapshot.renderedText),
                      !snapshot.renderedText.contains("the app hides its web content"),
                      !wantsScreenshot {
                trailingObservation = LeanOutput.condensed(ToolCallResult(
                    content: [.text(snapshot.renderedText)], isError: false, observedFields: snapshot.completionFields
                ))
            }
            if let stop = recipeRun.verify(number: offset + 1, total: steps.count, lines: lines,
                                           observation: receipt.steps.last?.observation) {
                lines.append(stop)
                failed = true
                receipt.stop = .recipeVerification
                break
            }
        }

        if stopIfCancelled() {
            appendResumeToken()
            return ToolCallResult(content: [.text(lines.joined(separator: "\n"))], isError: true, batchReceipt: receipt, deliveryState: receipt.deliveryState,
                                  handoffMetrics: localHandoffMetrics.isEmpty ? nil : localHandoffMetrics)
        }

        // A menu command or shortcut often opens a sheet or dialog that takes a moment to appear; give it
        // that moment before the final read, so the model sees the dialog instead of the old window.
        if !failed, !stoppedForTime, trailingObservation == nil, let last = lastAttemptedStep,
           last.tool == "press_menu" || (last.tool == "press_key" && ((last.arguments["key"] as? String) ?? "").lowercased().contains("+")) {
            let remaining = max(0, deadline - clock.systemUptime)
            if remaining > 0, let app = lastApp, !hasPinnedSteps,
               let pid = (try? AppDiscovery.resolveRunning(app))?.pid, stepOpensDialog(last, pid: pid) {
                // Stop the dialog wait as soon as AX exposes a sheet.
                SmartSteps.waitForDialog(pid: pid, timeout: min(0.35, remaining))
            } else if remaining > 0 {
                Thread.sleep(forTimeInterval: min(0.35, remaining))
            }
        }

        let verificationWindow = replayed?.window?.id ?? pinnedWindow ?? (try? validatedQueryWindowID(lastAttemptedStep?.arguments["window_id"]))
            ?? lastAttemptedStep.flatMap { observedNativeRefWindow(in: $0.arguments) }
        // One fresh look at the app after the steps (reuse a get_app_state the batch ended with).
        let lastBrowserAction = (lastAttemptedStep?.arguments["action"] as? String)?
            .trimmingCharacters(in: .whitespaces).lowercased()
        let lastDelivery = receipt.steps.last?.deliveryState ?? .notSent
        let unconfirmedOpen = failed && lastDelivery == .outcomeUnknown && lastAttemptedStep?.tool == "browser"
            && ["open", "new_tab", "open_tab"].contains(lastBrowserAction ?? "")
        let finalClickChecksPage = lastAttemptedStep?.tool == "browser"
            && ["click", "press", "tap"].contains(lastBrowserAction ?? "")
            && !doneConditions.isEmpty && doneConditions.allSatisfy { condition in
                switch condition {
                case .text, .urlContains, .appeared, .urlChanged: return true
                default: return false
                }
            }
        let unconfirmedFinalClick = finalClickChecksPage && failed && lastDelivery == .outcomeUnknown && failedNumber == steps.count
        let finalBrowserTab: Any? = lastAttemptedStep.flatMap { last in
            guard last.tool == "browser" else { return nil }
            if let lastBrowserContinuationTab { return lastBrowserContinuationTab }
            let action = (last.arguments["action"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased()
            // Opening creates its own tab, even if a caller also supplied an existing tab ID.
            return ["open", "new_tab", "open_tab"].contains(action ?? "") ? nil : last.arguments["tab_id"]
        }
        func browserVerificationArgs(_ action: String) -> [String: Any] {
            var args: [String: Any] = ["action": action]
            args["tab_id"] = finalBrowserTab
            return args
        }
        // Verification, recovery reads and screenshots share a single tail deadline.
        let browserObservationDeadline = min(deadline, clock.systemUptime + (finalClickChecksPage ? 15 : 8))
        func browserObservation(_ action: String) -> ToolCallResult {
            guard clock.systemUptime < browserObservationDeadline else {
                return .text("Browser observation time expired. Refresh the tab before resuming.", isError: true)
            }
            return BrowserCallBudget.withDeadline(browserObservationDeadline) {
                callToolAsResult(name: "browser", arguments: browserVerificationArgs(action))
            }
        }
        func waitForBrowserEvidence(_ condition: DoneCheck.Condition) -> ToolCallResult? {
            let waitDeadline = min(browserObservationDeadline - 1.5, clock.systemUptime + 6)
            guard waitDeadline - clock.systemUptime > 0.6 else { return nil }
            // A submitted form may still be rendering its confirmation. Give the
            // existing event-based wait a short part of the same recovery budget.
            var args = browserVerificationArgs("wait_for")
            args["timeout"] = 5
            switch condition {
            case .appeared(let text): args["text"] = text
            case .urlChanged(let url): args["url_contains"] = url
            default:
                for (key, value) in condition.arguments { args[key] = value }
            }
            return BrowserCallBudget.withDeadline(waitDeadline) {
                Self.$bindsBrowserWaitEvidence.withValue(true) {
                    let result = callToolAsResult(name: "browser", arguments: args)
                    return result.isError ? nil : result
                }
            }
        }
        let pageURL: () -> String? = {
            guard lastAttemptedStep?.tool == "browser" else { return nil }
            let read = browserObservation("location")
            return read.isError ? nil : read.browserObservationURL
        }
        func temporalEvidence(using finalNative: BatchCompletion.Observation? = nil) -> BatchCompletion.Observation? {
            guard clock.systemUptime < deadline, let before = completionBaseline?.before else { return nil }
            // The final read already is the state after the last step. A second read of the same window sees no
            // more: when the window is covered, both say that they cannot prove something is gone.
            if let finalNative, finalNative.target == before.target {
                return finalNative
            }
            return completionObservation(step: lastAttemptedStep, app: lastApp, window: verificationWindow,
                                         tab: finalBrowserTab as? Int ?? (try? Self.validatedBrowserTabID(finalBrowserTab)))
        }
        var earlyCompletion: DoneCheck.Result?
        if (arguments["return_state"] as? Bool) == false,
           !failed, !stoppedForTime, !wantsScreenshot, trailingObservation == nil,
           pendingLastEffect == nil, lastAttemptedStep?.tool == "browser", !doneConditions.isEmpty,
           doneConditions.allSatisfy({ condition in
               switch condition {
               case .urlContains, .urlChanged: return true
               default: return false
               }
           }) {
            let result = DoneCheck.check(doneConditions, evidence: .init(screenText: nil, pageURL: pageURL),
                                         baseline: completionBaseline, after: temporalEvidence())
            switch result {
            case .verified, .weak: earlyCompletion = result
            case .missing: break
            }
        }
        // When the caller only asked for a verified receipt, files and exact
        // native fields can be checked without a final tree.
        if (arguments["return_state"] as? Bool) == false,
           !failed, !stoppedForTime, !wantsScreenshot, trailingObservation == nil,
           pendingLastEffect == nil, replayed == nil, lastAttemptedStep?.tool != "browser", clock.systemUptime < deadline {
            earlyCompletion = TimingLog.measure("batch.final_direct_check") {
                guard !doneConditions.isEmpty, !RequestCancellation.requested,
                      doneConditions.allSatisfy({ condition in
                          switch condition {
                          case .fileExists, .field: return true
                          default: return false
                          }
                      }) else { return nil }
                // A direct field read has to prove uniqueness on the original process
                // and window. Multi-field checks use a single full observation instead.
                let fields = doneConditions.filter { if case .field = $0 { return true }; return false }
                if fields.isEmpty {
                    return DoneCheck.directCompletion(doneConditions, baseline: completionBaseline, fieldValue: { _ in nil })
                }
                guard fields.count == 1, let lastApp, let baseline = completionBaseline, let before = baseline.before,
                      (try? requireUsableComputerUseSession()) != nil,
                      (try? authorizeNativeAction(name: "get_app_state", arguments: ["app": lastApp, "include_screenshot": false])) != nil,
                      let app = try? AppDiscovery.resolveRunning(lastApp), let launch = app.processLaunchDate,
                      let context = try? SnapshotBuilder.resolveTargetWindow(for: app, windowID: verificationWindow),
                      let id = context.windowID, before.target == .native(pid: app.pid, launch: launch, window: id)
                else { return nil }
                return DoneCheck.directCompletion(doneConditions, baseline: baseline, target: before.target) { label in
                    guard clock.systemUptime < deadline, !RequestCancellation.requested,
                          let value = SnapshotBuilder.directFieldValue(label, in: context),
                          let live = try? SnapshotBuilder.resolveTargetWindow(for: app, windowID: id),
                          CFEqual(live.windowElement, context.windowElement), !RequestCancellation.requested else { return nil }
                    return value
                }
            }
        }
        var browserTextChecks: [(DoneCheck.Condition, BrowserEvidenceScope)] = []
        func recordBrowserTextCheck(_ condition: DoneCheck.Condition, from check: ToolCallResult) {
            if case .text(let text) = condition, !DoneCheck.isPlainNumber(text), let scope = check.browserEvidenceScope {
                browserTextChecks.append((condition, scope))
            }
        }
        var observation = trailingObservation
        if receipt.failureCode?.isActionRefusal != true, !unconfirmedOpen, earlyCompletion == nil,
           observation == nil, lastAttemptedStep?.tool == "browser",
           BatchTool.needsTrailingBrowserRead(finalStepReturnedImage: lastStepReturnedBrowserImage,
                                              hasFinalCheck: !doneConditions.isEmpty,
                                              explicitState: (arguments["return_state"] as? Bool) == true,
                                              stopped: failed || stoppedForTime) {
            if unconfirmedFinalClick, let condition = doneConditions.first {
                if let check = waitForBrowserEvidence(condition) { recordBrowserTextCheck(condition, from: check) }
            }
            observation = browserObservation("read")
        }
        // A batch that ends in the browser is remembered as the browser's, not as an app it also used earlier:
        // otherwise the page text would become that app's "last shown" state and skew the next app read.
        if lastAttemptedStep?.tool == "browser" { lastApp = "browser" }
        if unconfirmedOpen {
            lines.append("List browser tabs to check whether the open created a tab before trying again.")
        }
        // A pinned value-only stage already read every value back from its exact
        // live AX control. A receipt-only caller has no use for a second full tree.
        let verifiedAssignments = pinnedWindow != nil && compactReply && (arguments["return_state"] as? Bool) == false
            && goal.isEmpty && doneConditions.isEmpty && !wantsScreenshot && replayed == nil
            && pendingLastEffect == nil && observation == nil && !failed && !stoppedForTime
            && BatchTool.verifiedWritesOnly(steps, receipt: receipt)
        // An expired ref without a window pin cannot tell us which window to read; a policy refusal needs no read.
        if receipt.failureCode?.isActionRefusal != true, !verifiedAssignments, earlyCompletion == nil, observation == nil,
           lastAttemptedStep?.tool != "browser",
           lastAttemptedStep?.arguments["ref"] == nil || verificationWindow != nil,
           clock.systemUptime < deadline, let lastApp {
            var readArguments: [String: Any] = [
                "app": lastApp, "include_screenshot": NSNumber(value: wantsScreenshot),
            ]
            if let verificationWindow {
                readArguments["window_id"] = verificationWindow
            } else {
                readArguments["settle_ms"] = LeanDefaults.batchSettleMs
            }
            observation = ToolTelemetry.measure(.verify) {
                TimingLog.measure("batch.final_native_read") {
                    callToolAsResult(name: "get_app_state", arguments: readArguments)
                }
            }
        }

        // The final read is taken: give focus back before anything slower (done checks, the checker model).
        focus.close()

        if let pending = pendingLastEffect, !failed {
            if let observation, !observation.isError, let text = LeanOutput.stateText(of: observation) {
                let sig = BatchEffects.windowSig(state: text, id: windowID(pending.app))
                let effect = effectLines(before: pending.before, after: text, sig: sig, tool: pending.tool, target: pending.target)
                if effect.noEffect, pending.line < lines.count {
                    lines[pending.line] = BatchEffects.line(lines[pending.line], receipt: .noEffectSeen)
                    markStepObservation(.noEffectSeen)
                }
                markStepVerdict(effect.verdict)
                lines.insert(contentsOf: effect.lines, at: min(pending.position, lines.count))
            } else if pending.line < lines.count {
                lines[pending.line] = BatchEffects.line(lines[pending.line], receipt: .outcomeUnknown)
                markStepObservation(.outcomeUnknown)
            }
        }

        if let line = calculatorTimeoutLine, let before = calculatorEqualsBefore,
           let observation, !observation.isError, let after = LeanOutput.stateText(of: observation),
           BatchTool.calculatorEqualsApplied(before: before, after: after),
           let last = receipt.steps.indices.last {
            receipt.fullStepReport = lines.joined(separator: "\n")
            receipt.steps[last].failureCode = nil
            receipt.steps[last].observation = nil
            receipt.steps[last].deliveryState = .verified
            receipt.stop = nil
            failed = false
            failedNumber = 0
            lastResultText = "ok"
            if let lastResult = stepResults.indices.last { stepResults[lastResult].1 = "ok" }
            lines[line] = "\(receipt.number(at: last)). click Equals: ok"
            lines.append("Equals acknowledgement timed out. The Calculator display confirmed it ran.")
        }

        var unchanged = false
        var screenChanged = true
        var repeatedFailures = 0
        // Keep repeated failures and observation history attached to their target.
        let memoryKey: String?
        if lastAttemptedStep?.tool == "browser" {
            let bridge = BrowserBridge.shared
            let tab = ComputerUseToolDispatcher.browserTabID(finalBrowserTab) ?? bridge.currentTab
            memoryKey = tab.map { "browser:\(bridge.referenceGeneration):\($0)" }
        } else if let lastApp, let verificationWindow {
            memoryKey = "\(lastApp):window:\(verificationWindow)"
        } else {
            memoryKey = lastApp
        }
        if let memoryKey {
            repeatedFailures = BatchObservationMemory.shared.recordOutcome(app: memoryKey, failedStep: failed ? lastStepText : nil)
            if repeatedFailures > 1 {
                lastResultText += " (attempt \(repeatedFailures))"
            }
        }
        // What the model saw after the previous batch on this app (read before this reply replaces it).
        let previousShown = memoryKey.flatMap { BatchObservationMemory.shared.shownText(app: $0) }
        if let observation, let memoryKey, !observation.isError {
            let stateHash = BatchTool.stateText(of: observation).hashValue
            let previous = BatchObservationMemory.shared.exchange(app: memoryKey, hash: stateHash)
            screenChanged = previous != stateHash
            unchanged = changedSomething && previous == stateHash
        }

        // Stuck by rule: no model needed. One line says so.
        let stuckLine = StuckRules.line(
            repeatedFailures: repeatedFailures,
            failedStep: failed ? lastStepText : nil,
            appLookedIdentical: unchanged
        )
        // Done by check: each done_when condition is tested directly. A verified goal needs no model.
        var verifiedDone = false
        var recoveredBrowserOutcome = false
        // A final click may have landed. Read its postcondition without replaying the click.
        let ambiguousFinalClick = unconfirmedFinalClick && observation?.isError == false
            && observation?.browserObservationURL?.isEmpty == false
        if !doneConditions.isEmpty, (!failed || ambiguousFinalClick), !stoppedForTime {
            func checkConditions() -> DoneCheck.Result {
                let finalScreen = observation.flatMap { result -> String? in
                    guard !result.isError else { return nil }
                    if lastAttemptedStep?.tool == "browser" {
                        guard result.browserObservationURL?.isEmpty == false,
                              let page = result.browserFullObservationText ?? result.primaryText, page.hasPrefix("Page:") else { return nil }
                        // Filter instructions can repeat the exact search text even when there were no matches.
                        let rows = page.split(separator: "\n").dropFirst().filter { line in
                            !line.hasPrefix("(nothing on this page mentions ")
                                && !line.hasPrefix("(only lines mentioning ")
                                && !line.hasPrefix("(no readable content yet;")
                                && !line.hasPrefix("(little readable text:")
                                && !line.hasPrefix("(controls only;")
                        }
                        let evidence = rows.joined(separator: "\n")
                        return evidence.isEmpty ? nil : evidence
                    }
                    guard let state = LeanOutput.stateText(of: result),
                          !state.contains(SnapshotObservationOptions.accessibilityOmittedNote),
                          !state.contains("the app hides its web content") else { return nil }
                    if let expectedWindow = replayed?.window, BatchRecipes.Window(state: state) != expectedWindow { return nil }
                    if let verificationWindow {
                        let header = state.split(separator: "\n").prefix(3)
                        guard header.count == 3,
                              header.last.map(String.init) == "Window ID: \(verificationWindow)" else { return nil }
                    }
                    // A partial tree can show a control, but cannot prove a control is absent
                    // or that a field label is unique.
                    if !DoneCheck.supportsAbsenceCheck(state) {
                        let rows = state.split(separator: "\n").filter { LeanOutput.leadingIndex(String($0)) != nil }
                        guard !rows.isEmpty else { return nil }
                        if state.hasPrefix("App=com.apple.calculator ("), let header = state.split(separator: "\n").first {
                            return ([header] + rows).joined(separator: "\n")
                        }
                        return rows.joined(separator: "\n")
                    }
                    return state
                }
                let completeNativeState = finalScreen != nil
                    && observation.flatMap(LeanOutput.stateText).map(DoneCheck.supportsAbsenceCheck) == true
                let evidence = DoneCheck.Evidence(
                    screenText: finalScreen,
                    pageURL: {
                        if lastAttemptedStep?.tool == "browser", let observation {
                            return observation.browserObservationURL
                        }
                        return pageURL()
                    },
                    supportsAbsence: lastAttemptedStep?.tool != "browser" && completeNativeState,
                    observedFields: lastAttemptedStep?.tool == "browser" || completeNativeState
                        ? (observation?.observedFields ?? []) : [],
                    directlyVerified: browserTextChecks.filter { $0.1 == observation?.browserEvidenceScope }.map(\.0)
                )
                let after = temporalEvidence(using: observation?.nativeCompletion)
                if replayed != nil {
                    return recipeRun.checkReplay(evidence: evidence, baseline: completionBaseline, after: after)
                }
                return DoneCheck.check(doneConditions, evidence: evidence, baseline: completionBaseline, after: after)
            }
            var doneResult = earlyCompletion ?? ToolTelemetry.measure(.verify) {
                TimingLog.measure("batch.final_check", checkConditions)
            }
            if (!failed || ambiguousFinalClick), finalClickChecksPage, case .missing(let unmet) = doneResult,
               let pending = doneConditions.first(where: { unmet.contains($0.summary) }),
               let check = waitForBrowserEvidence(pending) {
                recordBrowserTextCheck(pending, from: check)
                observation = browserObservation("read")
                doneResult = checkConditions()
            }
            if case .verified = doneResult { verifiedDone = true }
            // Reconciled, not retried: Chrome lost the last click's reply, and fresh page evidence (strong, not a
            // presence-only match from before the batch) shows the requested result.
            if ambiguousFinalClick, verifiedDone {
                recoveredBrowserOutcome = true
                receipt.stop = nil
                lines.append("Chrome did not acknowledge the last click. The requested result was verified from the page.")
            }
            switch doneResult {
            case .verified: receipt.doneCheck = .verified
            case .weak: receipt.doneCheck = .weakEvidence
            case .missing: receipt.doneCheck = .unmet
            }
            lines.append(DoneCheck.line(for: doneResult))
        }
        if failed, !recoveredBrowserOutcome, receipt.failureCode?.isActionRefusal != true {
            lines.append(BatchEffects.advice(for: lastDelivery, stepNumber: failedNumber))
        }
        if let stuckLine, !verifiedDone { lines.append(stuckLine) }

        // Explicit checks and interrupted steps already have a concrete recovery result.
        // Reserve the optional referee for successful batches with no declared outcome check.
        if changedSomething, mayUseReferee, !failed, !stoppedForTime,
           stuckLine == nil, let observation, !observation.isError, Referee.helperReady() {
            let state = LeanOutput.stateText(of: observation) ?? observation.textContent
            let changes = previousShown.flatMap { AXStateDiff.diff(previous: $0, current: state) }
            let view = RefereeView.prepare(state: state, goal: goal, doneWhen: lastStepText,
                                           limit: Referee.maxViewCharacters / 2)
            let summary = RefereeSummary.build(
                goal: goal,
                steps: stepResults,
                repeatedFailures: repeatedFailures,
                screenChanged: screenChanged,
                dialogOpen: RefereeSummary.dialogOpen(in: state),
                changes: changes,
                // Select evidence before the summary applies its screen budget.
                screen: view.text,
                maxCharacters: Referee.maxViewCharacters
            )
            let result = unchanged ? lastResultText + "; app unchanged since the previous batch" : lastResultText
            // Page text has no native window binding. Do not capture a different window for it.
            let picture = lastApp.flatMap { app in
                Referee.picture(url: Referee.baseURL, state: state, remaining: deadline - clock.systemUptime, thin: view.thin) {
                    localDecisionImage(app: app, state: state)
                }
            }
            if let verdict = Referee.decide(goal: goal, lastStep: lastStepText, result: result, summary: summary,
                                            imageBase64: picture, remaining: deadline - clock.systemUptime) {
                let showHint = verdict.label != "done" || Referee.allowsCompletionHints
                if showHint, let hint = Referee.hint(for: verdict, browser: lastAttemptedStep?.tool == "browser") {
                    lines.append(hint)
                    receipt.decisionHint = true
                }
            }
        }

        if receipt.failureCode?.isActionRefusal != true, wantsScreenshot, !unconfirmedOpen,
           lastAttemptedStep?.tool == "browser", !lastStepReturnedBrowserImage {
            let capture = browserObservation("screenshot")
            let images = capture.content.filter { $0.dictionary["type"] as? String == "image" }
            if images.isEmpty {
                lines.append("Browser screenshot unavailable: \(BatchTool.firstLine(capture.textContent))")
            } else {
                browserImages.append(.text("Final browser screenshot."))
                browserImages.append(contentsOf: images)
            }
        }

        if stopIfCancelled() {
            appendResumeToken()
            return ToolCallResult(content: [.text(lines.joined(separator: "\n"))], isError: true, batchReceipt: receipt, deliveryState: receipt.deliveryState,
                                  handoffMetrics: localHandoffMetrics.isEmpty ? nil : localHandoffMetrics)
        }

        // Record the replay or save a completed explicit run.
        let replayWindowChanged = replayed != nil && receipt.stop == .windowChanged
        let unsafePin = savePinned && (receipt.steps.count != steps.count || receipt.stop != nil ||
            receipt.steps.contains { $0.failureCode != nil || $0.deliveryState == .outcomeUnknown ||
                $0.observation == .outcomeUnknown || $0.observation == .noEffectSeen || $0.verification == .noEffectSeen })
        lines += recipeRun.finish(app: defaultApp ?? lastApp ?? "browser",
                                  steps: savePinned && !unsafePin ? parsedSteps : steps, lines: lines,
                                  failed: failed || replayWindowChanged, stopped: (stoppedForTime && !replayWindowChanged) || receipt.failureCode?.isActionRefusal == true,
                                  remember: remember, verifiedDone: verifiedDone,
                                  finalState: observation.flatMap { $0.isError ? nil : LeanOutput.stateText(of: $0) })

        // The final read is taken; hand focus back now rather than after the reply is composed.
        focus.close()

        appendResumeToken()
        let unknownDelivery = receipt.steps.contains { $0.deliveryState == .outcomeUnknown || $0.observation == .outcomeUnknown }
        let settled = !failed && !stoppedForTime && !unknownDelivery && receipt.stop == nil
        let compactVerified = compactReply && verifiedDone && settled
        // With no check, keep the final tree or delta as the evidence. Do not compress recovery for a
        // missing observation, stuck batch or moved window.
        let compactClicks = compactReply && simpleClicks && doneConditions.isEmpty && settled
            && movedTo == nil && stuckLine == nil
            && observation.map { !$0.isError && LeanOutput.stateText(of: $0) != nil } == true
        let explicitFinalRead = lastAttemptedStep.map(\.isReadOnly) == true || (arguments["return_state"] as? Bool) == true
        let trimObservation = !explicitFinalRead && !wantsScreenshot
        let calculator = compactReply && settled && trimObservation && simpleClicks
            ? observation.flatMap { result in result.isError ? nil : LeanOutput.stateText(of: result) }
                .flatMap(BatchTool.calculatorDisplay) : nil
        // The form of the receipt can be compact while the evidence remains weak.
        // Keep the warning while collapsing acknowledged actions.
        let compactAcknowledgements = compactReply && settled && (arguments["effects"] as? Bool) == false
            && receipt.doneCheck == .weakEvidence
        let explicitReadStep = lastAttemptedStep.map { $0.isReadOnly && $0.tool != BatchTool.waitName } == true
        let receiptOnly = (arguments["return_state"] as? Bool) == false && settled && compactReply && pinnedWindow != nil
            && !wantsScreenshot && !explicitReadStep && movedTo == nil && stuckLine == nil
            && (verifiedAssignments || ((verifiedDone || receipt.doneCheck == .weakEvidence)
                                        && (observation?.isError == false || earlyCompletion != nil)))
        // Pinned batches have no post-action effect inserts. Keep the original
        // checkpoint descriptions and timing for traces when grouping the reply.
        let groupCheckpoints = receiptOnly && pendingLastEffect == nil && !successfulCheckpoints.isEmpty
        var replyLines = verifiedAssignments || compactVerified || compactClicks || compactAcknowledgements || calculator != nil || groupCheckpoints
            ? BatchTool.compactSuccessfulLines(lines, successfulCheckpoints: groupCheckpoints ? successfulCheckpoints : [:]) : lines
        if receipt.fullStepReport == nil,
           groupCheckpoints || (simpleClicks && (compactClicks || compactVerified || calculator != nil)) {
            receipt.fullStepReport = lines.joined(separator: "\n")
        }
        // A foreground batch that failed with borrowing off says what it needed, in the sentence the caller can act on.
        if let note = FocusBorrow.foregroundBatchNote(foreground: foreground, failed: failed, enabled: FocusBorrow.isEnabled) {
            replyLines.insert(note, at: 0)
        }
        var content: [ToolResultContentItem] = [.text(replyLines.joined(separator: "\n"))]
        if receiptOnly {
            receipt.observation = .omitted
            if let memoryKey { BatchObservationMemory.shared.clearShown(app: memoryKey) }
        } else if let observation {
            receipt.observation = observation.isError ? .failed : .returned
            let presented = compactReply && settled && !observation.isError && trimObservation
                && (verifiedDone || (doneConditions.isEmpty && movedTo == nil && stuckLine == nil))
                ? LeanOutput.condensed(observation, mode: .compactBatch) : observation
            var shown = presented
            if let memoryKey, !presented.isError, LeanOutput.stateText(of: presented) != nil {
                // Compare with what the model last saw for this app (a get_app_state or the previous batch),
                // not with reads inside this batch it never saw. After a failure send the full state.
                shown = LeanOutput.batchNativeObservation(
                    presented, memory: .shared, app: memoryKey,
                    allowsDiff: settled && !explicitFinalRead && (doneConditions.isEmpty || verifiedDone),
                    compactVerified: compactVerified && trimObservation
                )
            } else if compactVerified, trimObservation, lastAttemptedStep?.tool == "browser", !presented.isError {
                shown = LeanOutput.browserHeaderOnly(presented)
            }
            if let calculator {
                if let memoryKey { BatchObservationMemory.shared.clearShown(app: memoryKey) }
                let display = calculator.expression.map { "\($0) = \(calculator.input)" } ?? calculator.input
                content.append(.text("Calculator display: \(display)"))
            } else {
                content.append(contentsOf: shown.content)
            }
        }
        content.append(contentsOf: browserImages)
        // A batch stopped for time or window change did not complete: an error, with the same receipt lines.
        receipt.wantsCompactMetadata = (arguments["compact"] as? Bool) == true
        let incomplete = receipt.stop == .timeBudget || receipt.stop == .windowChanged
        return ToolCallResult(content: content, isError: (failed || incomplete) && !recoveredBrowserOutcome, batchReceipt: receipt, deliveryState: receipt.deliveryState,
                                  handoffMetrics: localHandoffMetrics.isEmpty ? nil : localHandoffMetrics)
    }
}
