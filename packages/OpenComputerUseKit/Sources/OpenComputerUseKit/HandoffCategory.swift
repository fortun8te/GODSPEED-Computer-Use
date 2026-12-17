import Foundation

/// How one handoff ended, for accounting. A refusal that sent nothing is a different event from a
/// failed attempt: mixing them made 88 of 146 recorded handoffs look like errors and made the median
/// latency look better than any real attempt. Closed set, shared with the evidence index.
enum HandoffCategory: String, Sendable {
    case verified
    /// The check already held. Nothing was sent.
    case alreadySatisfied = "already_satisfied"
    /// Stopped on purpose and handed back with options or weak evidence. Not an error.
    case needsHost = "needs_host"
    /// A policy or precondition refused the work before any input.
    case guardRefusal = "guard_refusal"
    case malformedRequest = "malformed_request"
    /// The window or the ranked observation changed, or expired, before dispatch.
    case staleObservation = "stale_observation"
    case budgetExceeded = "budget_exceeded"
    /// The local model was answering another request.
    case helperBusy = "helper_busy"
    case executionError = "execution_error"
    case cancelled

    /// Deliberate stops that never attempted the task. Report them apart from attempts.
    var isRefusal: Bool { self == .guardRefusal || self == .malformedRequest }

    init(error: Error) {
        switch TrajectoryLog.failureCode(error: error) {
        case .invalidArguments, .unsupportedTool: self = .malformedRequest
        case .backgroundUnsupported, .approvalRequired, .actionDenied, .permissionDenied: self = .guardRefusal
        case .staleState, .staleRef, .windowChanged: self = .staleObservation
        case .timeout: self = .budgetExceeded
        case .cancelled: self = .cancelled
        case .appNotFound, .stateUnavailable, .recipeVerification, .verificationFailed, .internalError: self = .executionError
        case .toolError:
            // `notSent` shares this code: a precondition refused the work and nothing reached the app.
            if let error = error as? ComputerUseError, case .notSent = error { self = .guardRefusal } else { self = .executionError }
        }
    }

    /// For a handoff result that carries no category of its own (a refusal returned by a nested call).
    init(result: ToolCallResult) {
        let code = result.batchReceipt?.failureCode ?? result.failureCode
        if let code, code.isActionRefusal { self = .guardRefusal; return }
        if code == .staleRef || code == .windowChanged || code == .staleState { self = .staleObservation; return }
        if code == .timeout { self = .budgetExceeded; return }
        if code == .cancelled { self = .cancelled; return }
        if result.handoffMetrics?["verified"] == 1 { self = .verified; return }
        if result.handoffMetrics?["already_satisfied"] == 1 { self = .alreadySatisfied; return }
        self = result.isError ? .executionError : .needsHost
    }
}
