import Foundation

public struct ToolResultContentItem: @unchecked Sendable {
    let dictionary: [String: Any]

    public static func text(_ text: String) -> ToolResultContentItem {
        ToolResultContentItem(
            dictionary: [
                "type": "text",
                "text": text,
            ]
        )
    }

    static func screenshotImage(_ data: Data) -> ToolResultContentItem {
        ToolResultContentItem(dictionary: [
            "type": "image", "data": data.base64EncodedString(),
            "mimeType": data.starts(with: [0xff, 0xd8, 0xff]) ? "image/jpeg" : (data.count >= 12 && String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WEBP" ? "image/webp" : "image/png"),
        ])
    }

    public static func pngImage(_ data: Data) -> ToolResultContentItem {
        ToolResultContentItem(
            dictionary: [
                "type": "image",
                "data": data.base64EncodedString(),
                "mimeType": "image/png",
            ]
        )
    }
}

public struct ToolCallResult: @unchecked Sendable {
    public let content: [ToolResultContentItem]
    public let isError: Bool
    public let deliveryState: DeliveryState
    let handoffMetrics: [String: Int]?
    let batchReceipt: TrajectoryLog.BatchReceipt?
    let failureCode: TrajectoryLog.FailureCode?
    let browserObservationURL: String?
    let browserEvidenceScope: BrowserEvidenceScope?
    let browserFullObservationText: String?
    let observedFields: [DoneCheck.Field]?
    let nativeCompletion: BatchCompletion.Observation?
    let inspectedPlan: WorkflowInspection?
    let browserContinuationTabID: Int?
    let browserPreviewPages: [[String: Any]]?
    /// A text write's delivered and verified state. Lengths and keyed digests only.
    let writeReport: TextWriteReport?

    public init(content: [ToolResultContentItem], isError: Bool = false, deliveryState: DeliveryState? = nil) {
        self.init(content: content, isError: isError, batchReceipt: nil, deliveryState: deliveryState)
    }

    init(
        content: [ToolResultContentItem], isError: Bool,
        batchReceipt: TrajectoryLog.BatchReceipt? = nil, failureCode: TrajectoryLog.FailureCode? = nil,
        browserObservationURL: String? = nil, browserContinuationTabID: Int? = nil,
        browserPreviewPages: [[String: Any]]? = nil, browserFullObservationText: String? = nil,
        browserEvidenceScope: BrowserEvidenceScope? = nil, observedFields: [DoneCheck.Field]? = nil,
        deliveryState: DeliveryState? = nil, handoffMetrics: [String: Int]? = nil,
        nativeCompletion: BatchCompletion.Observation? = nil, inspectedPlan: WorkflowInspection? = nil,
        writeReport: TextWriteReport? = nil
    ) {
        self.content = content
        self.isError = isError
        self.deliveryState = deliveryState ?? (isError ? .outcomeUnknown : .acknowledged)
        self.handoffMetrics = handoffMetrics
        self.batchReceipt = batchReceipt
        self.failureCode = failureCode
        self.browserObservationURL = browserObservationURL
        self.browserEvidenceScope = browserEvidenceScope
        self.observedFields = observedFields
        self.nativeCompletion = nativeCompletion
        self.inspectedPlan = inspectedPlan
        self.browserFullObservationText = browserFullObservationText
        self.browserContinuationTabID = browserContinuationTabID
        self.browserPreviewPages = browserPreviewPages
        self.writeReport = writeReport
    }

    public var primaryText: String? {
        content.first(where: { $0.dictionary["type"] as? String == "text" })?.dictionary["text"] as? String
    }

    /// Plain-text CLI output includes observation notes but never image bytes.
    public var textContent: String {
        content.compactMap { item in
            item.dictionary["type"] as? String == "text" ? item.dictionary["text"] as? String : nil
        }.joined(separator: "\n")
    }

