import AppKit
import CryptoKit
import Darwin
import Foundation

/// A private before/after observation. It never publishes new element indexes.
struct BatchCompletion {
    enum Target: Equatable {
        case native(pid: pid_t, launch: Date, window: UInt32)
        case browser(tab: Int, generation: Int)
    }

    struct Observation {
        let target: Target
        var screen: String?
        var url: String?
        var canProveAbsence: Bool
        var observedFields: [DoneCheck.Field]? = nil
        var browserDocument: BrowserDocumentIdentity? = nil
        var controls: [NativeControlState] = []

        func control(_ label: String) -> NativeControlState? {
            guard case .native = target, canProveAbsence else { return nil }
            let name = DoneCheck.normalizedFieldLabel(label)
            let matches = controls.filter { DoneCheck.normalizedFieldLabel($0.label) == name }
            return matches.count == 1 ? matches.first : nil
        }

        func fieldValue(_ label: String) -> String? {
            if case .browser = target {
                return observedFields.flatMap { DoneCheck.uniqueFieldValue($0, label: label) }
            }
            if let screen, DoneCheck.normalizedFieldLabel(label) == "edit field",
               let display = BatchTool.calculatorDisplay(screen) {
                return display.input
            }
            if let observedFields { return DoneCheck.uniqueFieldValue(observedFields, label: label) }
            return screen.flatMap { DoneCheck.exactFieldValue($0, label: label) }
        }
    }

    struct Artifact: Equatable {
        let modified: Date
        let size: UInt64
        let digest: SHA256.Digest?
        let inode: UInt64
        let device: UInt64

        func changed(from previous: Artifact, since start: Date) -> Bool {
            inode != previous.inode || device != previous.device || size != previous.size
                || (modified > previous.modified && modified >= start)
                || (digest != nil && previous.digest != nil && digest != previous.digest)
        }

        private struct Metadata: Equatable {
            let modified: Date
            let size: UInt64
            let inode: UInt64
            let device: UInt64
        }

        private static func attributes(_ path: String) throws -> Metadata? {
            let values = try FileManager.default.attributesOfItem(atPath: path)
            guard values[.type] as? FileAttributeType == .typeRegular,
                  let date = values[.modificationDate] as? Date, let size = values[.size] as? NSNumber,
                  let inode = values[.systemFileNumber] as? NSNumber,
                  let device = values[.systemNumber] as? NSNumber else { return nil }
            return Metadata(modified: date, size: size.uint64Value, inode: inode.uint64Value, device: device.uint64Value)
        }

        enum Sample {
            case absent
            case unavailable
            case file(Artifact)
        }

        static func sample(_ path: String) -> Sample {
            let metadata: Metadata
            do {
                guard let found = try attributes(path) else { return .unavailable }
                metadata = found
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return .absent
            } catch {
                return .unavailable
            }

            do {
                // Keep large exports cheap. Size and mtime suffice when either changes.
                let digest: SHA256.Digest?
                if metadata.size <= 16 * 1024 * 1024 {
                    // The path could change between stat and open. Never follow a replacement link or wait on a pipe.
                    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                    guard fd >= 0 else { return .unavailable }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    var opened = stat()
                    guard fstat(fd, &opened) == 0, opened.st_ino == metadata.inode,
                          UInt64(UInt32(bitPattern: opened.st_dev)) == metadata.device,
                          opened.st_mode & S_IFMT == S_IFREG else { return .unavailable }
                    var hash = SHA256()
                    var remaining = metadata.size
                    while remaining > 0 {
                        guard let data = try handle.read(upToCount: Int(min(remaining, 64 * 1024))), !data.isEmpty else {
                            return .unavailable
                        }
                        hash.update(data: data)
                        remaining -= UInt64(data.count)
                    }
                    digest = hash.finalize()
                } else {
                    digest = nil
                }
                guard try attributes(path) == metadata else { return .unavailable }
                return .file(Artifact(modified: metadata.modified, size: metadata.size, digest: digest,
                                      inode: metadata.inode, device: metadata.device))
            } catch {
                return .unavailable
            }
        }
    }

    let startedAt: Date
    let before: Observation?
    private let files: [String: Artifact.Sample]

    init(conditions: [DoneCheck.Condition], startedAt: Date, before: Observation? = nil) {
        self.startedAt = startedAt
        self.before = before
        var files: [String: Artifact.Sample] = [:]
        for condition in conditions {
            switch condition {
            case .fileChanged(let path), .fileExists(let path):
                if files[path] == nil { files[path] = Artifact.sample(path) }
            default: break
            }
        }
        self.files = files
    }

