import AppKit
import CoreServices
import Darwin
import Foundation

/// Pins a shared-admission request to the exact process lifetime selected by the app agent.
public struct ParallelNativeTarget: Sendable {
    public let pid: pid_t
    private let bundleID: String
    private let launch: Date
    @TaskLocal static var current: ParallelNativeTarget?

    public static func resolve(_ bundleID: String) -> Self? {
        guard let app = AppDiscovery.singleRunningBundle(bundleID, fresh: true), let launch = app.processLaunchDate,
              let identifier = app.bundleIdentifier else { return nil }
        return Self(pid: app.pid, bundleID: identifier, launch: launch)
    }

    public func withScope<T>(_ body: () throws -> T) rethrows -> T {
        try Self.$current.withValue(self, operation: body)
    }

    func validate(_ app: RunningAppDescriptor) throws {
        guard app.pid == pid, app.bundleIdentifier == bundleID, app.processLaunchDate == launch else {
            throw ComputerUseError.notSent("The app process changed while this background batch was queued or running.")
        }
    }
}

public struct RunningAppDescriptor {
    public let name: String
    public let bundleIdentifier: String?
    public let pid: pid_t
    public let runningApplication: NSRunningApplication

    /// Directly launched apps can have a window before Launch Services reports a launch date.
    var processLaunchDate: Date? {
        guard !runningApplication.isTerminated else { return nil }
        if let date = runningApplication.launchDate { return date }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }
}

struct ListedAppDescriptor {
    let name: String
    let bundleIdentifier: String
    let isRunning: Bool
    let isFrontmost: Bool
    let lastUsed: Date?
    let uses: Int?

    var renderedLine: String {
        var markers: [String] = []
        if isFrontmost {
            markers.append("frontmost")
        }
        if isRunning {
            markers.append("running")
        }
        if let lastUsed {
            markers.append("last-used=\(AppDiscovery.usageDateFormatter.string(from: lastUsed))")
        }
        if let uses {
            markers.append("uses=\(uses)")
        }

        return "\(name) — \(bundleIdentifier) [\(markers.joined(separator: ", "))]"
    }
}

struct SpotlightAppRecord {
    let name: String
    let bundleIdentifier: String
    let lastUsed: Date?
    let uses: Int?
}

private struct ResolvedAppInfo {
    let bundleIdentifier: String
    let name: String
}

enum AppDiscovery {
    private static let recentUsageDays = 13
    // No `kMDItemFSName == "*.app"` clause: Spotlight matches that wildcard against every bundle's name, about 120 ms a
    // query against 5 ms without it; the name is checked for `.app` below instead. The date clause leaves out the bundles not
    // used in the window, so they are never read; the cutoff is still checked exactly below.
    private static let listAppsQuery = #"kMDItemContentType == "com.apple.application-bundle" && (kMDItemLastUsedDate >= $time.today(-\#(recentUsageDays)) || kMDItemLastUsedDate_Ranking >= $time.today(-\#(recentUsageDays)))"#
    private static let lastUsedDateRankingAttribute = "kMDItemLastUsedDate_Ranking"
    private static let useCountAttribute = "kMDItemUseCount"
    private static let maxRecentNonRunningApps = 10
    private static let fixtureListBundleIdentifier = "dev.opencodex.opencomputeruse.fixture"
    private static let standardApplicationSearchRoots: [URL] = [
        URL(fileURLWithPath: "/Applications", isDirectory: true),
        URL(fileURLWithPath: "/System/Applications", isDirectory: true),
        URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
    ]

