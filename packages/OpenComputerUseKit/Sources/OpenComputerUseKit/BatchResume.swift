import Darwin
import Foundation

/// A stopped batch keeps pending step structure and delivery receipts for 24 hours.
/// Typed values are replaced with slots that the caller fills on resume.
enum BatchResume {
    static let lifetime: TimeInterval = 24 * 60 * 60

    /// Tests point the store at a temporary folder. Production uses the journal folder.
    @TaskLocal static var directoryOverride: URL?

    static var directory: URL {
        directoryOverride ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".godspeed/journal/resume", isDirectory: true)
    }

    /// Canonicalize aliases before redaction. Otherwise a legacy wait like
    /// "until" carries a copy of the previous write into an unprotected field.
    private static let privateKeys = ["text", "value", "expected_value", "values", "expected_values", "done_when",
                                      "prefix", "suffix", "gone", "window", "document_path", "new_name",
                                      "from_value", "equals", "verify"]

    private static func normalizedArguments(_ step: BatchTool.Step, app: String? = nil) -> [String: Any] {
        var arguments = ArgumentNormalizer.normalize(tool: step.tool, arguments: step.arguments, lastApp: app)
        if step.tool == BatchTool.waitName {
            for (alias, key) in BatchEffects.Wait.keyAliases.sorted(by: { $0.key < $1.key }) {
                if let value = arguments.removeValue(forKey: alias), arguments[key] == nil { arguments[key] = value }
            }
            // The parser adds settle=true for some shorthand waits. A missing or
            // malformed fresh predicate must never silently become a plain pause.
            if let wait = try? BatchEffects.Wait(arguments: arguments), wait.kind != .settle {
                arguments["settle"] = nil
            }
        }
        return arguments
    }

    struct Stored: Codable, Sendable, Equatable {
        let number: Int
        let tool: String
        /// JSON of the step's arguments, without window_id and without slot values.
        let arguments: Data
        /// Argument key to the slot name that holds its value on resume.
        let slots: [String: String]
    }

    struct Sent: Codable, Sendable, Equatable {
        let number: Int
        let tool: String
        let state: DeliveryState
        var observation: String? = nil
        var verification: String? = nil
        var tabID: String? = nil
        var failureCode: String? = nil
        var durationMs: Double? = nil
    }

    /// Completion operators survive a restart; their values do not. Every
    /// caller-supplied string is supplied again, including paths and labels.
    struct Completion: Codable, Sendable, Equatable {
        let fixed: [String: String]
        let slots: [String: String]
    }

    struct Record: Codable, Sendable, Equatable {
        let id: String
        let createdAt: Date
        let expiresAt: Date
        let app: String?
        let goal: String
        /// Legacy completion data. New records use `completion` without payloads.
        let doneWhen: Data?
        let windowID: UInt32?
        let processID: Int32?
        let total: Int
        /// Steps that did not run: never attempted, or refused before any input was sent.
        var pending: [Stored]
        /// Steps that ran or may have run, including completed reads and waits.
        var sent: [Sent]
        /// The initial concrete window, including for batches without an explicit pin.
        var originalWindowID: UInt32? = nil
        var requiresFreshSteps: Bool? = nil
        var strictBackground: Bool? = nil
        var backgroundOnly: Bool? = nil
        var completion: [Completion]? = nil
        /// PIDs and window IDs can be reused after an application exits. A
        /// continuation belongs to the original application lifetime as well.
        var processLaunchDate: Date? = nil
        /// Only records created with payload-redacted goals may expose their
        /// goal in a progress capsule. Missing markers belong to older records.
        var privacyVersion: Int? = nil
        /// Only a consumed archive may carry this marker. Older claims are intentionally uncertain.
        var claimClosed: Bool? = nil

        var targetWindowID: UInt32? { windowID ?? originalWindowID }
        var safeGoal: String { privacyVersion == 1 ? goal : "" }

        /// One immutable position per expanded step. A partial or reordered
        /// checkpoint must not silently skip a write or run it twice.
        var hasValidStructure: Bool {
            guard (1...BatchTool.maxExtendedSteps).contains(total),
                  pending.count + sent.count == total, expiresAt > createdAt,
                  expiresAt.timeIntervalSince(createdAt) <= lifetime + 0.001,
                  sent.map(\.number) == sent.map(\.number).sorted(),
                  pending.map(\.number) == pending.map(\.number).sorted(),
                  (sent.map(\.number) + pending.map(\.number)).sorted() == Array(1...total),
                  pending.allSatisfy({ step in
                      step.slots.allSatisfy { key, slot in
                          (privateKeys.contains(key) || key == "goal") && slot == "step-\(step.number)-\(key)"
                      }
                  }) else { return false }
            return (completion ?? []).enumerated().allSatisfy { i, item in
                item.fixed.allSatisfy { key, value in
                    switch key {
                    case "since_start": value == "changed" && item.slots["field"] != nil
                    case "state": item.slots["control"] != nil && NativeControlState.Predicate(rawValue: value) != nil
                    default: false
                    }
                } && !item.slots.isEmpty
                    && item.slots.allSatisfy { $0.value == "batch-done-\(i + 1)-\($0.key)" }
            }
        }

        /// A failed action that was already dispatched stays out of pending.
        /// Automatic continuation would otherwise skip the unresolved prerequisite.
        var blockedStep: Int? {
            sent.first { step in
                TrajectoryLog.BatchReceipt.requiresInspection(delivery: step.state, failed: step.failureCode != nil,
                                                              observation: step.observation, verdict: step.verification)
            }?.number
        }

        func requireClearHistory() throws {
            if claimClosed == true { throw claimed }
            if sent.contains(where: { $0.state == .outcomeUnknown }) {
                throw ComputerUseError.notSent("Inspect the saved step with uncertain delivery in the app, then send the remaining steps explicitly.")
            }
            if let number = blockedStep {
                throw ComputerUseError.notSent("Verify the result of step \(number) in the app before sending dependent steps explicitly. Its input will not be repeated.")
            }
        }

        var canContinue: Bool {
            guard claimClosed != true, hasValidStructure, !pending.isEmpty, let app, !app.isEmpty, app != "browser",
                  processID != nil, processLaunchDate != nil, let targetWindowID,
                  doneWhen == nil, !sent.contains(where: { $0.tool == "browser" }),
                  (try? requireClearHistory()) != nil,
                  let work = try? pendingStructure(of: self) else { return false }
            return (try? BatchTool.binding(work, to: targetWindowID, app: app)) != nil
        }

        var slotNames: [String] {
            (pending.flatMap { $0.slots.values } + (completion ?? []).flatMap { $0.slots.values }).sorted()
        }
    }

    private static func delivery(_ result: TrajectoryLog.BatchReceipt.Step, number: Int, tool: String,
                                 tab: String? = nil) -> Sent? {
        let state: DeliveryState = result.observation == .outcomeUnknown ? .outcomeUnknown : result.deliveryState
        guard state != .notSent else { return nil }
        return Sent(number: number, tool: tool, state: state, observation: result.observation?.rawValue,
                    verification: result.verification?.rawValue, tabID: tab,
                    failureCode: result.failureCode?.rawValue, durationMs: result.durationMs)
    }

    /// Builds a checkpoint using the original target and step numbers.
    static func record(steps: [BatchTool.Step], receipt: TrajectoryLog.BatchReceipt, goal: String, doneWhen: Any?,
                       app: String?, windowID: UInt32?, processID: Int32?, now: Date = Date(),
                       originalWindowID: UInt32? = nil, browserTabs: [Int: Int] = [:],
                       requiresFreshSteps: Bool = false, continuing prior: Record? = nil,
                       processLaunchDate: Date? = nil) -> Record? {
        guard prior == nil || prior?.pending.count == steps.count,
              prior?.doneWhen == nil,
              let completion = try? completionTemplate(doneWhen) else { return nil }
        var pending: [Stored] = []
        var sent = prior?.sent ?? []
        var needsFreshTarget = prior?.requiresFreshSteps == true || requiresFreshSteps
        for (index, step) in steps.enumerated() {
            let number = prior?.pending[index].number ?? index + 1
            let tab = step.tool == "browser"
                ? browserTabs[index].map { String($0) } ?? step.arguments["tab_id"].map { String(describing: $0) }
                : nil
            if index < receipt.steps.count, let result = delivery(receipt.steps[index], number: number, tool: step.tool, tab: tab) {
                // An explicit switch invalidates an unpinned batch's original
                // document binding. Do not bind the next "Save" back to it.
                if windowID == nil, step.tool == BatchTool.waitName,
                   case .window = (try? BatchEffects.Wait(arguments: step.arguments))?.kind {
                    needsFreshTarget = true
                }
                sent.append(result)
                continue
            }
            guard let stored = stored(step, number: number, batchWindowID: windowID) else { return nil }
            pending.append(stored)
        }
        guard !pending.isEmpty || (receipt.stop != nil && !sent.isEmpty) else { return nil }
        let privateValues = steps.flatMap { step -> [String] in
            let normalized = normalizedArguments(step, app: app)
            return privateKeys.flatMap { strings(in: normalized[$0]) }
        } + strings(in: doneWhen)
        var savedGoal = prior?.safeGoal ?? goal
        for value in Set(privateValues).filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            savedGoal = savedGoal.replacingOccurrences(of: value, with: "[value omitted]")
        }
        return Record(id: UUID().uuidString, createdAt: now, expiresAt: now.addingTimeInterval(lifetime),
                      app: prior == nil ? app : prior?.app, goal: savedGoal, doneWhen: nil,
                      windowID: prior == nil ? windowID : prior?.windowID,
                      processID: prior == nil ? processID : prior?.processID,
                      total: prior?.total ?? steps.count, pending: pending, sent: sent.sorted { $0.number < $1.number },
                      originalWindowID: prior == nil ? originalWindowID : prior?.originalWindowID,
                      requiresFreshSteps: needsFreshTarget,
                      strictBackground: StrictBackground.enabled(), backgroundOnly: backgroundOnlyMode(),
                      completion: prior?.completion ?? completion,
                      processLaunchDate: prior == nil ? processLaunchDate : prior?.processLaunchDate,
                      privacyVersion: prior == nil ? 1 : prior?.privacyVersion)
    }

    private static func strings(in value: Any?) -> [String] {
        if let string = value as? String { return [string] }
        if let object = value as? [String: Any] { return object.values.flatMap { strings(in: $0) } }
        if let array = value as? [Any] { return array.flatMap { strings(in: $0) } }
        return []
    }

    private static func completionEntries(_ raw: Any?) throws -> [[String: String]] {
        // Validate the whole list first, including its entry limit. Canonicalize
        // within each entry so multiple predicates remain grouped on resume.
        _ = try DoneCheck.parse(raw)
        guard let raw, !(raw is NSNull) else { return [] }
        let entries = (raw as? [Any]) ?? [raw]
        return try entries.map { entry in
            var arguments: [String: String] = [:]
            for condition in try DoneCheck.parse(entry) {
                arguments.merge(condition.arguments) { _, new in new }
            }
            return arguments
        }
    }

    private static func completionTemplate(_ raw: Any?) throws -> [Completion] {
        completionTemplate(entries: try completionEntries(raw))
    }

    private static func completionTemplate(entries: [[String: String]]) -> [Completion] {
        entries.enumerated().map { index, arguments in
            let fixed = arguments.filter { $0.key == "since_start" || $0.key == "state" }
            let slots = Dictionary(uniqueKeysWithValues: arguments.keys.filter { fixed[$0] == nil }.map {
                ($0, "batch-done-\(index + 1)-\($0)")
            })
            return Completion(fixed: fixed, slots: slots)
        }
    }

    /// Recover only the slots requested by the checkpoint. The plan stays
    /// caller-owned, and no typed values are added to the checkpoint store.
    static func values(fromSavedPlan source: [String: Any], for record: Record) throws -> [String: Any] {
        func mismatch() -> ComputerUseError {
            .notSent("The saved plan does not match the checkpoint. Supply the original batch or parallel batch plan.")
        }
        try record.requireClearHistory()
        guard let app = record.app, app != "browser", record.doneWhen == nil,
              !record.sent.contains(where: { $0.tool == "browser" }),
              !record.pending.isEmpty else { throw mismatch() }
        _ = try pendingStructure(of: record)
        let plan: [String: Any]
        if let jobs = source["jobs"] as? [[String: Any]] {
            let matches = jobs.filter { $0["app"] as? String == app }
            guard matches.count == 1, let match = matches.first else { throw mismatch() }
            plan = match
        } else {
            plan = source
        }
        guard plan["app"] as? String == app, let raw = plan["steps"] as? [Any], !raw.isEmpty else { throw mismatch() }
        if let rawWindow = plan["window_id"] {
            guard let window = try validatedQueryWindowID(rawWindow), window == record.windowID else { throw mismatch() }
        }
        let limit = (plan["extended"] as? Bool) == true ? BatchTool.maxExtendedSteps : BatchTool.maxSteps
        let expanded = try plan["templates"].map { try BatchTool.expandTemplates(raw, definitions: $0, limit: limit) } ?? raw
        let steps = try BatchTool.binding(BatchTool.parseSteps(expanded, defaultApp: app, limit: limit),
                                         to: record.windowID, app: app)
        guard steps.count == record.total, record.sent.allSatisfy({
            $0.number > 0 && steps.indices.contains($0.number - 1) && steps[$0.number - 1].tool == $0.tool
        }) else { throw mismatch() }
        var result: [String: Any] = [:]
        for saved in record.pending {
            guard saved.number > 0, steps.indices.contains(saved.number - 1) else { throw mismatch() }
            let step = steps[saved.number - 1]
            guard let shape = stored(step, number: saved.number, batchWindowID: record.windowID),
                  shape.tool == saved.tool, shape.arguments == saved.arguments, shape.slots == saved.slots
            else { throw mismatch() }
            let arguments = normalizedArguments(step)
            for (key, slot) in saved.slots { result[slot] = arguments[key] }
        }
        let completion = record.completion ?? []
        let entries = try completionEntries(plan["done_when"])
        let originalChecks = completionTemplate(entries: entries)
        guard completion.count == originalChecks.count,
              zip(completion, originalChecks).allSatisfy({ $0.0.fixed == $0.1.fixed && $0.0.slots == $0.1.slots })
        else { throw mismatch() }
        for (check, entry) in zip(completion, entries) {
            for (key, slot) in check.slots { result[slot] = entry[key] }
        }
        return result
    }

    /// Reconstruct the original predicate structure before preflight or claim.
    /// An old payload-bearing checkpoint needs fresh instructions, never a
    /// silently discarded completion check.
    static func completionArguments(of record: Record, values: [String: Any]) throws -> [[String: String]]? {
        guard record.doneWhen == nil else {
            throw ComputerUseError.notSent("This checkpoint contains legacy completion values. Send the remaining steps with a fresh done_when check.")
        }
        guard let templates = record.completion, !templates.isEmpty else { return nil }
        var missing: [String] = []
        let arguments = templates.map { template in
            var entry = template.fixed
            for (key, slot) in template.slots {
                guard let value = values[slot] as? String, key == "equals" || !value.isEmpty else {
                    missing.append(slot)
                    continue
                }
                entry[key] = value
            }
            return entry
        }
        guard missing.isEmpty else {
            throw ComputerUseError.invalidArguments("Provide these completion values again to resume: \(missing.sorted().joined(separator: ", ")).")
        }
        _ = try DoneCheck.parse(arguments)
        return arguments
    }

    static func stored(_ step: BatchTool.Step, number: Int, batchWindowID: UInt32?) -> Stored? {
        // Browser continuations require a fresh driver/tab inspection. Keep only
        // the operation number and explicit tab, never URLs or browser payloads.
        // Batch parsing preserves several accepted argument aliases until dispatch.
        // Normalize before removing private values, otherwise e.g. `content` or
        // `newValue` survives on disk and bypasses the fresh-value slot on resume.
        let normalized = normalizedArguments(step)
        var arguments = step.tool == "browser"
            ? normalized.filter { $0.key == "tab_id" } : normalized
        if step.tool != HandoffTool.name, let batchWindowID,
           (try? validatedQueryWindowID(arguments["window_id"])) == batchWindowID {
            arguments.removeValue(forKey: "window_id")
        }
        var slots: [String: String] = [:]
        var privateKeys = Self.privateKeys
        if step.tool == HandoffTool.name, let goal = arguments["goal"] as? String,
           privateKeys.flatMap({ strings(in: arguments[$0]) }).contains(where: { !$0.isEmpty && goal.contains($0) }) {
            // A handoff goal can repeat a value from its form payload. Supply
            // that goal again rather than changing its action semantics.
            privateKeys.append("goal")
        }
        for key in privateKeys where arguments[key] != nil {
            arguments.removeValue(forKey: key)
            slots[key] = "step-\(number)-\(key)"
        }
        guard JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) else { return nil }
        return Stored(number: number, tool: step.tool, arguments: data, slots: slots)
    }

    /// Validate persisted structure without supplying or reading private values.
    /// Inspection and execution share these rules, so recovery guidance cannot
    /// advertise a plan that execution will always refuse.
    static func pendingStructure(of record: Record) throws -> [BatchTool.Step] {
        guard !record.pending.contains(where: { $0.tool == "browser" }) else {
            throw ComputerUseError.notSent("Inspect the browser tab and send the remaining steps explicitly.")
        }
        if record.requiresFreshSteps == true {
            throw ComputerUseError.notSent("Read the current target and send the remaining steps explicitly.")
        }
        return try record.pending.map { stored in
            guard let object = try JSONSerialization.jsonObject(with: stored.arguments) as? [String: Any] else {
                throw ComputerUseError.invalidArguments("The saved resume step \(stored.number) is unreadable. Send the steps again.")
            }
            let normalized = normalizedArguments(.init(tool: stored.tool, arguments: object), app: record.app)
            if stored.tool == BatchTool.waitName, stored.slots["window"] != nil {
                throw ComputerUseError.notSent("A window switch cannot resume in the original window. Inspect the target first.")
            }
            if BatchTool.usesPositionalTargets([.init(tool: stored.tool, arguments: object)])
                || BatchTool.usesPositionalTargets([.init(tool: stored.tool, arguments: normalized)]) {
                throw ComputerUseError.notSent("Resume step \(stored.number) uses a target tied to an old snapshot. Read the target and send the remaining steps with fresh targets.")
            }
            // Older checkpoints could retain a typed alias without a slot. Do
            // not silently reuse that value after reconnecting or restarting.
            if privateKeys.contains(where: { normalized[$0] != nil }) {
                throw ComputerUseError.notSent("Resume step \(stored.number) contains a saved value without a fresh-value slot. Send the remaining steps explicitly with current values.")
            }
            var arguments = normalized
            // Handoff resolves its own initial observation. Give it the original
            // window explicitly, just like the native steps bound at dispatch.
            // A front-window switch between preflight and dispatch must not move it.
            if stored.tool == HandoffTool.name, let window = record.windowID ?? record.originalWindowID {
                if let explicit = try validatedQueryWindowID(arguments["window_id"]), explicit != window {
                    throw ComputerUseError.windowChanged(window)
                }
                arguments["window_id"] = window
            }
            return BatchTool.Step(tool: stored.tool, arguments: arguments)
        }
    }

    /// Steps ready to run again: validated structure with fresh caller values.
    static func steps(of record: Record, values: [String: Any]) throws -> [BatchTool.Step] {
        let structure = try pendingStructure(of: record)
        let missing = record.pending.flatMap { step in
            step.slots.compactMap { key, slot -> String? in
                let value = values[slot]
                let valid: Bool
                switch key {
                case "values", "done_when": valid = value is [String: Any] || value is [Any]
                case "expected_values": valid = value is [String: String]
                case "verify": valid = value is [String: Any]
                default: valid = value is String
                }
                return valid ? nil : slot
            }
        }.sorted()
        guard missing.isEmpty else {
            throw ComputerUseError.invalidArguments("Provide these values again to resume: \(missing.joined(separator: ", ")).")
        }
        return zip(record.pending, structure).map { stored, step in
            var arguments = step.arguments
            for (key, slot) in stored.slots { arguments[key] = values[slot] }
            return BatchTool.Step(tool: step.tool, arguments: arguments)
        }
    }

    /// Refuses an expired token, or one whose app process or pinned window is no longer the same.
    static func check(_ record: Record, now: Date, liveProcessID: Int32?, liveWindowID: UInt32?,
                      liveProcessLaunchDate: Date? = nil) throws {
        try checkExpiry(record, now: now)
        let window = record.targetWindowID
        guard let processID = record.processID, processID == liveProcessID,
              let window, window == liveWindowID else {
            if let windowID = window { throw ComputerUseError.windowChanged(windowID) }
            throw ComputerUseError.invalidArguments("WINDOW_CHANGED. The app changed since the batch stopped. Read it again and send the remaining steps.")
        }
        guard let launch = record.processLaunchDate, launch == liveProcessLaunchDate else {
            throw ComputerUseError.notSent("The original application lifetime could not be confirmed. The app may have restarted. Read it again and send the remaining steps explicitly.")
        }
    }

    // Tokens are published once, then atomically moved to an immutable claim
    // before input. A crash can strand a claim, but must never re-enable it.
    private static let maximumRecordBytes = 16 * 1024 * 1024

    private static func canonicalID(_ id: String) throws -> String {
        guard let uuid = UUID(uuidString: id) else {
            throw ComputerUseError.invalidArguments("RESUME_NOT_FOUND. The checkpoint token is invalid.")
        }
        return uuid.uuidString
    }

    private static let missing = ComputerUseError.notSent(
        "RESUME_NOT_FOUND. No active checkpoint matches this token. Inspect the current app before deciding what remains."
    )
    private static let claimed = ComputerUseError.notSent(
        "RESUME_NOT_FOUND. This checkpoint was already claimed. It may still be running. Use inspect_resume and check the app before any further input."
    )
    private static let unreadable = ComputerUseError.notSent(
        "The checkpoint could not be verified. Inspect the app before deciding what remains."
    )

    /// Use a directory descriptor throughout so a rename of the folder cannot
    /// redirect a write or claim. The writer never publishes world-readable files.
    private static func withStore<T>(create: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        let folder = directory
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? missing : unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw unreadable }
        return try body(fd)
    }

    private static func read(_ name: String, id: String, in directory: Int32) throws -> Record? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw unreadable
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= maximumRecordBytes,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(info.st_size)),
              data.count == info.st_size, let record = try? JSONDecoder().decode(Record.self, from: data),
              record.id == id, record.hasValidStructure else { throw unreadable }
        return record
    }

    private static func checkExpiry(_ record: Record, now: Date) throws {
        guard now < record.expiresAt else {
            throw ComputerUseError.invalidArguments("RESUME_EXPIRED. This checkpoint expired. Read the app and confirm which steps remain.")
        }
    }

    private static func publish(_ record: Record, in folder: Int32, replacingClaim: Bool) throws {
        guard record.hasValidStructure else { throw unreadable }
        let data = try JSONEncoder().encode(record)
        guard data.count <= maximumRecordBytes else { throw unreadable }
        let temporary = "." + UUID().uuidString + ".tmp"
        let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw unreadable }
        defer { close(fd); unlinkat(folder, temporary, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        try OperationJournal.flushFile(fd)
        let destination = record.id + (replacingClaim ? ".claimed.json" : ".json")
        let flags: UInt32 = replacingClaim ? 0 : UInt32(RENAME_EXCL)
        guard renameatx_np(folder, temporary, folder, destination, flags) == 0 else { throw unreadable }
        try OperationJournal.syncDescriptor(folder)
    }

    static func save(_ record: Record, now: Date = Date()) throws {
        let id = try canonicalID(record.id)
        guard record.id == id, record.claimClosed != true else { throw unreadable }
        try withStore(create: true) { folder in
            prune(folder, now: now)
            // A second publication must not undo a previous claim.
            guard try read(id + ".claimed.json", id: id, in: folder) == nil else { throw claimed }
            try publish(record, in: folder, replacingClaim: false)
        }
    }

    /// The caller can lose the final reply even after an entire continuation ran.
    /// Retire the claim with its actual delivery rows, never with the caller's
    /// rehydrated arguments. A crashed writer leaves the conservative open claim.
    static func closeClaim(_ record: Record, receipt: TrajectoryLog.BatchReceipt) throws {
        let id = try canonicalID(record.id)
        guard id == record.id, record.claimClosed != true,
              receipt.originalStepNumbers == record.pending.map(\.number),
              receipt.originalTotalSteps == record.total, receipt.totalSteps == record.pending.count,
              receipt.steps.count <= receipt.totalSteps else { throw unreadable }
        var final = record
        final.claimClosed = true
        final.pending = []
        for (index, step) in record.pending.enumerated() {
            if index < receipt.steps.count,
               let sent = delivery(receipt.steps[index], number: step.number, tool: step.tool) {
                final.sent.append(sent)
            } else {
                final.pending.append(step)
            }
        }
        final.sent.sort { $0.number < $1.number }
        try withStore { folder in
            guard try read(id + ".claimed.json", id: id, in: folder) == record else { throw unreadable }
            try publish(final, in: folder, replacingClaim: true)
        }
    }

    /// A claimed token is inspection-only. Its old pending list does not prove which
    /// actions have run since the claim, even when the previous process exited.
    static func inspect(_ token: String, now: Date = Date()) throws -> (record: Record, consumed: Bool) {
        let id = try canonicalID(token)
        return try withStore { folder in
            let current = try read(id + ".json", id: id, in: folder)
            if let archive = try read(id + ".claimed.json", id: id, in: folder) {
                try checkExpiry(archive, now: now)
                return (archive, true)
            }
            guard let current else { throw missing }
            guard current.claimClosed != true else { throw claimed }
            if now >= current.expiresAt {
                _ = unlinkat(folder, id + ".json", 0)
                try checkExpiry(current, now: now)
            }
            return (current, false)
        }
    }

    static func load(_ id: String, now: Date = Date()) throws -> Record {
        let result = try inspect(id, now: now)
        guard !result.consumed else { throw claimed }
        return result.record
    }

    /// Cancellation or an expired request leaves the checkpoint available for a fresh request.
    static func checkRequest(deadline: TimeInterval?) throws {
        try RequestCancellation.check(delivery: .notSent)
        if let deadline, !(ProcessInfo.processInfo.systemUptime < deadline) {
            throw ComputerUseError.notSent("The resume request deadline elapsed. No remaining step was sent; the checkpoint is still available.")
        }
    }

    /// Compare the preflighted content at the claim boundary. Never dispatch if
    /// durable archival fails or a different record took the preflighted file's place.
    static func claim(_ token: String, deadline: TimeInterval? = nil, expected: Record? = nil, now: Date = Date()) throws {
        try checkRequest(deadline: deadline)
        let id = try canonicalID(token)
        try withStore { folder in
            let source = id + ".json"
            let archive = id + ".claimed.json"
            guard let record = try read(source, id: id, in: folder) else {
                if try read(archive, id: id, in: folder) != nil { throw claimed }
                throw missing
            }
            try checkExpiry(record, now: now)
            guard record.claimClosed != true, expected == nil || record == expected else { throw unreadable }
            try checkRequest(deadline: deadline)
            guard renameatx_np(folder, source, folder, archive, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST || errno == ENOENT { throw claimed }
                throw unreadable
            }
            do {
                try OperationJournal.syncDescriptor(folder)
                guard try read(archive, id: id, in: folder) == record else { throw unreadable }
            } catch {
                throw ComputerUseError.notSent("The checkpoint claim could not be confirmed. Inspect the app before continuing.")
            }
        }
    }

    static func consume(_ id: String, now: Date = Date()) throws -> Record {
        let record = try load(id, now: now)
        try claim(id, expected: record, now: now)
        return record
    }

    /// Resolves the process and requested or current window from the same app descriptor.
    static func liveState(app: String?, windowID: UInt32?) -> (processID: Int32?, windowID: UInt32?, processLaunchDate: Date?) {
        guard let app, let descriptor = try? AppDiscovery.resolveRunning(app) else { return (nil, nil, nil) }
        let window = (try? SnapshotBuilder.resolveTargetWindow(for: descriptor, windowID: windowID))?.windowID
        return (descriptor.pid, window, descriptor.processLaunchDate)
    }

    private static func prune(_ folder: Int32, now: Date) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            let id = String(name.prefix(36))
            guard UUID(uuidString: id) != nil, name == id + ".json" || name == id + ".claimed.json",
                  let record = try? read(name, id: id, in: folder), now >= record.expiresAt else { continue }
            _ = unlinkat(folder, name, 0)
        }
    }

    /// Reply lines: the token, the steps it will run, the steps not repeated, and any values to supply.
    static func replyLines(for record: Record) -> [String] {
        let pending = ranges(record.pending.map(\.number))
        let eligible = record.canContinue
        var lines = [record.pending.isEmpty
            ? "Batch checkpoint \(record.id)."
            : "Resume \(record.id): steps \(pending) of \(record.total) did not run."]
        if record.sent.contains(where: { $0.state == .outcomeUnknown }) {
            lines.append("Inspect the uncertain step before sending any remaining actions.")
        } else if record.pending.contains(where: { $0.tool == "browser" }) || record.sent.contains(where: { $0.tool == "browser" }) {
            lines.append("Inspect the browser tab and send the remaining steps explicitly.")
        } else if let number = record.blockedStep {
            lines.append("Verify the result of step \(number) in the app before deciding how to continue.")
        } else if !record.pending.isEmpty, !eligible {
            lines.append("Read the target and send the remaining steps explicitly.")
        } else if !record.pending.isEmpty {
            lines.append("Send batch with resume \"\(record.id)\" to continue if the original target still matches (valid 24 hours).")
        }
        if !record.sent.isEmpty {
            // Surface a late uncertain write even in a long batch.
            let uncertain = record.sent.filter { $0.state == .outcomeUnknown }
            let shown = uncertain + record.sent.filter { $0.state != .outcomeUnknown }
            let named = shown.prefix(5).map { sent in
                let detail = sent.state == .outcomeUnknown ? "outcome unknown" : sent.verification ?? sent.observation ?? sent.state.rawValue
                let tab = sent.tabID.map { " on tab \($0)" } ?? ""
                return "step \(sent.number) \(sent.tool) (\(detail))\(tab)"
            }
            let more = record.sent.count > 5 ? " and \(record.sent.count - 5) more" : ""
            lines.append("Saved receipts: \(named.joined(separator: ", "))\(more). Inspect the current state before deciding what to do next.")
        }
        if eligible, !record.slotNames.isEmpty {
            lines.append("Provide values for \(record.slotNames.joined(separator: ", ")) when resuming.")
        }
        return lines
    }

    /// "6-10" for a run of consecutive numbers, "2, 5-6" for gaps.
    static func ranges(_ numbers: [Int]) -> String {
        var parts: [String] = []
        var start: Int?
        var last: Int?
        for number in numbers {
            if let current = last, number == current + 1 { last = number; continue }
            if let s = start, let l = last { parts.append(s == l ? "\(s)" : "\(s)-\(l)") }
            start = number
            last = number
        }
        if let s = start, let l = last { parts.append(s == l ? "\(s)" : "\(s)-\(l)") }
        return parts.joined(separator: ", ")
    }
}
