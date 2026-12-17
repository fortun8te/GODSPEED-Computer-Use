import Foundation

// Shadow mode: a second local ranker sees the same text requests the primary ranker answered, after the
// handoff has finished, and only agreement and latency are written. Nothing here returns a value to the
// handoff path, so a shadow answer can never dispatch, reach a caller or change the primary decision.

/// A second loopback ranker under evaluation. Only `configured` makes one, so every provider in the
/// process has passed the endpoint rules: loopback http with no credentials, query or fragment, a valid
/// port, and a different port from the primary (all loopback names count as one host).
struct ShadowProvider: Equatable {
    let name: String
    let revision: String
    let url: URL

    private init(name: String, revision: String, url: URL) {
        self.name = name
        self.revision = revision
        self.url = url
    }

    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    static func configured(environment: [String: String], primary: URL?) -> ShadowProvider? {
        guard let raw = environment["OPEN_COMPUTER_USE_SHADOW_URL"],
              let name = environment["OPEN_COMPUTER_USE_SHADOW_NAME"],
              let revision = environment["OPEN_COMPUTER_USE_SHADOW_REVISION"],
              ShadowText.matches(name, lowercaseOnly: true, limit: 48),
              ShadowText.matches(revision, lowercaseOnly: false, limit: 64),
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let port = endpointPort(url) else { return nil }
        // Same port on any loopback name may be the same server, so it is refused too.
        if let primary, (primary.port ?? (primary.scheme?.lowercased() == "https" ? 443 : 80)) == port,
           isLoopback(primary) || primary.host?.lowercased() == url.host?.lowercased() { return nil }
        return ShadowProvider(name: name, revision: revision, url: url)
    }

    /// The effective port of an acceptable shadow endpoint, or nil when the URL breaks a rule.
    static func endpointPort(_ url: URL) -> Int? {
        guard url.scheme?.lowercased() == "http", isLoopback(url),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        let port = url.port ?? 80
        return (1...65535).contains(port) ? port : nil
    }

    static func isLoopback(_ url: URL) -> Bool {
        loopbackHosts.contains(url.host?.lowercased() ?? "")
    }
}

/// One primary /choose exchange kept in memory for a later replay. Text only: `ShadowEvaluator.capture`
/// refuses any body that carries `image_base64`. `handoff` groups captures so the per-handoff cap holds.
struct ShadowCapture {
    let body: [String: Any]
    let primaryProbabilities: [String: Double]
    let primaryModel: String?
    let optionIDs: [String]
    let capturedAt: TimeInterval
    var handoff: String = ""
}

/// What the shadow transport saw: a JSON object, a busy helper, or nothing within the timeout.
enum ShadowReply {
    case answer([String: Any])
    case busy
    case none
}

/// The content-free outcome of one replay. `row` is the only thing ever written.
struct ShadowComparison: Equatable {
    let provider: String
    let revision: String
    let primaryModel: String
    let options: Int
    let primaryChoice: String
    let shadowChoice: String
    let agree: Bool
    let latencyMs: Int
    let at: Int

    static let keys: Set<String> = ["provider", "revision", "primary_model", "options", "primary_choice",
                                    "shadow_choice", "agree", "latency_ms", "at"]

    var row: [String: Any] {
        ["provider": provider, "revision": revision, "primary_model": primaryModel, "options": options,
         "primary_choice": primaryChoice, "shadow_choice": shadowChoice, "agree": agree,
         "latency_ms": latencyMs, "at": at]
    }
}

struct ShadowCounters: Equatable {
    var captured = 0
    var dropped = 0
    var replayed = 0
    var expired = 0
}

enum ShadowEvaluation {
    static let minimumProbability = 0.70
    static let minimumLead = 0.35
    /// Absorbs binary rounding so 0.70 and a 0.35 lead pass exactly as the host's thresholds read.
    static let tolerance = 1e-9

