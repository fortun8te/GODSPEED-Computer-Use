import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QuartzCore

/// A glass edge only on the window being driven. It inherits the target's stacking order,
/// never takes input and has no animated geometry. The arrow remains a separate small view.
enum AgentWindowGlow {
    /// True while a glow-worthy tool call is running on this task.
    @TaskLocal static var acting = false

    static let glowTools: Set<String> = SmartSteps.actionTools.union(["gesture", "scroll_into_view"])

    static func isEnabled() -> Bool {
        if VisualCursorSupport.shortLivedProcess { return false }
        return enabled(in: GodspeedSettings.environment)
    }

    static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment["OPEN_COMPUTER_USE_APP_GLOW"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "1"
        return !["0", "false", "no", "off"].contains(raw)
    }

    /// Runs one tool call. Action tools keep their window's glow lit while they run.
    static func around<T>(tool: String, _ body: () throws -> T) rethrows -> T {
        guard glowTools.contains(tool), !acting else { return try body() }
        let client = ClientScope.current
        guard isEnabled() else {
            if !VisualCursorSupport.shortLivedProcess {
                post { AgentWindowGlowCenter.shared.dismiss(client: client) }
            }
            return try body()
        }
        post { AgentWindowGlowCenter.shared.hold(client: client) }
        defer { post { AgentWindowGlowCenter.shared.release(client: client) } }
        return try $acting.withValue(true) { try body() }
    }

    /// Called with each snapshot an action runs against; lights (or keeps lit) that window.
    static func noteActionSnapshot(_ snapshot: AppSnapshot) {
        guard acting, snapshot.mode != .fixture, !snapshot.isMinimized,
              let windowID = snapshot.targetWindowID, let bounds = snapshot.windowBounds,
              CursorRestingAnchor.isUsable(bounds) else { return }
        let target = AgentGlowTarget(
            windowID: windowID, layer: snapshot.targetWindowLayer ?? 0, bounds: bounds,
            element: snapshot.windowElement.map(CursorFrameSource.init), reducedMotion: VisualCursorSupport.settings.reducedMotion,
            ownerPID: snapshot.app.pid
        )
        let client = ClientScope.current
        post { AgentWindowGlowCenter.shared.touch(client: client, target: target) }
    }

    private static func post(_ body: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
    }
}

struct AgentGlowTarget: Sendable {
    let windowID: CGWindowID
    let layer: Int
    /// Window frame in screen-state (top-left origin) coordinates.
    let bounds: CGRect
    let element: CursorFrameSource?
    var reducedMotion = false
    var ownerPID: pid_t?
}

/// One panel per real window, even while several clients and a drag share it. The action
/// owns its rim across readback. A gesture without a snapshot can borrow that same rim.
@MainActor
final class AgentWindowGlowCenter {
    static let shared = AgentWindowGlowCenter()

    private var glows: [CGWindowID: AgentWindowGlowStage] = [:]
    private var clientWindow: [String: CGWindowID] = [:]
    private var gestureWindow: [String: CGWindowID] = [:]
    private var holds: [String: Int] = [:]

    func hold(client: String) {
        holds[client, default: 0] += 1
        // The next command may resolve to another window. Do not light the previous
        // target while lookup is still pending. touch() acquires the correct one.
    }

    func release(client: String) {
        let remaining = (holds[client] ?? 1) - 1
        holds[client] = remaining > 0 ? remaining : nil
        if let id = clientWindow[client] { glows[id]?.setHeld(isHeld(id)) }
    }

    func touch(client: String, target: AgentGlowTarget) {
        let old = clientWindow.updateValue(target.windowID, forKey: client)
        if let previous = gestureWindow[client], previous != target.windowID { endGesture(client: client) }
        if let old, old != target.windowID { releaseWindow(old) }
        light(target)
    }

    func beginGesture(client: String, target: AgentGlowTarget) {
        let id = target.windowID
        // A fast batch can already be in the next window. Never resurrect a stale
        // target while the presentation queue finishes playing an older gesture.
        if let current = clientWindow[client], current != id { return }
        guard gestureWindow[client] != id else { return }
        if let old = gestureWindow.updateValue(id, forKey: client) { releaseWindow(old) }
        if let active = glows[id] {
            active.setHeld(true)
        } else {
            light(target)
        }
    }

    func endGesture(client: String) {
        if let id = gestureWindow.removeValue(forKey: client) { releaseWindow(id) }
    }

