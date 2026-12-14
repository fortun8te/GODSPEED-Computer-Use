import Foundation

/// A structural plan is data, never a request to operate on an app. Keep the executable
/// steps nested so that an older server that does not know this mode cannot execute them.
struct WorkflowInspection: Sendable {
    let count: Int
    let writeSteps: [Int]
    let checks: Int

    var metadata: [String: Any] {
        ["total_steps": count, "write_steps": writeSteps, "checks": checks, "executed": false]
    }

    static func inspect(_ arguments: [String: Any]) throws -> ToolCallResult {
        try RequestCancellation.check(delivery: .notSent)
        guard Set(arguments.keys).isSubset(of: ["inspect_plan", "strict_background"]),
              let plan = arguments["inspect_plan"] as? [String: Any],
              Set(plan.keys).isSubset(of: ["app", "steps", "window_id", "pin_window", "templates", "extended",
                                            "strict_background", "done_when", "compact", "return_state", "effects",
                                            "screenshot", "goal", "remember", "foreground"]) else {
            throw ComputerUseError.invalidArguments("Supply inspect_plan alone with explicit native batch steps.")
        }
        for key in ["pin_window", "strict_background", "extended", "compact", "return_state", "effects", "screenshot", "remember", "foreground"] {
            if let value = plan[key], CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() {
                throw ComputerUseError.invalidArguments("\(key) must be true or false.")
            }
        }
        let strict = StrictBackground.enabled() || StrictBackground.requestedBy(BatchTool.name, arguments: plan)
        return try StrictBackground.$requested.withValue(strict) {
            try StrictBackground.validate(BatchTool.name, arguments: plan)
            let app = try ActionOptions.string("app", in: plan)
            let pin = plan["pin_window"] as? Bool == true
            let id = try validatedQueryWindowID(plan["window_id"])
            let extended = plan["extended"] as? Bool == true
            let limit = extended ? BatchTool.maxExtendedSteps : BatchTool.maxSteps
            guard !pin || (app != nil && id == nil),
                  !extended || (pin && plan["templates"] != nil),
                  plan["templates"] == nil || pin,
                  plan["foreground"] as? Bool != true else {
                throw ComputerUseError.invalidArguments("Check the background window binding and native template options.")
            }
            var raw = plan["steps"]
            if let templates = plan["templates"] {
                raw = try BatchTool.expandTemplates(raw, definitions: templates, limit: limit)
            }
            let checks = try DoneCheck.parse(plan["done_when"])
            let parsed = try BatchTool.parseSteps(raw, defaultApp: app, limit: limit)
            guard !parsed.contains(where: { $0.tool == "browser" }) else {
                throw ComputerUseError.invalidArguments("Inspect browser steps through the browser adapter.")
            }
            if pin, let app { try BatchTool.validateAutomaticPin(parsed, app: app, background: true) }
            let steps = try BatchTool.binding(parsed, to: id, app: app)
            try ComputerUseToolDispatcher.preflightBatchTargets(steps)
            let writes = steps.enumerated().compactMap { $0.element.isReadOnly ? nil : $0.offset + 1 }
            let result = Self(count: steps.count, writeSteps: writes, checks: checks.count)
            let line = "Plan valid. \(result.count) steps, \(writes.count) writes, \(checks.count) final checks. Nothing was sent. Live targets and permissions are checked during execution."
            return ToolCallResult(content: [.text(line)], isError: false, deliveryState: .notSent, inspectedPlan: result)
        }
    }
}