    /// The host's rule (ranker.py `decide`): the best entry acts only with >= 0.70 and a lead of >= 0.35
    /// over the runner-up; otherwise, or when "none" is best, the answer is "none".
    static func decide(_ probabilities: [String: Double]) -> String {
        let ranked = probabilities.filter { $0.value.isFinite }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        guard let best = ranked.first, best.key != "none" else { return "none" }
        let lead = best.value - (ranked.count > 1 ? ranked[1].value : 0)
        return best.value >= minimumProbability - tolerance && lead >= minimumLead - tolerance ? best.key : "none"
    }

    /// The usable scores: "none" and every option id present and in 0...1, restricted to those keys.
    static func probabilities(_ object: [String: Any], optionIDs: [String]) -> [String: Double]? {
        guard let raw = object["probs"] as? [String: Any] else { return nil }
        let expected = Set(optionIDs).union(["none"])
        var probs: [String: Double] = [:]
        for key in expected {
            guard let number = raw[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, (0...1).contains(number.doubleValue) else { return nil }
            probs[key] = number.doubleValue
        }
        return probs
    }

    /// Classifies a shadow reply against the primary decision. Returns the shadow label and agreement;
    /// agreement needs the same option id or both "none", and is false for invalid, timeout and busy.
    static func compare(primary: [String: Double], reply: ShadowReply, optionIDs: [String]) -> (choice: String, agree: Bool, primary: String) {
        let primaryKeys = Set(optionIDs).union(["none"])
        let primaryDecision = decide(primary.filter { primaryKeys.contains($0.key) })
        let primaryLabel = primaryDecision == "none" ? "none" : "act"
        switch reply {
        case .busy: return ("busy", false, primaryLabel)
        case .none: return ("timeout", false, primaryLabel)
        case .answer(let object):
            guard let probs = probabilities(object, optionIDs: optionIDs) else { return ("invalid", false, primaryLabel) }
            let shadow = decide(probs)
            return (shadow == "none" ? "none" : "act", shadow == primaryDecision, primaryLabel)
        }
    }

    static func modelLabel(_ model: String?) -> String {
        guard let model, ShadowText.matches(model, lowercaseOnly: false, limit: 48) else { return "unknown" }
        return model
    }
}

enum ShadowText {
    /// `[a-z0-9._-]{1,limit}`, or `[A-Za-z0-9._-]{1,limit}` when uppercase is allowed. ASCII only.
    static func matches(_ text: String, lowercaseOnly: Bool, limit: Int) -> Bool {
        let scalars = text.unicodeScalars
        guard (1...limit).contains(scalars.count) else { return false }
        return scalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "0"..."9", ".", "_", "-": return true
            case "A"..."Z": return !lowercaseOnly
            default: return false
            }
        }
    }
}

/// Holds capture bodies briefly and replays them to the shadow provider after a handoff. Bodies live only
/// in memory, at most 30 s, at most 4 per handoff and 16 overall; overflow is dropped and counted.
final class ShadowEvaluator: @unchecked Sendable {
    static let lifetime: TimeInterval = 30
    static let perHandoffLimit = 4
    static let pendingLimit = 16
    static let replayTimeout: TimeInterval = 3

    private let lock = NSLock()
    private var pending: [ShadowCapture] = []
    private var perHandoff: [String: Int] = [:]
    private var tally = ShadowCounters()

    var counters: ShadowCounters { lock.withLock { tally } }

    /// Keeps a copy of one answered request for replay. Returns nothing: the handoff path learns nothing here.
    func capture(_ capture: ShadowCapture) {
        lock.withLock {
            expire(now: capture.capturedAt)
            let used = perHandoff[capture.handoff] ?? 0
            guard !Self.carriesImage(capture.body), JSONSerialization.isValidJSONObject(capture.body),
                  !capture.optionIDs.isEmpty, used < Self.perHandoffLimit, pending.count < Self.pendingLimit else {
                tally.dropped += 1
                return
            }
            perHandoff[capture.handoff] = used + 1
            pending.append(capture)
            tally.captured += 1
            // Keep handoff counts bounded: forget handoffs that no longer hold anything.
            if perHandoff.count > Self.pendingLimit {
                let live = Set(pending.map(\.handoff))
                perHandoff = perHandoff.filter { live.contains($0.key) }
            }
        }
    }