    func dismiss(client: String) {
        endGesture(client: client)
        if let id = clientWindow.removeValue(forKey: client) { releaseWindow(id) }
    }

    private func light(_ target: AgentGlowTarget) {
        let id = target.windowID
        let stage = glows[id] ?? AgentWindowGlowStage(target: target) { [weak self] id in self?.finished(id) }
        glows[id] = stage
        stage.light(target: target, held: isHeld(id))
    }

    private func isHeld(_ id: CGWindowID) -> Bool {
        gestureWindow.values.contains(id) || clientWindow.contains { window in
            window.value == id && (holds[window.key] ?? 0) > 0
        }
    }

    private func releaseWindow(_ id: CGWindowID) {
        if clientWindow.values.contains(id) || gestureWindow.values.contains(id) {
            glows[id]?.setHeld(isHeld(id))
        } else {
            finished(id)
        }
    }

    private func finished(_ id: CGWindowID) {
        glows.removeValue(forKey: id)?.teardown()
        clientWindow = clientWindow.filter { $0.value != id }
        gestureWindow = gestureWindow.filter { $0.value != id }
    }

    func gesturePanel(client: String) -> NSWindow? {
        gestureWindow[client].flatMap { glows[$0]?.visiblePanel }
    }

    var visibleWindowNumbersForTesting: [Int] { glows.values.compactMap(\.panelWindowNumber) }
}

/// A window-server lookup can briefly omit a live window during a resize or Space transition.
struct AgentGlowVisibility {
    enum Sample: Equatable { case visible, hidden, indeterminate, gone }
    private(set) var missing = false

    mutating func poll(_ onScreen: Bool?) -> Sample {
        if let onScreen {
            missing = false
            return onScreen ? .visible : .hidden
        }
        if missing { return .gone }
        missing = true
        return .indeterminate
    }

    mutating func reset() { missing = false }
}

@MainActor
final class AgentWindowGlowStage {
    nonisolated static let margin: CGFloat = 28
    nonisolated static let rimOffset: CGFloat = 1.45
    /// Agents pause about a second between actions. A shorter linger rebuilt the rim for each one, which flashed.
    static let linger: TimeInterval = 1.8
    static let fadeIn: CFTimeInterval = 0.12
    static let fadeOut: CFTimeInterval = 0.4
    /// A held glow with no new action for this long is let go (a stuck tool call must not glow forever).
    static let maxHoldWithoutAction: TimeInterval = 45

    private var target: AgentGlowTarget
    private let readWindowInfo: @MainActor (CGWindowID) -> [String: Any]?
    private let systemReader: Bool
    private var readingVisibility = false
    private var visibilityGeneration: UInt64 = 0
    private static let visibilityQueue = DispatchQueue(label: "godspeed.window-presence", qos: .userInitiated)
    private let onFinished: (CGWindowID) -> Void
    private var panel: AgentGlowPanel?
    private var view: AgentGlowView?
    private var held = false
    private var lit = false
    private var fadingOut = false
    private var visibility = AgentGlowVisibility()
    private var lingerTimer: Timer?
    private var watchTimer: Timer?
    private var tick = 0
    private var lastAction = Date()
    private var frame: CGRect
    private var windowWatch: GlowWindowWatch?
    private var retired = false
    private var spaceObserver: NSObjectProtocol?
    private let frameOwner: String
    private var fadeGeneration: UInt64 = 0
    private var appearance: CursorAppearance { .current(reducedMotion: target.reducedMotion) }
    private var appearanceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    init(target: AgentGlowTarget,
         readWindowInfo: (@MainActor (CGWindowID) -> [String: Any]?)? = nil,
         onFinished: @escaping (CGWindowID) -> Void) {
        self.target = target
        systemReader = readWindowInfo == nil
        self.readWindowInfo = readWindowInfo ?? AgentWindowGlowStage.windowInfo
        self.onFinished = onFinished
        self.frame = target.bounds
        self.frameOwner = "glow-\(target.windowID)"
    }

    var visiblePanel: NSWindow? { panel?.isVisible == true ? panel : nil }
    var panelWindowNumber: Int? { visiblePanel?.windowNumber }

