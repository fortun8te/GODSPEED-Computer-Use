import Foundation

/// Finds a label in the window an agent pinned with `window_id`.
///
/// The pinned observation is often older than the click before it: a batch that opens another view and then
/// clicks a control in it searched the old view and failed with "no element labelled …" while that control was
/// on screen. A miss now reads the same window again before it is reported. It never moves to another window.
enum PinnedLabelSearch {
    /// A second look only while the first showed the view still changing.
    static let settlePause: TimeInterval = 0.25

    /// `reread` returns nil when the same window cannot be read safely; the first answer then stands.
    static func run<State, Hit>(
        observed: State,
        find: (State) throws -> Hit?,
        reread: () throws -> State?,
        changed: (State, State) -> Bool,
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws -> (hit: Hit?, state: State) {
        var state = observed
        var missed: Error?
        do {
            if let hit = try find(state) { return (hit, state) }
        } catch ComputerUseError.ambiguousTarget(let message) {
            // Two matches in an old view may be one in the current view.
            missed = ComputerUseError.ambiguousTarget(message)
        }
        for look in 0..<2 {
            if look > 0 { pause(settlePause) }
            guard let fresh = try reread() else { break }
            if let hit = try find(fresh) { return (hit, fresh) }
            missed = nil
            let moved = changed(state, fresh)
            state = fresh
            guard moved else { break }
        }
        if let missed { throw missed }
        return (nil, state)
    }
}