    static let usageDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func listCatalog() -> [ListedAppDescriptor] {
        let running = userFacingRunningApps()
        let frontmostBundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
        let runningByBundle = running.reduce(into: [String: RunningAppDescriptor]()) { result, descriptor in
            guard let bundleIdentifier = listedBundleIdentifier(for: descriptor) else {
                return
            }

            let key = bundleIdentifier.lowercased()
            if result[key] == nil {
                result[key] = descriptor
            }
        }

        var entriesByBundle: [String: ListedAppDescriptor] = [:]

        for record in SpotlightAppIndex.recentApps(cutoffDate: recentUsageCutoff()) {
            let key = record.bundleIdentifier.lowercased()
            let runningDescriptor = runningByBundle[key]
            entriesByBundle[key] = ListedAppDescriptor(
                name: runningDescriptor?.name ?? record.name,
                bundleIdentifier: record.bundleIdentifier,
                isRunning: runningDescriptor != nil,
                isFrontmost: key == frontmostBundleIdentifier,
                lastUsed: record.lastUsed,
                uses: record.uses
            )
        }

        for descriptor in running {
            guard let bundleIdentifier = listedBundleIdentifier(for: descriptor) else {
                continue
            }

            let key = bundleIdentifier.lowercased()
            let existing = entriesByBundle[key]
            entriesByBundle[key] = ListedAppDescriptor(
                name: descriptor.name,
                bundleIdentifier: bundleIdentifier,
                isRunning: true,
                isFrontmost: key == frontmostBundleIdentifier,
                lastUsed: existing?.lastUsed,
                uses: existing?.uses
            )
        }

        let sorted = entriesByBundle.values.sorted(by: compareListedApps)
        let runningEntries = sorted.filter(\.isRunning)
        let recentEntries = sorted.filter { !$0.isRunning }.prefix(maxRecentNonRunningApps)
        return runningEntries + recentEntries
    }

    static func runningApps() -> [RunningAppDescriptor] {
        NSWorkspace.shared.runningApplications
            .filter { !$0.isTerminated }
            .sorted { lhs, rhs in
                if lhs.isActive != rhs.isActive {
                    return lhs.isActive && !rhs.isActive
                }

                return appName(lhs).localizedCaseInsensitiveCompare(appName(rhs)) == .orderedAscending
            }
            .map { app in
                RunningAppDescriptor(
                    name: appName(app),
                    bundleIdentifier: app.bundleIdentifier,
                    pid: resolvedPID(for: app),
                    runningApplication: app
                )
            }
    }

    /// Electron apps that self-update (e.g. Discord) can leave a stale NSRunningApplication
    /// with processIdentifier == -1 while the real window owner runs under a live PID.
    static func resolvedPID(for app: NSRunningApplication) -> pid_t {
        if app.processIdentifier > 0 { return app.processIdentifier }
        let targetName = appName(app)
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return app.processIdentifier
        }
        var fallback: pid_t?
        for w in list {
            guard let owner = w[kCGWindowOwnerName as String] as? String,
                  owner.caseInsensitiveCompare(targetName) == .orderedSame,
                  let pidNum = w[kCGWindowOwnerPID as String] as? NSNumber,
                  pidNum.int32Value > 0,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { continue }
            if (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true {
                return pidNum.int32Value
            }
            if fallback == nil { fallback = pidNum.int32Value }
        }
        // No window to go by: the process that runs this app's executable.
        return fallback ?? app.executableURL.flatMap { livePID(executable: $0.path) } ?? app.processIdentifier
    }

    /// The only live process of an executable. Two or more: nil, never a guess.
    static func livePID(executable path: String, processes: () -> [(pid: pid_t, path: String)] = runningExecutables) -> pid_t? {
        let matches = processes().filter { $0.pid > 0 && $0.path == path }
        return matches.count == 1 ? matches[0].pid : nil
    }