    func light(target: AgentGlowTarget, held: Bool) {
        let needsPresentation = !lit || fadingOut || self.target.layer != target.layer
        guard !retired else { return }
        if let source = target.element, windowWatch?.source != source {
            windowWatch?.cancel()
            let watchedID = target.windowID
            windowWatch = GlowWindowWatch(
                source: source,
                windowID: watchedID,
                onDestroyed: { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, !self.retired, self.windowWatch?.source == source else { return }
                        self.targetGone()
                    }
                },
                onFrameChanged: { [weak self] liveFrame in
                    DispatchQueue.main.async {
                        guard let self, !self.retired, self.windowWatch?.source == source else { return }
                        self.updateFrame(liveFrame)
                        SoftwareCursorOverlay.windowMoved(watchedID)
                    }
                },
                onMiniaturized: { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, !self.retired, self.windowWatch?.source == source else { return }
                        if self.lit { self.hideNow() }
                    }
                },
                onDeminiaturized: { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, !self.retired, self.windowWatch?.source == source else { return }
                        self.checkVisibility(reorder: true)
                    }
                }
            )
        }
        let changesMotion = self.target.reducedMotion != target.reducedMotion
        self.target = target
        if changesMotion { view?.applyMotion(appearance.reducedMotion) }
        self.held = held
        lastAction = Date()
        CursorWindowFrameTracker.register(windowID: target.windowID, element: target.element?.element, owner: frameOwner)
        updateFrame(CursorWindowFrameTracker.liveFrame(for: target.windowID) ?? target.bounds)
        lingerTimer?.invalidate(); lingerTimer = nil
        startWatch()
        if !held { scheduleLinger() }

        // The watcher already checks visibility and stack order for an active
        // rim. Actions only need a fresh probe when presenting it again.
        guard needsPresentation else {
            view?.illuminate()
            return
        }
        visibilityGeneration &+= 1
        guard let info = readWindowInfo(target.windowID),
              let onScreen = info[kCGWindowIsOnscreen as String] as? Bool else {
            // Periodic visibility checks will confirm departure. Keep the existing rim
            // during a single unanswered read so a rapid batch cannot flash it.
            resumeInterruptedFade()
            return
        }
        guard stillOwnsWindow(WindowStatus(info)) else { targetGone(); return }
        visibility.reset()
        guard onScreen else {
            if lit { hideNow() }
            return
        }
        present(layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? target.layer)
        if lit { view?.illuminate() }
    }

    /// A new action can arrive while the old fade's completion is already queued.
    /// Invalidate that completion before replacing the animation, even on a missed read.
    private func resumeInterruptedFade() {
        guard lit, fadingOut, !retired else { return }
        fadeGeneration &+= 1
        fadingOut = false
        view?.fade(to: 1, duration: appearance.reducedMotion ? 0 : Self.fadeIn, completion: nil)
    }

    func setHeld(_ value: Bool) {
        guard !retired else { return }
        let startedHolding = value && !held
        held = value
        if value {
            lastAction = Date()
            lingerTimer?.invalidate()
            lingerTimer = nil
            resumeInterruptedFade()
            if startedHolding, lit { view?.illuminate() }
        } else if lingerTimer == nil, !fadingOut { scheduleLinger() }
    }

    func teardown() {
        guard !retired else { return }
        retired = true
        fadeGeneration &+= 1
        windowWatch?.cancel()
        windowWatch = nil
        lingerTimer?.invalidate(); lingerTimer = nil
        stopWatch()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        if let appearanceObserver { NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        appearanceObserver = nil
        screenObserver = nil
        CursorWindowFrameTracker.forget(windowID: target.windowID, owner: frameOwner)
        AgentWindowCornerRadius.forget(windowID: target.windowID)
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        view = nil
    }

    // MARK: Presentation

    private func present(layer: Int) {
        let panel = self.panel ?? makePanel()
        panel.level = NSWindow.Level(rawValue: layer)
        guard place(panel) else {
            if lit { hideNow() }
            return
        }
        panel.order(.above, relativeTo: Int(target.windowID))
        lit = true
        fadingOut = false
        fadeGeneration &+= 1
        view?.fade(to: 1, duration: appearance.reducedMotion ? 0 : Self.fadeIn, completion: nil)
        startWatch()
    }

    private func makePanel() -> AgentGlowPanel {
        let panel = AgentGlowPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.sharingType = .none
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.title = "Godspeed glow"
        let view = AgentGlowView(frame: .zero)
        panel.contentView = view
        self.panel = panel
        self.view = view
        if spaceObserver == nil {
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkVisibility(reorder: true) }
            }
        }
        appearanceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshAppearance() } }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshAppearance() } }
        return panel
    }

    private func refreshAppearance() {
        guard !retired, let panel else { return }
        AgentWindowCornerRadius.forget(windowID: target.windowID)
        if !place(panel), lit { hideNow() }
    }

    /// Sizes the panel to the window frame plus the glow margin, on whichever display the window is.
    private func place(_ panel: AgentGlowPanel) -> Bool {
        guard let appKit = CursorWindowActivityGeometry.appKitFrame(
            for: frame, mappings: currentVisualCursorScreenMappings()
        ) else { return false }
        let outer = appKit.insetBy(dx: -Self.margin, dy: -Self.margin)
        if panel.frame != outer { panel.setFrame(outer, display: false) }
        let screens = NSScreen.screens
        let edges = CursorWindowActivityGeometry.exposedEdges(of: appKit, on: screens.map(\.frame))
        let radius = edges.fullScreen ? 0 : AgentWindowCornerRadius.radius(for: target.windowID)
        view?.configure(windowSize: frame.size, radius: radius, scale: panel.backingScaleFactor,
                        edges: edges, appearance: appearance)
        return true
    }

    private func scheduleLinger() {
        lingerTimer?.invalidate()
        let timer = Timer(timeInterval: Self.linger, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fadeOut() }
        }
        RunLoop.main.add(timer, forMode: .common)
        lingerTimer = timer
    }

    func fadeOut() {
        lingerTimer?.invalidate()
        lingerTimer = nil
        guard !held else { return }
        guard lit, let view else { finish(); return }
        if appearance.reducedMotion { finish(); return }
        fadingOut = true
        fadeGeneration &+= 1
        let generation = fadeGeneration
        view.fade(to: 0, duration: Self.fadeOut) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.retired, self.fadeGeneration == generation, self.fadingOut else { return }
                self.finish()
            }
        }
    }

    /// Hidden at once (no fade): the window left this Space, was minimised or hidden.
    private func hideNow() {
        if fadingOut && !held && lingerTimer == nil { targetGone(); return }
        visibilityGeneration &+= 1
        fadeGeneration &+= 1
        lit = false
        fadingOut = false
        panel?.orderOut(nil)
        view?.fade(to: 0, duration: 0, completion: nil)
        SoftwareCursorOverlay.windowDeparted(target.windowID, owner: target.ownerPID)
    }

    private func targetGone() {
        held = false
        finish()
        SoftwareCursorOverlay.windowDeparted(target.windowID, owner: target.ownerPID)
    }

    private func finish() {
        guard !retired else { return }
        lit = false
        fadingOut = false
        onFinished(target.windowID)
    }

    // MARK: Following the window (only while lit)

    private func startWatch() {
        guard watchTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchTimer = timer
    }

    private func stopWatch() {
        watchTimer?.invalidate()
        watchTimer = nil
    }

    private func follow() {
        tick += 1
        if held, Date().timeIntervalSince(lastAction) > Self.maxHoldWithoutAction { held = false; scheduleLinger() }
        // A notification can be missing when an app closes a window but retains its
        // accessibility element. One outstanding read per window, off the animation thread.
        if systemReader {
            requestVisibility(inspectStack: tick.isMultiple(of: 6))
        } else {
            checkVisibility(reorder: false, inspectStack: tick.isMultiple(of: 6))
        }
        guard !retired, let live = CursorWindowFrameTracker.liveFrame(for: target.windowID) else { return }
        updateFrame(live)
    }

    private func updateFrame(_ live: CGRect) {
        guard CursorRestingAnchor.isUsable(live), frame != live else { return }
        frame = live
        if lit, let panel, !place(panel) { hideNow() }
    }

    private struct WindowStatus: Sendable {
        let onScreen: Bool?
        let owner: pid_t?
        let layer: Int?
        nonisolated init(_ info: [String: Any]?) {
            onScreen = info?[kCGWindowIsOnscreen as String] as? Bool
            owner = (info?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            layer = (info?[kCGWindowLayer as String] as? NSNumber)?.intValue
        }
    }

    private func requestVisibility(inspectStack: Bool) {
        guard !retired, !readingVisibility else { return }
        readingVisibility = true
        let id = target.windowID
        let generation = visibilityGeneration
        let panelID = inspectStack && lit ? panel?.windowNumber : nil
        Self.visibilityQueue.async { [weak self] in
            let sample = WindowStatus(Self.windowInfo(id))
            let reorder = sample.onScreen == true && panelID.map { !Self.isStablyAbove($0, id) } == true
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingVisibility = false
                guard !self.retired, generation == self.visibilityGeneration else { return }
                self.applyVisibility(sample, reorder: reorder)
            }
        }
    }

    private func stillOwnsWindow(_ sample: WindowStatus) -> Bool {
        guard let expected = target.ownerPID, let actual = sample.owner else { return true }
        return actual == expected
    }

    private func checkVisibility(reorder: Bool, inspectStack: Bool = false) {
        guard !retired else { return }
        visibilityGeneration &+= 1
        let sample = WindowStatus(readWindowInfo(target.windowID))
        let needsOrder = reorder || (inspectStack && panelWindowNumber.map { !Self.isStablyAbove($0, target.windowID) } == true)
        applyVisibility(sample, reorder: needsOrder)
    }

    private func applyVisibility(_ sample: WindowStatus, reorder: Bool) {
        guard stillOwnsWindow(sample) else { targetGone(); return }
        switch visibility.poll(sample.onScreen) {
        case .indeterminate: return
        case .gone:
            targetGone()
            return
        case .hidden:
            if !held && lingerTimer == nil { targetGone(); return }
            if lit { hideNow() }
            return
        case .visible: break
        }
        guard !fadingOut else { return }
        if !lit {
            if let live = CursorWindowFrameTracker.liveFrame(for: target.windowID) { updateFrame(live) }
            // Back on this Space (or restored) while the agent is still working here.
            if held || lingerTimer != nil { present(layer: sample.layer ?? target.layer) }
            return
        }
        guard let panel else { return }
        if let layer = sample.layer, panel.level.rawValue != layer {
            panel.level = NSWindow.Level(rawValue: layer)
            panel.order(.above, relativeTo: Int(target.windowID))
        } else if reorder {
            panel.order(.above, relativeTo: Int(target.windowID))
        }
    }

    nonisolated private static func windowInfo(_ id: CGWindowID) -> [String: Any]? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
    }

    nonisolated static func isStablyAbove(_ panelNumber: Int, _ id: CGWindowID) -> Bool {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], id) as? [[String: Any]] else { return true }
        return isStableStack(panelNumber: panelNumber, above: above, overlayPID: ProcessInfo.processInfo.processIdentifier)
    }

    /// The cursor and rim share this process. Leave their ordering
    /// alone when they sit between the rim and its target. A different app's
    /// window must still cover the rim if it covers the target.
    nonisolated static func isStableStack(panelNumber: Int, above: [[String: Any]], overlayPID: pid_t) -> Bool {
        for window in above.reversed() {
            if (window[kCGWindowNumber as String] as? NSNumber)?.intValue == panelNumber { return true }
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == overlayPID else { return false }
        }
        return false
    }
}

