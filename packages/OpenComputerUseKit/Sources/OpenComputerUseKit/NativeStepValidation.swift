import ApplicationServices
import Foundation

/// Structural admission is independent of the current desktop. Apply the same rules to
/// every stage before any input. Live authorization, identity and readiness are checked
/// again at the actual action, since a prior step may have changed them.
enum NativeStepValidation {
    struct Query {
        let text: String?
        let texts: [String]?
        let compact: Bool
        let waitMs: Int?
        let role: String?
        let exact: Bool
        let limit: Int
        let maxNodes: Int
        let windowID: CGWindowID?

        init(_ args: [String: Any]) throws {
            text = try validatedQueryString(args["text"], key: "text")
            role = try validatedQueryString(args["role"], key: "role")
            texts = try QueryGroup.terms(args["texts"], single: text)
            compact = try flag("compact", in: args, default: texts != nil)
            waitMs = try positiveInt("wait_ms", in: args)
            if let waitMs, waitMs > 10_000 || args["window_id"] == nil {
                throw ComputerUseError.invalidArguments("wait_ms needs a window_id and accepts up to 10000 ms.")
            }
            guard texts != nil || [text, role].contains(where: { $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }) else {
                throw ComputerUseError.invalidArguments("query requires at least one of text or role")
            }
            exact = try validatedQueryExact(args["exact"])
            limit = try positiveInt("limit", in: args) ?? 20
            maxNodes = try positiveInt("max_nodes", in: args) ?? 500
            windowID = try validatedQueryWindowID(args["window_id"])
        }
    }

    struct State {
        let windowID: CGWindowID?
        let placement: WindowPlacement
        let textLimit: SnapshotTextLimit
        let treeLimits: AccessibilityTreeLimits
        let observation: SnapshotObservationOptions
        let compact: Bool
        let settleMs: Int?
        let visualQueries: [String]
        let visualRegion: CGRect?

        init(_ args: [String: Any]) throws {
            windowID = try validatedQueryWindowID(args["window_id"])
            guard args["window_placement"] == nil || args["window_placement"] is String,
                  let parsed = try? parseWindowPlacement(args["window_placement"] as? String) else {
                throw ComputerUseError.invalidArguments("window_placement must be keep, agent_display or restore.")
            }
            placement = parsed
            guard windowID == nil || placement == .keep else {
                throw ComputerUseError.invalidArguments("A window-bound read cannot move the window.")
            }
            visualQueries = try VisualSearch.queries(args["visual_queries"])
            visualRegion = try VisualSearch.region(args["visual_region"])
            if visualRegion != nil, visualQueries.isEmpty {
                throw ComputerUseError.invalidArguments("visual_region requires visual_queries.")
            }
            if !visualQueries.isEmpty {
                guard windowID != nil, try flag("include_ax", in: args, default: true),
                      try flag("include_screenshot", in: args, default: false) else {
                    throw ComputerUseError.invalidArguments("visual_queries requires window_id, include_ax and include_screenshot: true.")
                }
            }
            observation = try SnapshotObservationOptions(
                includeAX: flag("include_ax", in: args, default: true),
                includeScreenshot: flag("include_screenshot", in: args, default: LeanDefaults.includeScreenshot),
                includeRefs: flag("include_refs", in: args, default: false),
                includeMenuBar: flag("include_menu_bar", in: args, default: false)
            )
            try observation.validate()
            compact = try flag("compact", in: args, default: LeanOutput.usesCompactReads) && visualQueries.isEmpty
            treeLimits = try AccessibilityTreeLimits.defaults.replacing(
                maxNodeCount: positiveInt("max_tree_nodes", in: args),
                maxDepth: positiveInt("max_tree_depth", in: args)
            )
            if (args["text_limit"] as? String)?.lowercased() == SnapshotTextLimit.maxKeyword {
                textLimit = .max
            } else if let size = try positiveInt("text_limit", in: args) {
                textLimit = SnapshotTextLimit(maxCount: size)
            } else {
                textLimit = .defaults
            }
            // Internal reads request zero to skip settling.
            if let value = args["settle_ms"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
               value.doubleValue == 0 { settleMs = nil }
            else { settleMs = try positiveInt("settle_ms", in: args) }
        }
    }

