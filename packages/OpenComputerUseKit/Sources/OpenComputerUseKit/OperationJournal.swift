import Darwin
import Foundation

/// A durable record of dispatch attempts. The journal never drives execution.
struct OperationJournal: Sendable {
    /// PID alone is reusable. Record the kernel's process start time too. Old rows
    /// lacked an owner, so they remain recoverable after upgrading.
    struct Writer: Codable, Sendable {
        let pid: pid_t
        let start: UInt64?

        private static func started(_ pid: pid_t) -> UInt64? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_start_tvsec > 0 else { return nil }
            return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        }

        static let current = Writer(pid: getpid(), start: started(getpid()))

        var isLive: Bool {
            if let start, let actual = Self.started(pid) { return actual == start }
            // Lack of permission to inspect a living writer isn't a crash.
            return kill(pid, 0) == 0 || errno != ESRCH
        }
    }

    struct Entry: Codable, Sendable {
        /// `reported` marks an unfinished intent that was already shown to the model after a restart.
        enum Phase: String, Codable, Sendable { case intent, outcome, reported }

        let operationID: UUID
        let requestID: UUID
        let tool: String
        /// The app the operation targeted, if any. Never arguments, labels or reply text.
        let app: String?
        /// Free-form goals can contain the very text an action writes. Decode legacy
        /// rows without that field and never carry it into a notice or compaction.
        var step: Int? = nil
        var writer: Writer? = nil
        let phase: Phase
        let state: DeliveryState
        let time: Date
    }

    private struct Recording: Sendable {
        let journal: OperationJournal
        let requestID = UUID()
    }

    /// The durability steps taken for each append, in order. Tests observe them through `onFlush`.
    enum Flush: Sendable, Equatable { case fullSync, fsync, directory }

    @TaskLocal private static var recording: Recording?

    /// One dispatch context per synchronous batch invocation. Only step numbers
    /// belong in the machine-wide journal, never the task description.
    private final class BatchCursor: @unchecked Sendable {
        var step: Int?
    }

    @TaskLocal private static var batchCursor: BatchCursor?

    static func withBatchGoal<T>(_ goal: String, _ body: () throws -> T) rethrows -> T {
        try $batchCursor.withValue(BatchCursor(), operation: body)
    }

    /// Called before each batch step is sent. Outside a batch this does nothing.
    static func markBatchStep(_ number: Int) {
        batchCursor?.step = number
    }

    static let shared = OperationJournal(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".godspeed/journal", isDirectory: true))

    let directory: URL
    var onFlush: (@Sendable (Flush) -> Void)? = nil
    /// Past this size, the next append rewrites the file with unfinished intents only.
    var rotateAboveBytes: Int = 8 * 1024 * 1024
    private var file: URL { directory.appendingPathComponent("operations.jsonl") }

    static func withRecording<T>(_ journal: Self = shared, _ body: () throws -> T) rethrows -> T {
        if recording != nil { return try body() }
        return try $recording.withValue(Recording(journal: journal), operation: body)
    }

    static func recordStep(
        tool: String, arguments: [String: Any], _ body: () throws -> ToolCallResult
    ) throws -> ToolCallResult {
        guard let recording, mustRecord(tool: tool, arguments: arguments) else { return try body() }
        return try recording.journal.record(tool: tool, requestID: recording.requestID, app: appName(arguments),
                                            step: batchCursor?.step, body)
    }

    private static func appName(_ arguments: [String: Any]) -> String? {
        guard let app = arguments["app"] as? String else { return nil }
        let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(80))
    }

    private static func mustRecord(tool: String, arguments: [String: Any]) -> Bool {
        guard ToolDefinitions.isKnown(tool), tool != BatchTool.name, tool != HandoffTool.name else { return false }
        let action = (arguments["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if tool == "browser", let action {
            if action == "batch" { return false }
            if ["peek", "open_many", "read_many"].contains(ComputerUseToolDispatcher.canonicalBrowserAction(action)) {
                return true // The preview creates temporary tabs.
            }
        }
        if tool == "query", let app = arguments["app"] as? String, SettingsPanes.isSettings(app) {
            return SettingsPanes.paneName(in: arguments) != nil
        }
        if tool == "get_app_state", let placement = arguments["window_placement"] as? String {
            return ["agent_display", "restore"].contains(placement.lowercased())
        }
        return !BatchTool.Step(tool: tool, arguments: arguments).isReadOnly
    }

    func record(tool: String, requestID: UUID, app: String? = nil, step: Int? = nil,
                _ body: () throws -> ToolCallResult) throws -> ToolCallResult {
        let intent: Entry
        do { intent = try begin(tool: tool, requestID: requestID, app: app, step: step) }
        catch {
            throw ComputerUseError.notSent("The operation journal could not save the intent. No input was sent.")
        }

        if RequestCancellation.requested {
            try? finish(intent, state: .notSent)
            throw RequestCancellation.Cancelled(deliveryState: .notSent)
        }
        let result: ToolCallResult
        do { result = try body() }
        catch {
            try? finish(intent, state: ToolCallResult.delivery(of: error))
            throw error
        }

        do {
            try finish(intent, state: result.deliveryState)
        } catch {
            throw ComputerUseError.stateUnavailable("The operation journal could not save the outcome. Outcome unknown. Inspect the result before retrying.")
        }
        return result
    }

    func begin(tool: String, requestID: UUID, app: String? = nil, step: Int? = nil, writer: Writer? = .current) throws -> Entry {
        // Keep the journal free of request payloads, target labels and reply text.
        guard ToolDefinitions.isKnown(tool) else { throw CocoaError(.fileWriteUnknown) }
        let entry = Entry(operationID: UUID(), requestID: requestID, tool: tool, app: app, step: step, writer: writer,
                          phase: .intent, state: .outcomeUnknown, time: Date())
        try append(entry)
        return entry
    }

    func finish(_ intent: Entry, state: DeliveryState) throws {
        try append(Entry(operationID: intent.operationID, requestID: intent.requestID, tool: intent.tool,
                         app: intent.app, step: intent.step,
                         phase: .outcome, state: state, time: Date()))
    }

    /// Intents with no outcome and no report yet. Recovery never replays them.
    func unfinishedIntents() throws -> [Entry] {
        try recoveredEntries().filter { $0.phase == .intent }
    }

    /// Select and acknowledge under the same exclusive lock as writers. A
    /// simultaneous first reply cannot double-report an operation, or replace a
    /// just-finished outcome with a stale "reported" marker.
    func takeRestartPage(limit: Int) throws -> (entries: [Entry], more: Int) {
        guard limit > 0, let handle = try openExistingLocked(mode: LOCK_EX) else { return ([], 0) }
        let unfinished = try Self.latestEntries(handle).values
            .filter { $0.phase == .intent && $0.writer?.isLive != true }
            .sorted { $0.time < $1.time }
        let page = Array(unfinished.prefix(limit))
        guard !page.isEmpty else { return ([], 0) }
        var rows = Data([10])
        for entry in page {
            let marker = Entry(operationID: entry.operationID, requestID: entry.requestID, tool: entry.tool,
                               app: entry.app, step: entry.step, phase: .reported, state: entry.state, time: Date())
            rows.append(try JSONEncoder().encode(marker))
            rows.append(10)
        }
        try handle.write(contentsOf: rows)
        try flushToDisk(handle.fileDescriptor)
        return (page, unfinished.count - page.count)
    }

    /// An intent without an outcome stays unknown. Reading the file has no side effects.
    /// The file is streamed in chunks, so recovery never holds the whole journal in memory.
    func recoveredEntries() throws -> [Entry] {
        guard let handle = try openExistingLocked(mode: LOCK_SH) else { return [] }
        return try Self.latestEntries(handle).values.sorted { $0.time < $1.time }
    }

    /// The file may have rotated between open and flock. Read and mark only the
    /// currently named inode. Checking for notices never creates a journal.
    private func openExistingLocked(mode: Int32) throws -> FileHandle? {
        while true {
            let flags = mode == LOCK_SH ? O_RDONLY : O_RDWR | O_APPEND
            let fd = open(file.path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ENOENT { return nil }
                throw posixError()
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try lock(fd, mode: mode)
            if try isCurrentFile(fd) { return handle }
        }
    }

    private func isCurrentFile(_ fd: Int32) throws -> Bool {
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0, lstat(file.path, &named) == 0 else { throw posixError() }
        return opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }

    /// The last entry per operation, read chunk by chunk. The caller holds the journal's lock.
    private static func latestEntries(_ handle: FileHandle) throws -> [UUID: Entry] {
        let decoder = JSONDecoder()
        var entries: [UUID: Entry] = [:]
        func consume(_ line: Data) {
            // An interrupted append can leave a partial line. An earlier synced intent still stands.
            if let entry = try? decoder.decode(Entry.self, from: line) { entries[entry.operationID] = entry }
        }
        var carry = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            let parts = chunk.split(separator: 10, omittingEmptySubsequences: false)
            for (index, part) in parts.enumerated() {
                carry.append(contentsOf: part)
                if index < parts.count - 1 {
                    if !carry.isEmpty { consume(carry) }
                    carry.removeAll(keepingCapacity: true)
                }
            }
        }
        if !carry.isEmpty { consume(carry) }
        return entries
    }

    private func append(_ entry: Entry) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let json = try JSONEncoder().encode(entry)
        var (handle, created) = try openLocked()
        if try size(of: handle) > rotateAboveBytes {
            try compact()
            (handle, created) = try openLocked()
        }
        // Start on a new line even when the last writer died mid-append.
        try handle.write(contentsOf: Data([10]) + json + Data([10]))
        // The intent must survive a power cut before anything is sent. An outcome need not: losing it
        // leaves the operation unknown, which is the careful answer, and the next intent flushes it too.
        if entry.phase == .intent { try flushToDisk(handle.fileDescriptor) }
        // A new file is only durable once its directory entry is durable too.
        if created { try syncDirectory() }
    }

    /// Opens the journal exclusively. Rotation replaces the file, so an open handle to the old file is retried.
    private func openLocked() throws -> (FileHandle, created: Bool) {
        while true {
            let existed = access(file.path, F_OK) == 0
            let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixError() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try lock(fd, mode: LOCK_EX)
            guard try isCurrentFile(fd) else { continue }
            return (handle, !existed)
        }
    }

    private func size(of handle: FileHandle) throws -> Int {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { throw posixError() }
        return Int(info.st_size)
    }

    /// Replaces the journal with its unfinished intents. Called with the journal locked.
    /// The rename is atomic, so a crash leaves either the old file or the compacted one.
    private func compact() throws {
        let source = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw posixError() }
        let keep = try Self.latestEntries(FileHandle(fileDescriptor: source, closeOnDealloc: true))
            .values.filter { $0.phase == .intent }.sorted { $0.time < $1.time }
        let temporary = directory.appendingPathComponent("operations.jsonl.compacting")
        unlink(temporary.path)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        let encoder = JSONEncoder()
        var data = Data()
        for entry in keep { data.append(contentsOf: [10] + (try encoder.encode(entry)) + [10]) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        try flushToDisk(fd)
        guard rename(temporary.path, file.path) == 0 else { throw posixError() }
        try syncDirectory()
    }

    /// macOS fsync does not flush the drive cache. F_FULLFSYNC does, so fsync is only the fallback.
    private func flushToDisk(_ fd: Int32) throws {
        try Self.flushFile(fd, onFlush: onFlush)
    }

    static func flushFile(_ fd: Int32, onFlush: (@Sendable (Flush) -> Void)? = nil) throws {
        onFlush?(.fullSync)
        while fcntl(fd, F_FULLFSYNC) != 0 {
            if errno == EINTR { continue }
            onFlush?(.fsync)
            try syncDescriptor(fd)
            return
        }
    }

    private func syncDirectory() throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        onFlush?(.directory)
        try Self.syncDescriptor(fd)
    }

    static func syncDescriptor(_ fd: Int32) throws {
        while fsync(fd) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private func lock(_ fd: Int32, mode: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        while flock(fd, mode) != 0 {
            if errno != EINTR { throw posixError() }
        }
    }

    private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Bounded, non-repeating notices for orphaned intents. A large backlog is paged across replies.
final class RestartNoticeState: @unchecked Sendable {
    static let shared = RestartNoticeState(journal: .shared)

    private let lock = NSLock()
    private let journal: OperationJournal
    private var delivered = false

    init(journal: OperationJournal) { self.journal = journal }

    func claim() -> String? {
        lock.withLock {
            guard !delivered, let page = try? journal.takeRestartPage(limit: 3) else { return nil }
            delivered = page.more == 0
            guard !page.entries.isEmpty else { return nil }
            let names = page.entries.map { entry -> String in
                var name = entry.app.map { "\(entry.tool) in \($0)" } ?? entry.tool
                if let step = entry.step { name += " (step \(step))" }
                return name
            }
            let shown = names.joined(separator: ", ") + (page.more > 0 ? " and \(page.more) more" : "")
            return "After a restart: \(shown) may or may not have happened. Read the app before repeating it."
        }
    }
}

/// Appends a bounded restart notice to a tool reply when one is available.
public enum OperationRestartNotice {
    public static func attach(to envelope: [String: Any], requestLine: String) -> [String: Any] {
        attach(to: envelope, requestLine: requestLine, state: .shared)
    }

    static func attach(to envelope: [String: Any], requestLine: String, state: RestartNoticeState) -> [String: Any] {
        guard let request = try? JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any] else { return envelope }
        // Pipelined MCP lines arrive wrapped as {"kind":"mcp","line":...}.
        let rpcText = request["kind"] as? String == "mcp" ? request["line"] as? String : requestLine
        guard let rpcText, let call = try? JSONSerialization.jsonObject(with: Data(rpcText.utf8)) as? [String: Any],
              call["method"] as? String == "tools/call",
              let line = envelope["response"] as? String,
              var rpc = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              var result = rpc["result"] as? [String: Any],
              var content = result["content"] as? [[String: Any]],
              let text = state.claim()
        else { return envelope }
        content.append(["type": "text", "text": text])
        result["content"] = content
        rpc["result"] = result
        guard let data = try? JSONSerialization.data(withJSONObject: rpc, options: [.withoutEscapingSlashes]),
              let rewritten = String(data: data, encoding: .utf8) else { return envelope }
        var output = envelope
        output["response"] = rewritten
        return output
    }
}

/// Enables the local write-ahead journal for a production CLI call.
public func withOperationJournal<T>(_ body: () throws -> T) rethrows -> T {
    try OperationJournal.withRecording { try body() }
}