    /// Call only after the handoff has returned. Takes the pending captures (one handoff's, or all when
    /// `handoff` is nil) out under the lock, drops expired ones, and replays the rest one at a time.
    /// With no provider it only clears. The shadow answer goes nowhere but `log`.
    func flush(provider: ShadowProvider?, handoff: String? = nil,
               send: (URL, [String: Any], TimeInterval) -> ShadowReply,
               now: () -> TimeInterval, wall: () -> Date, log: (ShadowComparison) -> Void) {
        var batch: [ShadowCapture] = lock.withLock {
            expire(now: now())
            let taken = handoff.map { key in pending.filter { $0.handoff == key } } ?? pending
            if let handoff {
                pending.removeAll { $0.handoff == handoff }
                perHandoff[handoff] = nil
            } else {
                pending.removeAll()
                perHandoff.removeAll()
            }
            return taken
        }
        guard let provider, ShadowProvider.endpointPort(provider.url) != nil else { return }
        let endpoint = provider.url.appendingPathComponent("choose")
        while !batch.isEmpty {
            let item = batch.removeFirst()
            let started = now()
            guard started - item.capturedAt < Self.lifetime else {
                lock.withLock { tally.expired += 1 }
                continue
            }
            let reply = send(endpoint, item.body, Self.replayTimeout)
            let elapsed = max(0, now() - started)
            let result = ShadowEvaluation.compare(primary: item.primaryProbabilities, reply: reply, optionIDs: item.optionIDs)
            lock.withLock { tally.replayed += 1 }
            log(ShadowComparison(provider: provider.name, revision: provider.revision,
                                 primaryModel: ShadowEvaluation.modelLabel(item.primaryModel),
                                 options: item.optionIDs.count, primaryChoice: result.primary,
                                 shadowChoice: result.choice, agree: result.agree,
                                 latencyMs: Int((elapsed * 1000).rounded()),
                                 at: Int(wall().timeIntervalSince1970)))
        }
    }

    /// Caller holds the lock.
    private func expire(now: TimeInterval) {
        let before = pending.count
        pending.removeAll { now - $0.capturedAt >= Self.lifetime }
        tally.expired += before - pending.count
    }

    static func carriesImage(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            return object.keys.contains("image_base64") || object.values.contains { carriesImage($0) }
        }
        if let array = value as? [Any] { return array.contains { carriesImage($0) } }
        return false
    }
}

/// The only writer: one sorted-key JSON line per comparison in `<directory>/shadow/<yyyy-MM-dd>.jsonl`.
/// The folder is 0700 and the file 0600; symlinks are refused at both levels and a day stops at 5 MiB.
enum ShadowLog {
    static let maximumBytes = 5 * 1024 * 1024

    static func append(_ row: [String: Any], directory: URL, now: Date) -> Bool {
        guard JSONSerialization.isValidJSONObject(row),
              var line = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return false }
        line.append(0x0A)
        let folder = directory.appendingPathComponent("shadow", isDirectory: true).path
        if mkdir(folder, 0o700) != 0, errno != EEXIST { return false }
        let folderFD = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderFD >= 0 else { return false }
        defer { close(folderFD) }
        guard fchmod(folderFD, 0o700) == 0 else { return false }
        let fd = openat(folderFD, fileName(now), O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              Int(info.st_size) + line.count <= maximumBytes, fchmod(fd, 0o600) == 0 else { return false }
        return line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    static func fileName(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date) + ".jsonl"
    }
}