    private static func flag(_ key: String, in args: [String: Any], default fallback: Bool) throws -> Bool {
        guard let raw = args[key] else { return fallback }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw ComputerUseError.invalidArguments("\(key) must be a boolean")
        }
        return number.boolValue
    }

    static func positiveInt(_ key: String, in args: [String: Any]) throws -> Int? {
        guard let raw = args[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = (raw as? Int) ?? Int(exactly: number.doubleValue), value > 0 else {
            let suffix = key == "text_limit" ? " or max" : ""
            throw ComputerUseError.invalidArguments("\(key) must be a positive integer\(suffix)")
        }
        return value
    }

    struct Click {
        let method: ClickMethod
        let count: Int
        let button: String
        let modifiers: [String]
        let x: Double?
        let y: Double?
        let placement: ClickPlacement?

        init(_ args: [String: Any]) throws {
            let precise = ActionOptions.usesStrictRoute("click", args)
            count = try ActionOptions.integer("click_count", in: args, range: 1...(precise ? 3 : 32)) ?? 1
            guard args["click_method"] == nil || args["click_method"] is String,
                  let route = try? parseClickMethod(args["click_method"] as? String) else {
                throw ComputerUseError.invalidArguments("Unsupported click_method.")
            }
            method = route
            guard args["mouse_button"] == nil || args["mouse_button"] is String,
                  let kind = MouseButtonKind(rawValue: (args["mouse_button"] as? String ?? "left").lowercased()) else {
                throw ComputerUseError.invalidArguments("mouse_button must be left, right or middle.")
            }
            button = kind.rawValue
            modifiers = try NativeStepValidation.modifiers(args)
            x = try coordinate("x", in: args)
            y = try coordinate("y", in: args)
            let control = ["ref", "label", "labels", "element_index"].contains { args[$0] != nil }
            guard (x == nil) == (y == nil), control || x != nil else {
                throw ComputerUseError.invalidArguments("click at pixels needs both x and y (from a screenshot)")
            }
            if precise {
                guard route == .auto || route == .appPost else {
                    throw ComputerUseError.backgroundUnsupported("Precise clicks use window-addressed delivery.")
                }
                guard kind == .left || count == 1 else {
                    throw ComputerUseError.invalidArguments("Multiple precise clicks need the left button.")
                }
                guard control ? x == nil : !ClickPlacement.isRequested(args) && count == 1 else {
                    throw ComputerUseError.invalidArguments("Use a control for anchors, offsets or multiple clicks.")
                }
                placement = try ClickPlacement(args)
                return
            }
            placement = nil
            let bound = args["window_id"] != nil || args["ref"] != nil
            if bound && (route == .global || route == .appPost || (args["ref"] != nil && route == .skyClick)) {
                throw ComputerUseError.invalidArguments("Use accessibility delivery for a bound element.")
            }
            if route == .accessibility && !control {
                throw ComputerUseError.invalidArguments("Accessibility clicks need an element.")
            }
            if route == .skyClick || (bound && route == .auto && !control) {
                guard kind == .left, count <= 2 else {
                    throw ComputerUseError.invalidArguments("sky_click requires one or two left clicks.")
                }
            }
        }
    }

    private static func coordinate(_ key: String, in args: [String: Any]) throws -> Double? {
        guard let raw = args[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              // No screenshot is this large, and a huge value would trap when it is turned into a whole number.
              number.doubleValue <= 100_000 else {
            throw ComputerUseError.invalidArguments("\(key) must be a screenshot coordinate from 0 to 100000.")
        }
        return number.doubleValue
    }

    static func modifiers(_ args: [String: Any]) throws -> [String] {
        guard let raw = args["modifiers"] else { return [] }
        guard let names = raw as? [String] else {
            throw ComputerUseError.invalidArguments("modifiers must be an array of key names.")
        }
        _ = try dragModifierFlags(names)
        return names
    }

    static func validateDrag(_ args: [String: Any]) throws -> DragOptions? {
        let options = try DragOptions.isRequested(args) ? DragOptions(args) : nil
        for side in ["from", "to"] {
            let index = args["\(side)_index"] ?? (side == "from" ? args["element_index"] : nil)
            let label = args["\(side)_label"] ?? (side == "from" ? args["label"] : nil)
            let control = normalizedElementIndexArgument(index) ?? (label as? String)
            try DragOptions.validateEndpoint(index: control, x: coordinate("\(side)_x", in: args),
                                             y: coordinate("\(side)_y", in: args), name: side == "from" ? "source" : "destination")
        }
        return options
    }

    static func keyMethod(_ args: [String: Any]) throws -> KeyMethod {
        guard args["key_method"] == nil || args["key_method"] is String,
              let method = try? parseKeyMethod(args["key_method"] as? String) else {
            throw ComputerUseError.invalidArguments("Unsupported key_method.")
        }
        return method
    }

    static func validate(_ tool: String, arguments: [String: Any]) throws {
        let args = ArgumentNormalizer.normalize(tool: tool, arguments: arguments, lastApp: nil)
        if let problem = ArgumentNormalizer.problem(tool: tool, arguments: args) {
            throw ComputerUseError.invalidArguments(problem)
        }
        if let app = args["app"], !(app is String) {
            throw ComputerUseError.invalidArguments("app must be a string.")
        }
        _ = try flag("strict_background", in: args, default: false)
        _ = try VisualSearch.actionToken(tool: tool, arguments: args)
        try StrictBackground.validate(tool, arguments: args)
        switch tool {
        case "query": _ = try Query(args)
        case "get_app_state": _ = try State(args)
        case "wait_for":
            guard try ControlWait(args) != nil else {
                throw ComputerUseError.invalidArguments("wait_for requires a supported control condition.")
            }
        case "scroll":
            guard let direction = args["direction"] as? String, ["up","down","left","right"].contains(direction.lowercased()) else {
                throw ComputerUseError.invalidArguments("scroll needs up, down, left or right.")
            }
            if try ScrollChunks(args) == nil, let raw = args["pages"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    throw ComputerUseError.invalidArguments("pages must be a positive number.")
                }
                try ComputerUseService.validateScrollPages(number.doubleValue)
            }
        case "click": _ = try Click(args)
        case "drag":
            _ = try modifiers(args)
            _ = try validateDrag(args)
        case "hover":
            _ = try ActionOptions.duration("dwell_ms", in: args, maxMs: 2000)
        case "type_text": _ = try keyMethod(args)
        case "press_key":
            let method = try keyMethod(args)
            if try ActionOptions.duration("hold_ms", in: args, maxMs: 1000) != nil {
                guard method == .auto, let key = args["key"] as? String, PrivateClipboard.Action(key: key) == nil else {
                    throw ComputerUseError.backgroundUnsupported("A held key needs the automatic route and cannot be a clipboard shortcut.")
                }
            }
        case "select_text":
            _ = try TextRangeRequest(args)
            if args["selection"] != nil {
                guard let mode = args["selection"] as? String, TextSelectionMode(rawValue: mode) != nil else {
                    throw ComputerUseError.invalidArguments("selection must be text, cursor_before or cursor_after.")
                }
            }
            for key in ["text", "prefix", "suffix"] where args[key] != nil && !(args[key] is String) {
                throw ComputerUseError.invalidArguments("\(key) must be a string.")
            }
        case "gesture": _ = try GestureAction(arguments: args)
        case "set_value":
            guard args["value"] is String else { throw ComputerUseError.invalidArguments("set_value needs a literal value.") }
        default: break
        }
    }
}