/// Register and remove window notifications on the AX thread so a slow target
/// cannot stall panel animation. Subscribes to destroy, move, resize, and
/// miniaturize/deminiaturize so the glow and cursor tracker respond immediately
/// instead of waiting for the next polling tick.
private final class GlowWindowWatch: @unchecked Sendable {
    let source: CursorFrameSource
    private var subscription: AXChangeMonitor.Subscription? // accessed only on the AX thread

    init(
        source: CursorFrameSource,
        windowID: CGWindowID,
        onDestroyed: @escaping @Sendable () -> Void,
        onFrameChanged: @escaping @Sendable (CGRect) -> Void,
        onMiniaturized: @escaping @Sendable () -> Void,
        onDeminiaturized: @escaping @Sendable () -> Void
    ) {
        self.source = source
        AXRunLoopThread.shared.perform { [self] in
            var pid: pid_t = 0
            guard AXUIElementGetPid(source.element, &pid) == .success else { return }
            let names = [
                kAXUIElementDestroyedNotification,
                kAXMovedNotification,
                kAXResizedNotification,
                kAXWindowMiniaturizedNotification,
                kAXWindowDeminiaturizedNotification
            ]
            subscription = AXObserverSource().subscribe(pid: pid, element: source.element, names: names) { notification in
                switch notification {
                case kAXUIElementDestroyedNotification:
                    onDestroyed()
                case kAXMovedNotification, kAXResizedNotification:
                    if let liveFrame = CursorWindowFrameTracker.readAccessibilityFrame(source.element) {
                        CursorWindowFrameTracker.recordLiveFrame(liveFrame, for: windowID)
                        onFrameChanged(liveFrame)
                    }
                case kAXWindowMiniaturizedNotification:
                    onMiniaturized()
                case kAXWindowDeminiaturizedNotification:
                    onDeminiaturized()
                default:
                    break
                }
            }
        }
    }