    func meets(_ condition: DoneCheck.Condition, after: Observation?) -> Bool {
        if case .fileChanged(let path) = condition {
            guard let prior = files[path], case .file(let current) = Artifact.sample(path) else { return false }
            switch prior {
            case .absent: return true
            case .unavailable: return false
            case .file(let previous):
                return current.changed(from: previous, since: startedAt)
            }
        }
        guard let before, let after, before.target == after.target else { return false }
        // A missing display is unknown in either direction. Never use a keypad label
        // or expression history as evidence that the result appeared or disappeared.
        func calculatorTransition(_ previous: String, _ current: String, _ text: String)
            -> (appeared: Bool, disappeared: Bool)? {
            guard case .native = before.target, DoneCheck.isPlainNumber(text),
                  previous.hasPrefix("App=com.apple.calculator (") || current.hasPrefix("App=com.apple.calculator (")
            else { return nil }
            guard BatchTool.calculatorDisplay(previous) != nil, BatchTool.calculatorDisplay(current) != nil else {
                return (false, false)
            }
            let old = DoneCheck.textMatches(previous, text)
            let new = DoneCheck.textMatches(current, text)
            return (!old && new, old && !new)
        }
        switch condition {
        case .appeared(let text):
            guard let previous = before.screen, let current = after.screen else { return false }
            if let transition = calculatorTransition(previous, current, text) {
                return transition.appeared
            }
            let displayPrefix = "Edit field "
            if case .native = before.target, text.hasPrefix(displayPrefix),
               DoneCheck.isPlainNumber(String(text.dropFirst(displayPrefix.count))),
               let oldDisplay = BatchTool.calculatorDisplay(previous),
               let newDisplay = BatchTool.calculatorDisplay(current) {
                // Both reads contain the unique Calculator display. Other controls can be omitted
                // without weakening a check for a change in that display.
                return !DoneCheck.textMatches(displayPrefix + oldDisplay.input, text)
                    && DoneCheck.textMatches(displayPrefix + newDisplay.input, text)
            }
            return before.canProveAbsence && !DoneCheck.textMatches(previous, text) && DoneCheck.textMatches(current, text)
        case .fieldChanged(let label, let value):
            if case .native = before.target, DoneCheck.normalizedFieldLabel(label) == "edit field",
               let previous = before.screen.flatMap(BatchTool.calculatorDisplay),
               let current = after.screen.flatMap(BatchTool.calculatorDisplay) {
                return current.input == value && previous.input != current.input
            }
            if case .browser = before.target {
                guard let document = before.browserDocument, document == after.browserDocument else { return false }
            } else {
                guard before.canProveAbsence, after.canProveAbsence else { return false }
            }
            guard let prior = before.fieldValue(label), let current = after.fieldValue(label) else { return false }
            return current == value && prior != current
        case .urlChanged(let url):
            guard let previous = before.url, let current = after.url else { return false }
            return previous != current && current == url
        case .disappeared(let text):
            guard after.canProveAbsence, let previous = before.screen, let current = after.screen else { return false }
            if let transition = calculatorTransition(previous, current, text) {
                return transition.disappeared
            }
            return DoneCheck.textMatches(previous, text) && !DoneCheck.textMatches(current, text)
        default:
            return false
        }
    }

    /// Whether a plain presence check (text, field equals, gone, url_contains, file_exists) became true during
    /// the batch: false at the start (provably, on the same target) and true now. Such a match is strong evidence;
    /// one that was already true before step 1 stays weak.
    func confirmsTransition(_ condition: DoneCheck.Condition, after: Observation?) -> Bool {
        switch condition {
        case .text(let text): return meets(.appeared(text), after: after)
        case .field(let label, let value): return meets(.fieldChanged(label: label, equals: value), after: after)
        case .gone(let label): return meets(.disappeared(label), after: after)
        case .control(let label, let state):
            guard let before, let after, before.target == after.target,
                  let previous = before.control(label), let current = after.control(label),
                  previous.representsSameControl(as: current) else { return false }
            return previous.matches(state) == false && current.matches(state) == true
        case .urlContains(let part):
            guard let before, let after, before.target == after.target,
                  let previous = before.url, let current = after.url else { return false }
            return !DoneCheck.contains(previous, part) && DoneCheck.contains(current, part)
        case .fileExists(let path):
            guard let prior = files[path], case .file(let current) = Artifact.sample(path) else { return false }
            switch prior {
            case .absent: return true
            case .unavailable: return false
            case .file(let previous):
                return current.changed(from: previous, since: startedAt)
            }
        default:
            return false
        }
    }

    static func native(app: String, windowID: UInt32?) -> Observation? {
        guard let running = try? AppDiscovery.resolveRunning(app) else { return nil }
        return SnapshotBuilder.$publishesElementNumbers.withValue(false) {
            guard let snapshot = try? SnapshotBuilder.build(
                for: running, recoveryPolicy: .readOnly, observation: .init(includeScreenshot: false), windowID: windowID
            ) else { return nil }
            return native(snapshot: snapshot)
        }
    }

    static func native(snapshot: AppSnapshot) -> Observation? {
        guard snapshot.observation.includeAX, let binding = snapshot.nativeWindow,
              let launch = binding.app.launchedAt ?? snapshot.app.processLaunchDate else { return nil }
        let screen = snapshot.treeLines.filter { LeanOutput.leadingIndex($0) != nil }
        guard !screen.isEmpty else { return nil }
        let complete = DoneCheck.supportsAbsenceCheck(snapshot.treeLines.joined(separator: "\n"))
            && !screen.contains { $0.count >= defaultTextLimit && $0.contains("...") }
        let appHeader = snapshot.app.bundleIdentifier == "com.apple.calculator"
            ? "App=com.apple.calculator (pid \(binding.app.pid))\n" : ""
        return Observation(
            target: .native(pid: binding.app.pid, launch: launch, window: binding.id),
            screen: appHeader + screen.joined(separator: "\n"), canProveAbsence: complete,
            observedFields: snapshot.completionFields,
            controls: snapshot.elements.values.compactMap(\.completionControl)
        )
    }

    static func browser(tabID: Int?, needsText: Bool, needsFields: Bool, deadline: TimeInterval) -> Observation? {
        guard BrowserBridge.isAvailable else { return nil }
        let bridge = BrowserBridge.shared
        return BrowserCallBudget.withDeadline(deadline) {
            guard deadline - ProcessInfo.processInfo.systemUptime > 0.6,
                  let tab = tabID ?? (try? bridge.resolveImplicitTab())?.id else { return nil }
            let page = BrowserPage(bridge: bridge, tab: ["tab_id": tab])
            return page.completionObservation(tabID: tab, needsText: needsText, needsFields: needsFields)
        }
    }
}
