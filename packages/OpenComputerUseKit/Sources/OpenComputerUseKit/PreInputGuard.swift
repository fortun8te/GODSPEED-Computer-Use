import Foundation

/// Stops a batch before input when a sheet or dialog appeared after a step that should not open one.
///
/// A batch is planned against one view of the app. When typing triggers a validation alert, the next
/// Return or Tab in the plan goes to that alert instead of the field. The step that opened it was
/// delivered, but the steps after it were planned for a window that is now covered, so they are not sent.
/// Steps that are expected to open a dialog (clicks, menus, shortcuts, Return) are still followed into it.
enum PreInputGuard {
    /// The step a later check is compared against: its app, its tool and the surface count before it ran.
    struct Baseline: Equatable {
        let number: Int
        let description: String
        let pid: pid_t
        let tool: String
        let opensSurface: Bool
        let surfaceGeneration: UInt64
    }

    /// Keys that edit or move within the current field. Anything else may submit, dismiss or open something.
    static let fieldKeys: Set<String> = [
        "up", "down", "left", "right", "arrowleft", "arrowright", "left_arrow", "right_arrow",
        "delete", "backspace", "forwarddelete", "forward_delete", "home", "end", "pageup", "pagedown",
        "page_up", "page_down",
    ]

    /// Whether a step may itself open a sheet or dialog. Unknown tools count as openers, so the
    /// guard only stops after steps that are known to stay inside the current window.
    static func mayOpenSurface(tool: String, arguments: [String: Any]) -> Bool {
        switch tool {
        case "scroll", "set_value":
            return false
        case "type_text":
            let text = (arguments["text"] as? String) ?? ""
            return text.contains("\n") || text.contains("\r")
        case "press_key":
            guard let raw = arguments["key"] as? String else { return true }
            let parts = ComputerUseService.canonicalKey(raw).split(separator: "+").map(String.init)
            guard let key = parts.last, !parts.contains(where: { ["cmd", "ctrl", "alt"].contains($0) }) else { return true }
            return !(key.count == 1 || fieldKeys.contains(key))
        default:
            return true
        }
    }

    /// Whether the next input step must stop. `current` is the app's surface count now; nil when
    /// the app is not watched, which keeps the batch running as before.
    static func shouldStop(after baseline: Baseline?, nextPid: pid_t?, nextIsInput: Bool, current: UInt64?) -> Bool {
        guard let baseline, nextIsInput, let nextPid, nextPid == baseline.pid, let current else { return false }
        return !baseline.opensSurface && current != baseline.surfaceGeneration
    }

    /// The reply line for a stop. Names the step whose input was delivered and the steps that were not sent.
    static func stopLine(app: String, afterStep number: Int, description: String, notRun: String) -> String {
        "A sheet or dialog opened in \(app) after step \(number) (\(description)), which was not expected to open one. "
            + "Steps \(notRun) were not run; read the app before continuing."
    }
}