    func cancel() {
        AXRunLoopThread.shared.perform { [self] in
            subscription?.cancel()
            subscription = nil
        }
    }
}

private final class AgentGlowPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// Under XCTest the overlay works as usual but is never seen (see OverlayTestVisibility).
    private var requestedAlpha: CGFloat = 1
    override var alphaValue: CGFloat {
        get { OverlayTestVisibility.hidden ? requestedAlpha : super.alphaValue }
        set {
            requestedAlpha = newValue
            super.alphaValue = OverlayTestVisibility.hidden ? 0 : newValue
        }
    }
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        if OverlayTestVisibility.hidden { super.alphaValue = 0 }
    }
}

/// A quiet glass rim with a short specular pass. The nine-part base retains its
/// optical profile as the window resizes. The pass runs in the compositor.
final class AgentGlowView: NSView {
    private static let passKey = "specularPass"
    private static let passDuration: CFTimeInterval = 1.15
    private let container = CALayer()
    private let rim = CALayer()
    private let specular = CAGradientLayer()
    private let specularEdge = CAShapeLayer()
    private var imageKey: (radius: CGFloat, scale: CGFloat, solid: Bool)?
    private var reducedMotion = false
    private var solid = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let root = CALayer()
        layer = root
        container.opacity = 0
        root.addSublayer(container)
        container.addSublayer(rim)
        rim.addSublayer(specular)
        specular.type = .radial
        specular.colors = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.96),
            CGColor(red: 0.72, green: 0.90, blue: 1, alpha: 0.58),
            CGColor(red: 0.81, green: 0.73, blue: 1, alpha: 0.18),
            CGColor(red: 0.81, green: 0.73, blue: 1, alpha: 0)
        ]
        specular.locations = [0, 0.25, 0.60, 1]
        specular.opacity = 0
        specular.mask = specularEdge
        specularEdge.fillColor = nil
        specularEdge.strokeColor = CGColor(gray: 1, alpha: 1)
        specularEdge.lineWidth = 1.15
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyMotion(_ reduced: Bool) {
        reducedMotion = reduced
        if reduced { specular.removeAnimation(forKey: Self.passKey) }
    }

    func configure(windowSize: CGSize, radius: CGFloat, scale: CGFloat,
                   edges: CursorWindowActivityGeometry.Edges = .init(), appearance: CursorAppearance = .init()) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        applyMotion(appearance.reducedMotion)
        // Keep the OS accessibility treatment opaque.
        solid = appearance.solid
        if solid { specular.removeAnimation(forKey: Self.passKey) }
        let strength: Float = solid ? 1 : 0.57
        if rim.opacity != strength {
            rim.opacity = strength
        }
        let m = AgentWindowGlowStage.margin
        let bounds = CGRect(x: 0, y: 0, width: windowSize.width + 2 * m, height: windowSize.height + 2 * m)
        container.frame = bounds
        rim.frame = edges.inset(bounds, by: AgentWindowGlowStage.rimOffset + 1)
        let fitted = min(radius, max(0, (min(windowSize.width, windowSize.height) - 2) / 2))
        let contour = rim.bounds.insetBy(dx: m - AgentWindowGlowStage.rimOffset,
                                        dy: m - AgentWindowGlowStage.rimOffset)
        let corner = min(fitted + AgentWindowGlowStage.rimOffset, min(contour.width, contour.height) / 2)
        if !contour.isEmpty, (specular.frame != rim.bounds || specularEdge.contentsScale != scale
            || imageKey?.radius != fitted) {
            specular.frame = rim.bounds
            specularEdge.frame = specular.bounds
            specularEdge.contentsScale = scale
            specularEdge.path = CGPath(roundedRect: contour, cornerWidth: corner, cornerHeight: corner, transform: nil)
        }
        guard imageKey?.radius != fitted || imageKey?.scale != scale || imageKey?.solid != appearance.solid else { return }
        imageKey = (fitted, scale, appearance.solid)
        let piece = AgentGlowArt.image(radius: fitted, scale: scale, solid: appearance.solid)
        rim.contents = piece.image
        rim.contentsScale = scale
        rim.contentsCenter = piece.center
    }

    func illuminate() {
        guard !reducedMotion, !solid, specularEdge.path != nil, specular.animation(forKey: Self.passKey) == nil else { return }
        let inset = AgentWindowGlowStage.margin - AgentWindowGlowStage.rimOffset
        let size = specular.bounds.size
        let left = inset / size.width, right = 1 - left
        let bottom = inset / size.height, top = 1 - bottom
        let points = [
            CGPoint(x: left, y: 0.50), CGPoint(x: left, y: top), CGPoint(x: right, y: top),
            CGPoint(x: right, y: bottom), CGPoint(x: 0.57, y: bottom)
        ]
        let radius = min(110, max(36, 0.16 * size.width))
        func keyframes(_ property: String, _ points: [CGPoint]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: property)
            animation.values = points.map { NSValue(point: $0) }
            animation.keyTimes = [0, 0.23, 0.64, 0.89, 1]
            animation.duration = Self.passDuration
            return animation
        }
        let start = keyframes("startPoint", points)
        let end = keyframes("endPoint", points.map {
            CGPoint(x: $0.x + radius / size.width, y: $0.y + radius / size.height)
        })
        let energy = CAKeyframeAnimation(keyPath: "opacity")
        energy.values = [0, 0.47, 0.40, 0]
        energy.keyTimes = [0, 0.20, 0.61, 1]
        energy.duration = Self.passDuration
        let pass = CAAnimationGroup()
        pass.animations = [start, end, energy]
        pass.duration = Self.passDuration
        specular.add(pass, forKey: Self.passKey)
    }

    func fade(to value: Float, duration: CFTimeInterval, completion: (() -> Void)?) {
        if value == 0 { specular.removeAnimation(forKey: Self.passKey) }
        let from = container.presentation()?.opacity ?? container.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        container.opacity = value
        if duration > 0 {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = value
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: value > from ? .easeOut : .easeInEaseOut)
            container.add(fade, forKey: "fade")
        } else {
            container.removeAnimation(forKey: "fade")
        }
        CATransaction.commit()
    }

    /// Test seam: the layer tree to render offscreen.
    var glowLayerForTesting: CALayer { container }
    var specularPassForTesting: CAAnimation? { specular.animation(forKey: Self.passKey) }
}