    static func runningExecutables() -> [(pid: pid_t, path: String)] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled)).compactMap { pid in executablePath(of: pid).map { (pid, $0) } }
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }

    static func policyBundleIdentifier(_ query: String) -> String? {
        if let id = (try? resolveRunning(query))?.bundleIdentifier { return id }
        return applicationURL(named: query).flatMap { Bundle(url: $0)?.bundleIdentifier }
    }

    static func resolveRunning(_ query: String, applications: [RunningAppDescriptor]? = nil) throws -> RunningAppDescriptor {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bundleIdentifier = blockedBundleIdentifier(forQuery: query) {
            throw AppSafetyPolicy.permissionDenied(bundleIdentifier: bundleIdentifier)
        }
        if applications == nil, let exact = exactRunningApp(query) {
            try ParallelNativeTarget.current?.validate(exact)
            return exact
        }
        guard let app = resolvedRunningApp(in: applications ?? runningApps(), matching: query) else {
            throw ComputerUseError.appNotFound(query)
        }
        try ParallelNativeTarget.current?.validate(app)
        return app
    }

    /// Only a unique top-ranked display name can bypass the ordered resolver.
    /// Never sort or recover stale PIDs for unrelated apps on this path.
    static func uniqueRegularName<T>(_ apps: [T], matching query: String,
                                     regular: (T) -> Bool, name: (T) -> String) -> T? {
        var match: T?
        for app in apps where regular(app) && name(app).caseInsensitiveCompare(query) == .orderedSame {
            guard match == nil else { return nil }
            match = app
        }
        return match
    }

    private static func exactRunningApp(_ query: String) -> RunningAppDescriptor? {
        if isBundleIdentifierQuery(query) { return singleRunningBundle(query) }
        guard !query.isEmpty, let app = uniqueRegularName(
            NSWorkspace.shared.runningApplications, matching: query,
            regular: { $0.activationPolicy == .regular && !$0.isTerminated }, name: appName
        ), !app.isTerminated, app.processIdentifier > 0,
           !AppSafetyPolicy.isBlocked(bundleIdentifier: app.bundleIdentifier) else { return nil }
        return RunningAppDescriptor(name: appName(app), bundleIdentifier: app.bundleIdentifier,
                                    pid: app.processIdentifier, runningApplication: app)
    }

    static func singleRunningBundle(_ query: String, fresh: Bool = false) -> RunningAppDescriptor? {
        guard isBundleIdentifierQuery(query) else { return nil }
        if !fresh, let recent = RecentApp.find(query) { return recent }
        let exact = NSRunningApplication.runningApplications(withBundleIdentifier: query)
            .filter { !$0.isTerminated && $0.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame }
        guard exact.count == 1, let app = exact.first else { return nil }
        let descriptor = RunningAppDescriptor(name: appName(app), bundleIdentifier: app.bundleIdentifier,
                                              pid: resolvedPID(for: app), runningApplication: app)
        RecentApp.remember(descriptor, for: query)
        return descriptor
    }

    /// One step asks for the same app about eight times. A found app is reused for a quarter of a second
    /// while it runs, so a second copy or a restart is still seen by the next step. Nothing found is never kept.
    enum RecentApp {
        static let lifetime: TimeInterval = 0.25
        private static let lock = NSLock()
        nonisolated(unsafe) private static var last: (query: String, app: RunningAppDescriptor, at: TimeInterval)?

        static func find(_ query: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> RunningAppDescriptor? {
            lock.withLock {
                guard let last, last.query == query, now - last.at < lifetime,
                      !last.app.runningApplication.isTerminated, kill(last.app.pid, 0) == 0 else { return nil }
                return last.app
            }
        }

        static func remember(_ app: RunningAppDescriptor, for query: String,
                             now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            guard app.pid > 0, app.pid == app.runningApplication.processIdentifier else { return }
            lock.withLock { last = (query, app, now) }
        }
    }

    static func resolve(_ query: String) throws -> RunningAppDescriptor {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if let bundleIdentifier = blockedBundleIdentifier(forQuery: normalizedQuery) {
            throw AppSafetyPolicy.permissionDenied(bundleIdentifier: bundleIdentifier)
        }
        if let exact = exactRunningApp(normalizedQuery) { return exact }
        let running = runningApps()

        if let match = resolvedRunningApp(in: running, matching: normalizedQuery) {
            return match
        }

        if StrictBackground.enabled() {
            throw ComputerUseError.backgroundUnsupported("The requested app is not running.")
        }
        // Nothing to launch (not installed, or blocked): say so now. It used to wait the full 5 s first
        // (6.6 s for a mistyped app name, measured 30 Nov 2026).
        guard try launchIfPossible(normalizedQuery) else {
            throw ComputerUseError.appNotFound(normalizedQuery)
        }

        // Same 5 s limit as before, polled every 50 ms instead of every 250 ms.
        for _ in 0..<100 {
            if let launched = resolvedRunningApp(in: runningApps(), matching: normalizedQuery) {
                return launched
            }

            Thread.sleep(forTimeInterval: 0.05)
        }

        throw ComputerUseError.appNotFound(normalizedQuery)
    }

    struct ResolutionCandidate {
        let name: String
        let executableName: String?
        let isRegularApp: Bool
    }

    private static func resolvedRunningApp(in descriptors: [RunningAppDescriptor], matching query: String) -> RunningAppDescriptor? {
        if isBundleIdentifierQuery(query) {
            if let exact = descriptors.first(where: { descriptor in
                descriptor.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame
            }) {
                return exact
            }
            return guessedBundleMatch(in: descriptors, for: query)
        }

        let allowed = descriptors.filter { descriptor in
            !AppSafetyPolicy.isBlocked(bundleIdentifier: descriptor.bundleIdentifier)
        }
        let candidates = allowed.map { descriptor in
            ResolutionCandidate(
                name: descriptor.name,
                executableName: descriptor.runningApplication.executableURL?.deletingPathExtension().lastPathComponent,
                isRegularApp: descriptor.runningApplication.activationPolicy == .regular
            )
        }

        guard let index = bestResolutionIndex(of: candidates, matching: query) else {
            return nil
        }

        return allowed[index]
    }

    /// Models often guess a bundle id (com.spotify.spotify for com.spotify.client). When nothing matches
    /// exactly, accept one unambiguous running regular app: same vendor prefix, or a name equal to one of
    /// the id's components. Never guesses across several candidates.
    static func guessedBundleMatch(in descriptors: [RunningAppDescriptor], for query: String) -> RunningAppDescriptor? {
        let parts = query.lowercased().split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return nil }
        let regular = descriptors.filter { d in
            d.runningApplication.activationPolicy == .regular && !AppSafetyPolicy.isBlocked(bundleIdentifier: d.bundleIdentifier)
        }
        let vendor = parts.prefix(2).joined(separator: ".") + "."
        let sameVendor = regular.filter { ($0.bundleIdentifier?.lowercased().hasPrefix(vendor)) ?? false }
        if sameVendor.count == 1 { return sameVendor[0] }
        let tail = Set(parts.dropFirst())
        let byName = regular.filter { d in
            tail.contains(d.name.lowercased().replacingOccurrences(of: " ", with: ""))
        }
        return byName.count == 1 ? byName[0] : nil
    }

    private static let releaseChannels = ["alpha", "beta", "canary", "dev", "insiders", "nightly", "preview"]

    /// "T3 Code" for a running "T3 Code (Beta)". Only a known channel word counts, and only when one app fits.
    private static func releaseChannelIndex(of candidates: [ResolutionCandidate], matching query: String) -> Int? {
        guard !query.isEmpty else { return nil }
        let matches = candidates.indices.filter { index in
            candidates[index].isRegularApp && releaseChannels.contains {
                candidates[index].name.caseInsensitiveCompare("\(query) (\($0))") == .orderedSame
            }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func bestResolutionIndex(of candidates: [ResolutionCandidate], matching query: String) -> Int? {
        var best: (rank: Int, index: Int)?

        for (index, candidate) in candidates.enumerated() {
            let rank: Int?
            if candidate.isRegularApp, candidate.name.caseInsensitiveCompare(query) == .orderedSame {
                rank = 0
            } else if candidate.isRegularApp, candidate.executableName?.caseInsensitiveCompare(query) == .orderedSame {
                rank = 1
            } else if candidate.name.caseInsensitiveCompare(query) == .orderedSame {
                rank = 2
            } else if candidate.executableName?.caseInsensitiveCompare(query) == .orderedSame {
                rank = 3
            } else {
                rank = nil
            }

            guard let rank else {
                continue
            }

            if let current = best, rank >= current.rank {
                continue
            }

            best = (rank, index)
            if rank == 0 {
                break
            }
        }

        return best?.index ?? releaseChannelIndex(of: candidates, matching: query)
    }

    private static func userFacingRunningApps() -> [RunningAppDescriptor] {
        var seen: Set<String> = []
        var descriptors: [RunningAppDescriptor] = []

        for descriptor in runningApps() {
            guard isUserFacingListApp(descriptor.runningApplication) else {
                continue
            }

            guard let bundleIdentifier = listedBundleIdentifier(for: descriptor) else {
                continue
            }

            let key = bundleIdentifier.lowercased()
            guard seen.insert(key).inserted else {
                continue
            }

            descriptors.append(descriptor)
        }

        return descriptors
    }

    private static func listedBundleIdentifier(for descriptor: RunningAppDescriptor) -> String? {
        if let bundleIdentifier = descriptor.bundleIdentifier, !bundleIdentifier.isEmpty {
            return bundleIdentifier
        }

        guard descriptor.name == FixtureBridge.appName else {
            return nil
        }

        return fixtureListBundleIdentifier
    }

    static func compareListedApps(_ lhs: ListedAppDescriptor, _ rhs: ListedAppDescriptor) -> Bool {
        if lhs.isFrontmost != rhs.isFrontmost {
            return lhs.isFrontmost && !rhs.isFrontmost
        }

        if lhs.isRunning != rhs.isRunning {
            return lhs.isRunning && !rhs.isRunning
        }

        let lhsHasUsage = lhs.lastUsed != nil
        let rhsHasUsage = rhs.lastUsed != nil
        if lhsHasUsage != rhsHasUsage {
            return lhsHasUsage && !rhsHasUsage
        }

        let calendar = Calendar(identifier: .gregorian)
        if let lhsLast = lhs.lastUsed, let rhsLast = rhs.lastUsed {
            let lhsDay = calendar.startOfDay(for: lhsLast)
            let rhsDay = calendar.startOfDay(for: rhsLast)
            if lhsDay != rhsDay {
                return lhsDay > rhsDay
            }
        }

        if let lhsUses = lhs.uses, let rhsUses = rhs.uses, lhsUses != rhsUses {
            return lhsUses > rhsUses
        }

        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    /// True when a launch was started.
    private static func launchIfPossible(_ query: String) throws -> Bool {
        if isBundleIdentifierQuery(query) {
            guard !AppSafetyPolicy.isBlocked(bundleIdentifier: query),
                  let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) else {
                return false
            }
            try openApplication(at: appURL)
            return true
        }

        guard let appURL = applicationURL(named: query),
              !AppSafetyPolicy.isBlocked(bundleIdentifier: Bundle(url: appURL)?.bundleIdentifier) else {
            return false
        }

        try openApplication(at: appURL)
        return true
    }

    private static func applicationURL(named query: String) -> URL? {
        let targetName = stripAppSuffix(from: query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else {
            return nil
        }

        let fileManager = FileManager.default
        let resourceKeys: [URLResourceKey] = [.isApplicationKey, .isDirectoryKey, .nameKey]
        var visitedPaths: Set<String> = []

        for root in standardApplicationSearchRoots where fileManager.fileExists(atPath: root.path) {
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: resourceKeys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            for case let candidateURL as URL in enumerator {
                guard candidateURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame else {
                    continue
                }

                let normalizedPath = candidateURL.standardizedFileURL.path.lowercased()
                guard visitedPaths.insert(normalizedPath).inserted else {
                    continue
                }

                let candidateName = stripAppSuffix(from: candidateURL.lastPathComponent)
                if candidateName.caseInsensitiveCompare(targetName) == .orderedSame {
                    return candidateURL
                }
            }
        }

        return nil
    }

    private static func openApplication(at appURL: URL) throws {
        let configuration = NSWorkspace.OpenConfiguration()
        // Background-only: an app that is not running yet is started behind the user's work,
        // like `open -g`, never in front of it.
        if backgroundOnlyMode() {
            configuration.activates = false
            configuration.addsToRecentItems = false
        }
        let semaphore = DispatchSemaphore(value: 0)
        let errorBox = LaunchErrorBox()

        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
            errorBox.error = error
            semaphore.signal()
        }

        guard waitForSignal(semaphore, until: launchCutoff()) else {
            throw ComputerUseError.timedOut("macOS did not confirm that the app opened in time. Read the app list before opening it again.", delivery: .outcomeUnknown)
        }

        if let launchError = errorBox.error {
            throw launchError
        }
    }

    private static func launchCutoff() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime + min(20, max(0, RequestDeadline.remaining ?? 20))
    }

    /// False when the answer did not come by `cutoff` (system uptime), or the request was cancelled.
    static func waitForSignal(_ semaphore: DispatchSemaphore, until cutoff: TimeInterval) -> Bool {
        while !RequestCancellation.requested {
            let left = cutoff - ProcessInfo.processInfo.systemUptime
            if Thread.isMainThread {
                if semaphore.wait(timeout: .now()) == .success { return true }
                guard left > 0 else { return false }
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            } else {
                if semaphore.wait(timeout: .now() + max(0, min(0.05, left))) == .success { return true }
                guard left > 0 else { return false }
            }
        }
        return false
    }

    private final class LaunchErrorBox: @unchecked Sendable {
        var error: Error?
    }

    static func recentUsageCutoff(referenceDate: Date = Date()) -> Date {
        let calendar = Calendar(identifier: .gregorian)
        let startOfToday = calendar.startOfDay(for: referenceDate)
        return calendar.date(byAdding: .day, value: -recentUsageDays, to: startOfToday) ?? startOfToday
    }

    private static func blockedBundleIdentifier(forQuery query: String) -> String? {
        guard isBundleIdentifierQuery(query), AppSafetyPolicy.isBlocked(bundleIdentifier: query) else {
            return nil
        }

        return query
    }

    private static func isBundleIdentifierQuery(_ query: String) -> Bool {
        query.contains(".")
    }

    private static func isUserFacingListApp(_ app: NSRunningApplication) -> Bool {
        if appName(app) == FixtureBridge.appName {
            return true
        }

        return app.activationPolicy == .regular
    }

    private static func bundleDisplayName(_ bundle: Bundle?) -> String? {
        guard let bundle else {
            return nil
        }

        let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let bundleName = bundle.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String
        return displayName ?? bundleName
    }

    private static func stripAppSuffix(from value: String) -> String {
        value.hasSuffix(".app") ? String(value.dropLast(4)) : value
    }

    static func appName(_ app: NSRunningApplication) -> String {
        app.localizedName
            ?? bundleDisplayName(Bundle(url: app.bundleURL ?? URL(fileURLWithPath: "/")))
            ?? app.bundleURL?.deletingPathExtension().lastPathComponent
            ?? app.executableURL?.lastPathComponent
            ?? "pid-\(app.processIdentifier)"
    }

    enum SpotlightAppIndex {
        /// Running applications are authoritative. A stalled metadata server should only
        /// delay the optional recent-app hints, never tie up every MCP discovery request.
        final class Cache: @unchecked Sendable {
            private let lock = NSLock()
            private var records: [SpotlightAppRecord]?
            private var expiresAt: TimeInterval = 0
            private var refresh: DispatchGroup?

            func recent(cutoff: Date, budget: DispatchTimeInterval = .milliseconds(180),
                        load: @escaping @Sendable () -> [SpotlightAppRecord]?) -> [SpotlightAppRecord] {
                let deadline = DispatchTime.now() + budget
                let pending: DispatchGroup? = lock.withLock {
                    if ProcessInfo.processInfo.systemUptime < expiresAt { return nil }
                    if let refresh { return records == nil ? refresh : nil }
                    let flight = DispatchGroup()
                    flight.enter()
                    refresh = flight
                    DispatchQueue.global(qos: .utility).async { [self] in
                        let result = autoreleasepool(invoking: load)
                        lock.withLock {
                            if let result { records = result }
                            expiresAt = ProcessInfo.processInfo.systemUptime + (result == nil ? 5 : 60)
                            refresh = nil
                        }
                        flight.leave()
                    }
                    return records == nil ? flight : nil
                }
                _ = pending?.wait(timeout: deadline)
                let snapshot = lock.withLock { records ?? [] }
                return snapshot.filter { ($0.lastUsed ?? .distantPast) >= cutoff }
            }
        }

        private static let cache = Cache()

        static func recentApps(cutoffDate: Date) -> [SpotlightAppRecord] {
            cache.recent(cutoff: cutoffDate) { queryRecentApps(cutoffDate: cutoffDate) }
        }

        static func queryRecentApps(cutoffDate: Date) -> [SpotlightAppRecord]? {
            let sortingAttributes = [
                lastUsedDateRankingAttribute as CFString,
                useCountAttribute as CFString,
            ] as CFArray
            // Fetched with the results: read one by one through MDItemCopyAttribute they cost about 1 ms per item.
            // kMDItemPath is not one the query returns, so it is read from the item, once the cheap checks pass.
            let valueListAttributes = [
                kMDItemCFBundleIdentifier,
                kMDItemFSName,
                kMDItemDisplayName,
                kMDItemLastUsedDate,
                lastUsedDateRankingAttribute as CFString,
                useCountAttribute as CFString,
            ] as CFArray

            guard let query = MDQueryCreate(
                kCFAllocatorDefault,
                listAppsQuery as CFString,
                valueListAttributes,
                sortingAttributes
            ) else {
                return nil
            }

            MDQuerySetSearchScope(query, standardSearchScopes() as CFArray, 0)
            MDQuerySetSortOptionFlagsForAttribute(query, lastUsedDateRankingAttribute as CFString, kMDQueryReverseSortOrderFlag.rawValue)
            MDQuerySetSortOptionFlagsForAttribute(query, useCountAttribute as CFString, kMDQueryReverseSortOrderFlag.rawValue)

            guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else {
                return nil
            }

            var seen: Set<String> = []
            var records: [SpotlightAppRecord] = []

            for index in 0..<MDQueryGetResultCount(query) {
                guard
                    let bundleIdentifier: String = value(kMDItemCFBundleIdentifier, query: query, index: index),
                    !bundleIdentifier.isEmpty,
                    (value(kMDItemFSName, query: query, index: index) as String?)?.hasSuffix(".app") == true
                else {
                    continue
                }

                let key = bundleIdentifier.lowercased()
                guard seen.insert(key).inserted else {
                    continue
                }

                let lastUsed: Date? = value(lastUsedDateRankingAttribute as CFString, query: query, index: index)
                    ?? value(kMDItemLastUsedDate, query: query, index: index)
                guard let lastUsed, lastUsed >= cutoffDate else {
                    continue
                }

                guard
                    let rawResult = MDQueryGetResultAtIndex(query, index),
                    let path = MDItemCopyAttribute(unsafeBitCast(rawResult, to: MDItem.self), kMDItemPath) as? String
                else {
                    continue
                }

                let appURL = URL(fileURLWithPath: path)
                let bundle = Bundle(url: appURL)
                if bundle?.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool == true {
                    continue
                }
                if bundle?.object(forInfoDictionaryKey: "LSUIElement") as? Bool == true {
                    continue
                }

                let uses = (value(useCountAttribute as CFString, query: query, index: index) as NSNumber?)?.intValue
                let displayName = bundleDisplayName(bundle)
                    ?? (value(kMDItemDisplayName, query: query, index: index) as String?).map(stripAppSuffix(from:))
                    ?? stripAppSuffix(from: appURL.lastPathComponent)

                records.append(
                    SpotlightAppRecord(
                        name: displayName,
                        bundleIdentifier: bundleIdentifier,
                        lastUsed: lastUsed,
                        uses: uses
                    )
                )
            }

            return records
        }

        private static func standardSearchScopes() -> [CFString] {
            var scopes: [String] = [
                "/Applications",
                "/System/Applications",
                "/System/Library/CoreServices",
            ]

            let homeApplications = NSString(string: "~/Applications").expandingTildeInPath
            if FileManager.default.fileExists(atPath: homeApplications) {
                scopes.append(homeApplications)
            }

            return scopes as [CFString]
        }

        private static func value<T>(_ name: CFString, query: MDQuery, index: CFIndex) -> T? {
            MDQueryGetAttributeValueOfResultAtIndex(query, name, index)
                .map { Unmanaged<CFTypeRef>.fromOpaque($0).takeUnretainedValue() } as? T
        }
    }
}

enum AppSafetyPolicy {
    /// Lowercase: macOS matches bundle identifiers without case, so this list must too.
    private static let blockedBundleIdentifiers: Set<String> = [
        "com.1password.1password",
        "com.1password.safari",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
        "com.lastpass.lastpass",
        "com.nordsec.nordpass",
        "me.proton.pass.electron",
        "me.proton.pass.catalyst",
    ]

    static func isBlocked(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else {
            return false
        }

        return blockedBundleIdentifiers.contains(bundleIdentifier.lowercased())
    }

    static func permissionDenied(bundleIdentifier: String) -> ComputerUseError {
        .permissionDenied("Computer Use is not allowed to use the app '\(bundleIdentifier)' for safety reasons.")
    }
}
