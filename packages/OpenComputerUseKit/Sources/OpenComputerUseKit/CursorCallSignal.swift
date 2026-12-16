import CoreGraphics
import Foundation

/// A keyboard command or a receipt can decorate only its own window. Never reuse
/// the last cursor just because it happens to be visible on this connection.
struct CursorEventTarget: Equatable, Sendable {
    var windowID: CGWindowID?
    var pid: pid_t?

    static func menuWindow(pid: pid_t, windows: [[String: Any]]) -> CGWindowID? {
        var found: CGWindowID?
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            if found != nil { return nil }
            found = id
        }
        return found
    }

    func matches(window: CGWindowID?, process: pid_t?) -> Bool {
        guard windowID != nil || pid != nil else { return false }
        if let windowID, windowID != window { return false }
        if let pid, pid != process { return false }
        return true
    }
}

/// A call can contain many actions. Keep just the last real target, never a title,
/// field value or document. This lives for the synchronous dispatcher scope only.
final class CursorCallSignal: @unchecked Sendable {
    @TaskLocal static var current: CursorCallSignal?
    private let lock = NSLock()
    private var lastTarget: CursorEventTarget?
    private let client = ClientScope.current

    static let quietTools: Set<String> = ["list_apps", "clipboard", "browser", "browser_batch", "teach", "parallel_batches"]
    static let actionTools: Set<String> = AgentWindowGlow.glowTools.union(["batch", "handoff", "save_as", "hover"])

    /// A step that fails before resolving its app cannot borrow the previous step's cursor.
    static func beginStep(_ name: String) {
        guard actionTools.contains(name), let current, current.client == ClientScope.current else { return }
        current.changeTarget(nil)
    }

    static func note(_ target: CursorEventTarget) {
        guard let current, current.client == ClientScope.current else { return }
        current.changeTarget(target.windowID == nil ? nil : target)
    }

    private func changeTarget(_ target: CursorEventTarget?) {
        let old = lock.withLock {
            let previous = lastTarget
            lastTarget = target
            return previous
        }
        guard old != target else { return }
        if old != nil { VisualCursorSupport.performCursorAnimation { SoftwareCursorOverlay.callEnded(outcome: nil) } }
        if let target { VisualCursorSupport.performCursorAnimation { SoftwareCursorOverlay.callStarted(target: target) } }
    }

    static func around(tool: String, _ operation: () throws -> ToolCallResult) rethrows -> ToolCallResult {
        guard !quietTools.contains(tool), VisualCursorSupport.isEnabled,
              VisualCursorSupport.settings.feedbackEnabled else { return try operation() }
        let call = CursorCallSignal()
        var outcome: CursorStatus?
        defer {
            let target = call.lock.withLock { call.lastTarget }
            if let target {
                VisualCursorSupport.performCursorAnimation { [outcome] in SoftwareCursorOverlay.callEnded(outcome: outcome, target: target) }
            }
        }
        do {
            let result = try $current.withValue(call, operation: operation)
            outcome = Self.outcome(tool: tool, result: result)
            return result
        } catch {
            outcome = Self.outcome(tool: tool, result: .failure(error))
            throw error
        }
    }

    static func outcome(tool: String, result: ToolCallResult) -> CursorStatus? {
        guard actionTools.contains(tool) else { return nil }
        if result.deliveryState == .outcomeUnknown { return .uncertain }
        if result.isError { return .failed }
        if tool == "hover" { return nil }
        if let batch = result.batchReceipt {
            guard batch.steps.contains(where: { $0.deliveryState != .notSent }) else { return nil }
            if batch.doneCheck == .unmet || batch.stop != nil || batch.steps.contains(where: { $0.failureCode != nil }) {
                return .failed
            }
            // Classify only the receipt, never user text. A strong final check can
            // reconcile an earlier ambiguous click. A weak match cannot.
            guard batch.steps.count == batch.totalSteps else { return .uncertain }
            if batch.doneCheck == .verified && result.deliveryState == .verified { return .done }
            if batch.doneCheck == .weakEvidence || batch.doneCheck == .skipped ||
                batch.steps.contains(where: {
                    $0.deliveryState == .outcomeUnknown || $0.observation == .outcomeUnknown ||
                    $0.observation == .noEffectSeen || $0.verification == .noEffectSeen
                }) { return .uncertain }
            return .delivered
        }
        switch result.deliveryState {
        case .notSent: return nil
        case .acknowledged: return .delivered
        case .verified: return .done
        case .outcomeUnknown: return .uncertain
        }
    }
}