/// The rounded rim has a transparent center. Image geometry is device-pixel aligned:
/// only the straight middle strip stretches, never its corners or the optical profile.
enum AgentGlowArt {
    struct Piece { let image: CGImage; let center: CGRect }
    private struct Key: Hashable {
        let radiusPixels: Int
        let scale: CGFloat
        let solid: Bool
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Key: Piece] = [:]

    static func image(radius: CGFloat, scale: CGFloat, solid: Bool = false) -> Piece {
        let density = scale.isFinite ? min(4, max(1, scale)) : 1
        let r = radius.isFinite ? min(64, max(0, radius)) : 0
        let key = Key(radiusPixels: Int((r * density).rounded()), scale: density, solid: solid)
        if let piece = lock.withLock({ cache[key] }) { return piece }
        let piece = draw(key)
        lock.withLock {
            if cache.count >= 24 { cache.removeAll(keepingCapacity: true) }
            cache[key] = piece
        }
        return piece
    }

    /// The edge is a cross section through clear glass. A white crest separates two
    /// spectral shoulders. The darker outside edge keeps it visible on white desktops.
    /// All mixing below is source-over on premultiplied components, including the fringe.
    private static func sample(distance d: CGFloat, normal n: CGFloat, solid: Bool) -> SIMD4<Double> {
        if solid {
            if d <= 1.1 { return SIMD4(0.055, 0.055, 0.06, 1) }
            if d <= 2.4 { return SIMD4(repeating: 1) }
            if d <= 3.4 { return SIMD4(0.055, 0.055, 0.06, 1) }
            return .zero
        }
        func band(_ offset: Double, _ width: Double) -> Double {
            let v = (d - offset) / width
            return exp(-v * v)
        }
        let crest = AgentWindowGlowStage.rimOffset
        let light = 0.5 + 0.5 * n
        var rgba = SIMD4<Double>.zero
        func coat(_ r: Double, _ g: Double, _ b: Double, _ alpha: Double) {
            rgba = rgba * (1 - alpha) + SIMD4(r, g, b, 1) * alpha
        }
        // Neutral falloff. Chromatic energy is confined to the bevel, never a colored halo.
        coat(0.97, 0.98, 1, (0.045 + 0.023 * light) * band(crest, 3.9))
        coat(0.075, 0.08, 0.10, 0.31 * band(crest + 1.16, 0.50) + 0.28 * band(0.25, 0.38))
        coat(0.76, 0.81, 1, 0.23 * band(crest + 0.87, 0.48))
        coat(0.64, 0.96, 1, (0.26 + 0.18 * light) * band(crest + 0.57, 0.43))
        coat(1, 0.80, 0.64, (0.42 - 0.13 * light) * band(crest - 0.60, 0.41))
        coat(1, 1, 1, (0.81 + 0.15 * light) * band(crest, 0.58))
        return rgba
    }

