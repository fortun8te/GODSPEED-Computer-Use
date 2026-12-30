import Foundation

/// One bounded observation per pass. Never combine matches from successive windows or passes.
enum QueryGroup {
    static func terms(_ raw: Any?, single: String?) throws -> [String]? {
        guard let raw else { return nil }
        guard single == nil, let values = raw as? [String], (1...8).contains(values.count),
              values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf16.count <= 256 }),
              Set(values.map { $0.lowercased() }).count == values.count else {
            throw ComputerUseError.invalidArguments("Use text or 1 to 8 distinct texts of up to 256 characters.")
        }
        return values
    }

    static func criteria(_ base: TargetedAX.Criteria, terms: [String]?) -> [TargetedAX.Criteria] {
        guard let terms else { return [base] }
        return terms.map { term in
            var filter = base
            filter.text = term
            return filter
        }
    }

    static func hits(_ filters: [TargetedAX.Criteria], role: String?, title: String?,
                     description: String?, value: String?, identifier: String?) -> [Int] {
        filters.enumerated().compactMap { index, filter in
            targetedRecordMatches(filter, role: role, title: title, description: description,
                                  value: value, identifier: identifier) ? index + 1 : nil
        }
    }

    /// A long text area cannot hide a button. Exact needles are bounded to 1000 UTF-16 units
    /// and cannot equal a clipped (1001-character) field. Keep partial flags for every clipped
    /// returned record and for substring searches that could have missed a match in the tail.
    static func incompleteText(role: String?, filter: TargetedAX.Criteria, matched: Bool, fields: [String?]) -> Bool {
        if let wanted = filter.role, !targetedRoleEquals(role, wanted) { return false }
        guard matched || !filter.exact else { return false }
        return fields.contains { ($0?.utf8.count ?? 0) > 1000 && ($0?.count ?? 0) > 1000 }
    }

    static func projected(_ input: [String: Any], compact: Bool) -> [String: Any] {
        guard let rows = input["matches"] as? [[String: Any]] else { return input }
        var result = input
        result["matches"] = rows.map { row in
            var item = PrivateEvidence.queryRow(row)
            if compact {
                item.removeValue(forKey: "actions")
                item.removeValue(forKey: "bounds")
            }
            return item
        }
        if compact {
            result.removeValue(forKey: "visited_nodes")
            result.removeValue(forKey: "max_nodes")
            result.removeValue(forKey: "limit")
        }
        return result
    }

    static func satisfied(_ reply: [String: Any], count: Int?) -> Bool {
        guard let rows = reply["matches"] as? [[String: Any]], !rows.isEmpty else { return false }
        guard let count else { return true }
        return Set(rows.flatMap { $0["hits"] as? [Int] ?? [] }).isSuperset(of: 1...count)
    }

    static func wait(for count: Int?, deadline: TimeInterval, window: UInt32,
                     now: () -> TimeInterval, cancelled: () -> Bool, observe: () throws -> [String: Any],
                     pause: (TimeInterval) -> Void) throws -> [String: Any] {
        while !cancelled(), now() < deadline {
            var reply = try observe()
            guard !cancelled(), now() < deadline else { break }
            guard reply["window_id"] as? Int == Int(window) else { throw ComputerUseError.windowChanged(window) }
            guard reply["truncated"] as? Bool == false else {
                throw ComputerUseError.notSent("Query incomplete. Narrow the filters or increase the read limit.")
            }
            if satisfied(reply, count: count) {
                reply["wait"] = "matched"
                return reply
            }
            pause(max(0, min(0.20, deadline - now())))
        }
        throw ComputerUseError.notSent(cancelled() ? "Query cancelled." : "Query timed out before all requested controls appeared.")
    }

    static func execute(_ options: NativeStepValidation.Query, app: String,
                        service: ComputerUseService) throws -> [String: Any] {
        func read() throws -> [String: Any] {
            if let texts = options.texts {
                return try service.query(app: app, text: nil, role: options.role, exact: options.exact,
                    limit: options.limit, maxNodes: options.maxNodes, windowID: options.windowID, texts: texts)
            }
            return try ReadRouting.query(service: service, app: app, text: options.text, role: options.role,
                exact: options.exact, limit: options.limit, maxNodes: options.maxNodes, windowID: options.windowID)
        }
        guard let ms = options.waitMs, let window = options.windowID else {
            return try projected(read(), compact: options.compact)
        }
        let clock = ProcessInfo.processInfo
        let end = clock.systemUptime + min(Double(ms) / 1000, BrowserCallBudget.activeRemaining ?? .infinity)
        let target = try AppDiscovery.resolveRunning(app)
        guard let launch = target.processLaunchDate else {
            throw ComputerUseError.notSent("Could not pin the query to a running app.")
        }
        let monitor = AXChangeMonitor.shared
        var change: UInt64 = 0
        func validateTarget() throws {
            let current = try AppDiscovery.resolveRunning(app)
            guard current.pid == target.pid, current.processLaunchDate == launch else {
                throw ComputerUseError.windowChanged(window)
            }
        }
        let response = try BrowserCallBudget.withDeadline(end) {
            try wait(for: options.texts?.count, deadline: end, window: window, now: { clock.systemUptime },
                     cancelled: { RequestCancellation.requested }, observe: {
                try validateTarget()
                change = monitor.track(target.pid)
                let result = try read()
                try validateTarget()
                return result
            }, pause: { interval in
                _ = monitor.awaitChange(pid: target.pid, since: change, upTo: interval)
            })
        }
        return projected(response, compact: options.compact)
    }
}