    public var asDictionary: [String: Any] {
        var result: [String: Any] = [
            "content": PrivateEvidence.presented(self).content.map(\.dictionary),
            "isError": isError,
        ]
        var metadata: [String: Any] = [:]
        for (key, value) in deliveryState.metadata { metadata["godspeed/\(key)"] = value }
        metadata["godspeed/handoff"] = handoffMetrics
        metadata["godspeed/plan"] = inspectedPlan?.metadata
        metadata["godspeed/preview_pages"] = browserPreviewPages.map(PrivateEvidence.maskPages)
        metadata["godspeed/write"] = writeReport?.metadata
        let code = batchReceipt?.failureCode ?? failureCode
        if let code, code == .staleRef || code == .windowChanged || code == .verificationFailed || code.isActionRefusal {
            metadata["godspeed/error_code"] = code.rawValue
        }
        if let receipt = batchReceipt {
            var batch: [String: Any] = [
                "total_steps": receipt.totalSteps,
                "not_run": max(0, receipt.totalSteps - receipt.steps.count),
                "observation": receipt.observation.rawValue,
                "completion": receipt.doneCheck.rawValue,
            ]
            batch["original_step_numbers"] = receipt.originalStepNumbers
            batch["original_total_steps"] = receipt.originalTotalSteps
            if receipt.canSummarizeSteps, !isError {
                batch["step_summary"] = [
                    "completed": receipt.steps.count,
                    "verified": receipt.steps.filter { $0.deliveryState == .verified }.count,
                ]
            } else {
                batch["steps"] = receipt.stepMetadata
            }
            batch["stop"] = receipt.stop?.rawValue
            batch["recovery"] = receipt.recovery
            metadata["godspeed/batch"] = batch
        }
        metadata["godspeed/receipt"] = receipt
        if !metadata.isEmpty { result["_meta"] = metadata }
        return result
    }

    /// One small block a host can act on without another model request: what ran, whether an
    /// independent check passed, and the next safe action. `terminal` is true only for a verified or
    /// already satisfied result with nothing left to do. It carries counts and closed labels, no text
    /// from the task.
    var receipt: [String: Any]? {
        let tool: String
        var total = 0, completed = 0, verified = 0
        var check = "not_requested"
        var next = "decide"
        var status: String
        if let batch = batchReceipt {
            tool = "batch"
            total = batch.totalSteps
            completed = batch.steps.count
            verified = batch.steps.filter { $0.deliveryState == .verified }.count
            switch batch.doneCheck.rawValue {
            case "verified": check = "verified"
            case "weak_evidence": check = "weak_evidence"
            case "not_requested": check = "not_requested"
            default: check = "unmet"
            }
            let done = !isError && batch.stop == nil && check == "verified" && deliveryState == .verified
                && total > 0 && completed == total && total <= BatchTool.maxExtendedSteps
            status = done ? "verified" : (batch.stop != nil ? "stopped" : (isError ? "failed" : "unverified"))
            if done {
                next = "none"
            } else {
                switch batch.recovery?["action"] as? String {
                case "inspect_before_retry", "inspect_result": next = "inspect"
                case "refresh_then_continue": next = "resume"
                case "fix_then_continue": next = "fix_then_continue"
                default: next = "decide"
                }
            }
        } else if let handoff = handoffMetrics {
            tool = "handoff"
            completed = min(120, (handoff["rules"] ?? 0) + (handoff["model"] ?? 0))
            total = completed
            if handoff["verified"] == 1, handoff["already_satisfied", default: 0] == 0, !isError, deliveryState == .verified {
                status = "verified"; check = "verified"; next = "none"; verified = completed
            } else if handoff["already_satisfied"] == 1, !isError, deliveryState == .notSent,
                      ["verified", "model", "rules", "chooser", "recipe"].allSatisfy({ handoff[$0] == 0 }) {
                status = "already_satisfied"; check = "verified"; next = "none"
            } else {
                status = isError ? "failed" : "unverified"
                next = deliveryState == .outcomeUnknown ? "inspect" : "decide"
            }
        } else {
            return nil
        }
        total = min(120, max(total, completed))
        let summary: String
        switch status {
        case "verified": summary = "Verified: \(completed) of \(total) steps ran and the completion check passed."
        case "already_satisfied": summary = "Already in the requested state. Nothing was sent."
        case "stopped": summary = "Stopped after \(completed) of \(total) steps. Next: \(next)."
        case "failed": summary = "Failed after \(completed) of \(total) steps. Next: \(next)."
        default: summary = "Ran \(completed) of \(total) steps. The result is not verified."
        }
        return [
            "v": 1, "tool": tool, "status": status,
            "terminal": (status == "verified" || status == "already_satisfied") && next == "none",
            "delivered": deliveryState == .acknowledged || deliveryState == .verified,
            "steps": ["total": total, "completed": min(completed, total), "verified": min(verified, completed, total)],
            "check": check, "next": next, "summary": summary,
        ]
    }