    private static func draw(_ key: Key) -> Piece {
        let scale = key.scale
        let margin = Int((AgentWindowGlowStage.margin * scale).rounded())
        let cap = margin + key.radiusPixels
        let core = max(1, Int(scale.rounded()))
        let side = 2 * (cap + core)
        let half = CGFloat(side) / 2
        let radius = CGFloat(key.radiusPixels)
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                // In the straight strips fix the normal to the surface normal. Using a
                // direction from the image center creates seams after nine-part scaling.
                let dx = CGFloat(x) + 0.5 - half, dy = CGFloat(y) + 0.5 - half
                let nx = max(0, abs(dx) - CGFloat(core)), ny = max(0, abs(dy) - CGFloat(core))
                let length = hypot(nx, ny)
                let distance = length - radius
                guard distance > -0.5, length > 0 else { continue }
                let normal = -((dx < 0 ? -nx : nx) * 0.55 + (dy < 0 ? -ny : ny) * 0.835) / length
                // Pixel coverage keeps a bright sub-point crest even on a 1x display.
                let a = sample(distance: max(0, distance - 0.25) / scale, normal: normal, solid: key.solid)
                let b = sample(distance: (distance + 0.25) / scale, normal: normal, solid: key.solid)
                let rgba = (a + b) * (127.5 * min(1, distance + 0.5))
                let i = (y * side + x) * 4
                let alpha = UInt8(clamping: Int(rgba.w.rounded()))
                pixels[i] = min(alpha, UInt8(clamping: Int(rgba.x.rounded())))
                pixels[i + 1] = min(alpha, UInt8(clamping: Int(rgba.y.rounded())))
                pixels[i + 2] = min(alpha, UInt8(clamping: Int(rgba.z.rounded())))
                pixels[i + 3] = alpha
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
        let cut = CGFloat(cap) / CGFloat(side)
        return Piece(image: image, center: CGRect(x: cut, y: cut, width: 1 - cut * 2, height: 1 - cut * 2))
    }
}

/// The window server's own corner radius for a window (macOS 27 reports 16 pt for standard windows).
enum AgentWindowCornerRadius {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias Query = @convention(c) (Int32, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    private typealias CopyWindows = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias Advance = @convention(c) (CFTypeRef) -> Bool
    private typealias Radii = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?

    private struct Functions {
        let connection: MainConnection, query: Query, copy: CopyWindows, advance: Advance, radii: Radii
    }

    private static let functions: Functions? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let a = dlsym(handle, "SLSMainConnectionID"), let b = dlsym(handle, "SLSWindowQueryWindows"),
              let c = dlsym(handle, "SLSWindowQueryResultCopyWindows"), let d = dlsym(handle, "SLSWindowIteratorAdvance"),
              let e = dlsym(handle, "SLSWindowIteratorGetResolvedCornerRadii") ?? dlsym(handle, "SLSWindowIteratorGetCornerRadii")
        else { return nil }
        return Functions(connection: unsafeBitCast(a, to: MainConnection.self), query: unsafeBitCast(b, to: Query.self),
                         copy: unsafeBitCast(c, to: CopyWindows.self), advance: unsafeBitCast(d, to: Advance.self),
                         radii: unsafeBitCast(e, to: Radii.self))
    }()

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [CGWindowID: CGFloat] = [:]

    static func forget(windowID: CGWindowID) {
        cacheLock.lock()
        cache.removeValue(forKey: windowID)
        cacheLock.unlock()
    }

    static func radius(for windowID: CGWindowID) -> CGFloat {
        cacheLock.lock()
        if let cached = cache[windowID] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let resolved: CGFloat
        if let f = functions,
           let query = f.query(f.connection(), [NSNumber(value: windowID)] as CFArray, 0)?.takeRetainedValue(),
           let iterator = f.copy(query)?.takeRetainedValue(), f.advance(iterator),
           let values = f.radii(iterator)?.takeRetainedValue() as? [Double],
           let largest = values.max(), largest.isFinite, largest >= 0, largest < 64 {
            resolved = CGFloat(largest)
        } else {
            resolved = 16
        }

        cacheLock.lock()
        if cache.count >= 64 { cache.removeAll() }
        cache[windowID] = resolved
        cacheLock.unlock()
        return resolved
    }
}