    func replacingContent(_ content: [ToolResultContentItem], deliveryState: DeliveryState? = nil) -> ToolCallResult {
        ToolCallResult(
            content: content, isError: isError, batchReceipt: batchReceipt, failureCode: failureCode,
            browserObservationURL: browserObservationURL, browserContinuationTabID: browserContinuationTabID,
            browserPreviewPages: browserPreviewPages, browserFullObservationText: browserFullObservationText,
            browserEvidenceScope: browserEvidenceScope, observedFields: observedFields, deliveryState: deliveryState ?? self.deliveryState,
            handoffMetrics: handoffMetrics, nativeCompletion: nativeCompletion, inspectedPlan: inspectedPlan,
            writeReport: writeReport
        )
    }

    /// The same reply with a text write's report. A verified write is a verified delivery.
    func reporting(_ report: TextWriteReport) -> ToolCallResult {
        ToolCallResult(
            content: content, isError: isError, batchReceipt: batchReceipt, failureCode: failureCode,
            browserObservationURL: browserObservationURL, browserContinuationTabID: browserContinuationTabID,
            browserPreviewPages: browserPreviewPages, browserFullObservationText: browserFullObservationText,
            browserEvidenceScope: browserEvidenceScope, observedFields: observedFields,
            deliveryState: report.verified && !isError ? .verified : deliveryState,
            handoffMetrics: handoffMetrics, nativeCompletion: nativeCompletion, inspectedPlan: inspectedPlan,
            writeReport: report
        )
    }

    static func delivery(of error: Error) -> DeliveryState {
        if error is WriteVerificationFailure { return .acknowledged }
        return (error as? ComputerUseError)?.deliveryState
            ?? (error as? RequestCancellation.Cancelled)?.deliveryState
            ?? .outcomeUnknown
    }

    static func failure(_ error: Error) -> ToolCallResult {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return ToolCallResult(
            content: [.text(message)], isError: true, failureCode: TrajectoryLog.failureCode(error: error),
            deliveryState: delivery(of: error), writeReport: (error as? WriteVerificationFailure)?.report
        )
    }

    static let readTools: Set<String> = ["get_app_state", "query", "list_apps"]

    /// A thrown failure as the agent reads it: the message plus one plain sentence on whether anything
    /// reached the app, unless the message already says so. Agents read the text, not `_meta`; an error
    /// must never read as proof that nothing happened (30 Nov 2026 audit).
    static func failureReply(_ error: Error, tool: String? = nil, movesWindow: Bool = false) -> ToolCallResult {
        var base = failure(error)
        // A read sends no input, so a failed one has nothing to check for before trying again.
        if let tool, readTools.contains(tool), !movesWindow, base.deliveryState == .outcomeUnknown {
            base = base.replacingContent(base.content, deliveryState: .notSent)
        }
        guard let text = base.primaryText else { return base }
        let noted = DeliveryState.withNote(text, base.deliveryState)
        guard noted != text else { return base }
        return ToolCallResult(content: [.text(noted)], isError: true, failureCode: base.failureCode,
                              deliveryState: base.deliveryState, writeReport: base.writeReport)
    }

    public static func text(_ text: String, isError: Bool = false, deliveryState: DeliveryState? = nil) -> ToolCallResult {
        ToolCallResult(content: [.text(text)], isError: isError, deliveryState: deliveryState)
    }
}
