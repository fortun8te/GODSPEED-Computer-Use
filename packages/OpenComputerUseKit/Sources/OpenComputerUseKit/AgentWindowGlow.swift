import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QuartzCore

/// "Godspeed is working here": a soft white rim light around the window an agent is acting on.
///
/// - Lights within one frame of the first action on a window (fade 0.16 s), stays lit while actions run,
///   fades out 1 s after the last one.
/// - Hugs the window's own corner radius (read from the window server), 2.5 pt outside its edge; never draws
///   over the window's content.
/// - The rim stays still while its window moves or resizes. Only appearance and retirement fade.
/// - Click-through, never key or main, never activates, excluded from screen sharing (`sharingType = .none`).
/// - `appGlow` in ~/.godspeed/settings.json (default on) -> OPEN_COMPUTER_USE_APP_GLOW.
enum AgentWindowGlow {
    /// True while a glow-worthy tool call is running on this task.
    @TaskLocal static var acting = false

    static let glowTools: Set<String> = SmartSteps.actionTools.union(["hover", "gesture", "scroll_into_view"])

    static func isEnabled() -> Bool {
        if VisualCursorSupport.shortLivedProcess { return false }
        let environment = GodspeedSettings.merged(RequestConfiguration.environment)
        let raw = environment["OPEN_COMPUTER_USE_APP_GLOW"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "1"
        return !["0", "false", "no", "off"].contains(raw)
    }

    /// Runs one tool call. Action tools keep their window's glow lit while they run.
    static func around<T>(tool: String, _ body: () throws -> T) rethrows -> T {
        guard glowTools.contains(tool), !acting, isEnabled() else { return try body() }
        let client = ClientScope.current
        post { AgentWindowGlowCenter.shared.hold(client: client) }
        defer { post { AgentWindowGlowCenter.shared.release(client: client) } }
        return try $acting.withValue(true) { try body() }
    }

    /// Called with each snapshot an action runs against; lights (or keeps lit) that window.
    static func noteActionSnapshot(_ snapshot: AppSnapshot) {
        guard acting, snapshot.mode != .fixture,
              let windowID = snapshot.targetWindowID, let bounds = snapshot.windowBounds,
              CursorRestingAnchor.isUsable(bounds) else { return }
        let target = AgentGlowTarget(
            windowID: windowID, layer: snapshot.targetWindowLayer ?? 0, bounds: bounds,
            element: snapshot.windowElement.map(CursorFrameSource.init)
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
}

/// One glow per target window; each agent owns at most one.
@MainActor
final class AgentWindowGlowCenter {
    static let shared = AgentWindowGlowCenter()

    private var glows: [CGWindowID: AgentWindowGlowStage] = [:]
    private var clientWindow: [String: CGWindowID] = [:]
    private var holds: [String: Int] = [:]

    func hold(client: String) {
        holds[client, default: 0] += 1
        if let id = clientWindow[client] { glows[id]?.setHeld(isHeld(id)) }
    }

    func release(client: String) {
        holds[client] = max(0, (holds[client] ?? 1) - 1)
        if let id = clientWindow[client] { glows[id]?.setHeld(isHeld(id)) }
    }

    func touch(client: String, target: AgentGlowTarget) {
        if let old = clientWindow[client], old != target.windowID, let previous = glows[old] {
            previous.owners.remove(client)
            clientWindow[client] = target.windowID
            if previous.owners.isEmpty { finished(old) }
            else { previous.setHeld(isHeld(old)) }
        }
        clientWindow[client] = target.windowID
        let glow: AgentWindowGlowStage
        if let existing = glows[target.windowID] {
            glow = existing
        } else {
            glow = AgentWindowGlowStage(target: target) { [weak self] id in self?.finished(id) }
            glows[target.windowID] = glow
        }
        glow.owners.insert(client)
        glow.light(target: target, held: isHeld(target.windowID))
    }

    private func isHeld(_ id: CGWindowID) -> Bool {
        glows[id]?.owners.contains { (holds[$0] ?? 0) > 0 } ?? false
    }

    private func finished(_ id: CGWindowID) {
        glows[id]?.teardown()
        glows[id] = nil
        clientWindow = clientWindow.filter { $0.value != id }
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
    nonisolated static let rimOffset: CGFloat = 2.5
    static let linger: TimeInterval = 1.0
    static let fadeIn: CFTimeInterval = 0.16
    static let fadeOut: CFTimeInterval = 0.45
    /// A held glow with no new action for this long is let go (a stuck tool call must not glow forever).
    static let maxHoldWithoutAction: TimeInterval = 45

    var owners: Set<String> = []
    private var target: AgentGlowTarget
    private let readWindowInfo: @MainActor (CGWindowID) -> [String: Any]?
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
    private var lastPulseTime: CFTimeInterval = 0

    init(target: AgentGlowTarget,
         readWindowInfo: @escaping @MainActor (CGWindowID) -> [String: Any]? = AgentWindowGlowStage.windowInfo,
         onFinished: @escaping (CGWindowID) -> Void) {
        self.target = target
        self.readWindowInfo = readWindowInfo
        self.onFinished = onFinished
        self.frame = target.bounds
        self.frameOwner = "glow-\(target.windowID)"
    }

    var panelWindowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }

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
                        self.finish()
                    }
                },
                onFrameChanged: { [weak self] liveFrame in
                    DispatchQueue.main.async {
                        guard let self, !self.retired, self.windowWatch?.source == source else { return }
                        self.updateFrame(liveFrame)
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
        self.target = target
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
            let now = CACurrentMediaTime()
            if now - lastPulseTime >= 0.35 {
                lastPulseTime = now
                view?.pulse()
            }
            return
        }
        guard let info = readWindowInfo(target.windowID),
              let onScreen = info[kCGWindowIsOnscreen as String] as? Bool else {
            // Periodic visibility checks will confirm departure. Keep the existing rim
            // during a single unanswered read so a rapid batch cannot flash it.
            return
        }
        visibility.reset()
        guard onScreen else {
            if lit { hideNow() }
            return
        }
        present(layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? target.layer)
    }

    func setHeld(_ value: Bool) {
        held = value
        if value { lingerTimer?.invalidate(); lingerTimer = nil }
        else if lingerTimer == nil { scheduleLinger() }
    }

    func teardown() {
        retired = true
        windowWatch?.cancel()
        windowWatch = nil
        lingerTimer?.invalidate(); lingerTimer = nil
        stopWatch()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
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
        place(panel)
        panel.order(.above, relativeTo: Int(target.windowID))
        lit = true
        fadingOut = false
        view?.fade(to: 1, duration: Self.fadeIn, completion: nil)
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
        return panel
    }

    /// Sizes the panel to the window frame plus the glow margin, on whichever display the window is.
    private func place(_ panel: AgentGlowPanel) {
        guard let primary = NSScreen.screens.first else { return }
        let appKit = CGRect(x: frame.minX, y: primary.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        let outer = appKit.insetBy(dx: -Self.margin, dy: -Self.margin)
        if panel.frame != outer { panel.setFrame(outer, display: false) }
        let radius = AgentWindowCornerRadius.radius(for: target.windowID)
        // Full-screen or edge-to-edge windows: keep the rim inside the screen.
        let fillsScreen = NSScreen.screens.contains { $0.frame.insetBy(dx: -1, dy: -1).contains(appKit) && $0.frame.width - appKit.width < 2 && $0.frame.height - appKit.height < 2 }
        view?.configure(windowSize: frame.size, radius: fillsScreen ? 0 : radius, scale: panel.backingScaleFactor,
                        inset: fillsScreen)
    }

    private func scheduleLinger() {
        lingerTimer?.invalidate()
        let timer = Timer(timeInterval: Self.linger, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fadeOut() }
        }
        RunLoop.main.add(timer, forMode: .common)
        lingerTimer = timer
    }

    private func fadeOut() {
        lingerTimer = nil
        guard !held else { return }
        guard lit, let view else { finish(); return }
        fadingOut = true
        view.fade(to: 0, duration: Self.fadeOut) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fadingOut else { return }
                self.finish()
            }
        }
    }

    /// Hidden at once (no fade): the window left this Space, was minimised or hidden.
    private func hideNow() {
        lit = false
        fadingOut = false
        panel?.orderOut(nil)
        view?.fade(to: 0, duration: 0, completion: nil)
    }

    private func finish() {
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
        // Confirm a missing window on the next frame. Stack inspection is more
        // expensive and can keep its slower cadence while the target is present.
        if visibility.missing || tick.isMultiple(of: 2) {
            checkVisibility(reorder: false, inspectStack: tick.isMultiple(of: 6))
        }
        guard lit, let live = CursorWindowFrameTracker.liveFrame(for: target.windowID) else { return }
        updateFrame(live)
    }

    private func updateFrame(_ live: CGRect) {
        guard CursorRestingAnchor.isUsable(live), frame != live else { return }
        frame = live
        if lit, let panel { place(panel) }
    }

    private func checkVisibility(reorder: Bool, inspectStack: Bool = true) {
        let info = readWindowInfo(target.windowID)
        switch visibility.poll(info?[kCGWindowIsOnscreen as String] as? Bool) {
        case .indeterminate: return
        case .gone:
            held = false
            finish()
            return
        case .hidden:
            if !held && lingerTimer == nil { finish(); return }
            if lit { hideNow() }
            return
        case .visible: break
        }
        guard !fadingOut else { return }
        if !lit {
            // Back on this Space (or restored) while the agent is still working here.
            if held || lingerTimer != nil { present(layer: (info?[kCGWindowLayer as String] as? NSNumber)?.intValue ?? target.layer) }
            return
        }
        guard let panel else { return }
        if reorder || (inspectStack && !Self.isStablyAbove(panel.windowNumber, target.windowID)) {
            panel.order(.above, relativeTo: Int(target.windowID))
        }
    }

    private static func windowInfo(_ id: CGWindowID) -> [String: Any]? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
    }

    private static func isStablyAbove(_ panelNumber: Int, _ id: CGWindowID) -> Bool {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], id) as? [[String: Any]] else { return true }
        return isStableStack(panelNumber: panelNumber, above: above, overlayPID: ProcessInfo.processInfo.processIdentifier)
    }

    /// The cursor and activity panels share this process. Leave their ordering
    /// alone when they sit between the rim and its target. A different app's
    /// window must still cover the rim if it covers the target.
    static func isStableStack(panelNumber: Int, above: [[String: Any]], overlayPID: pid_t) -> Bool {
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

/// A static rim and soft bloom. The artwork is stretched as a nine-part image,
/// so resizing only changes its frame and does not restart an animation.
final class AgentGlowView: NSView {
    private let container = CALayer()
    private let rim = CALayer()
    private var imageKey: (radius: CGFloat, scale: CGFloat)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let root = CALayer()
        layer = root
        container.opacity = 0
        root.addSublayer(container)
        container.addSublayer(rim)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(windowSize: CGSize, radius: CGFloat, scale: CGFloat, inset: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let m = AgentWindowGlowStage.margin
        let bounds = CGRect(x: 0, y: 0, width: windowSize.width + 2 * m, height: windowSize.height + 2 * m)
        // An edge-to-edge window gets its rim drawn just inside the screen edge.
        let shift: CGFloat = inset ? AgentWindowGlowStage.rimOffset + 3 : 0
        container.frame = bounds
        rim.frame = bounds.insetBy(dx: shift, dy: shift)
        if imageKey?.radius != radius || imageKey?.scale != scale {
            imageKey = (radius, scale)
            let image = AgentGlowArt.image(radius: radius, scale: scale)
            rim.contents = image.image
            rim.contentsScale = scale
            rim.contentsCenter = image.center
        }
        CATransaction.commit()
    }

    func fade(to value: Float, duration: CFTimeInterval, completion: (() -> Void)?) {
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

    /// Subtle luminous breath on the rim when a new action lands on an already-lit window.
    /// Does not modify `container` or add sublayers, keeping resize behavior completely static.
    func pulse() {
        guard container.opacity > 0.5 else { return }
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [1.0, 0.78, 1.0]
        anim.keyTimes = [0, 0.35, 1.0]
        anim.duration = 0.28
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        rim.add(anim, forKey: "actionPulse")
    }

    /// Test seam: the layer tree to render offscreen.
    var glowLayerForTesting: CALayer { container }
}

/// Nine-part artwork for the static rim and its bloom.
enum AgentGlowArt {
    struct Piece { let image: CGImage; let center: CGRect }

    private struct CacheKey: Hashable {
        let radiusHalfPt: Int
        let scaleHalf: Int
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [CacheKey: Piece] = [:]

    static func image(radius: CGFloat, scale: CGFloat) -> Piece {
        let clampedRadius = max(radius, 0)
        let clampedScale = max(scale, 1)
        let key = CacheKey(
            radiusHalfPt: Int((clampedRadius * 2).rounded()),
            scaleHalf: Int((clampedScale * 2).rounded())
        )
        cacheLock.lock()
        if let cached = cache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let piece = draw(radius: clampedRadius, scale: clampedScale)
        cacheLock.lock()
        if cache.count >= 24 { cache.removeAll() }
        cache[key] = piece
        cacheLock.unlock()
        return piece
    }

    /// Premultiplied (white, black) alpha at `d` points outside the window edge.
    /// Tuned for Codex-like luminous clarity on both light and dark desktops:
    /// crisp inner glass highlight, smooth exponential outer bloom, subtle dark contour.
    static func rimProfile(_ d: CGFloat) -> (white: CGFloat, black: CGFloat) {
        let d0 = AgentWindowGlowStage.rimOffset
        let line = exp(-pow((d - d0) / 0.8, 2)) * 0.72
        let bloomOut = d >= d0 ? exp(-(d - d0) / 7.2) * 0.24 : 0
        let bloomIn = d < d0 ? 0.22 * (d / d0) : 0
        let tail = max(0, 1 - pow(d / (AgentWindowGlowStage.margin - 1), 2))
        // A faint dark contour keeps the rim readable on white windows and light wallpaper.
        let contour = exp(-pow((d - d0 - 2.0) / 1.15, 2)) * 0.22
        return (min(1, (line + bloomOut + bloomIn) * tail), contour * tail)
    }

    private static func draw(radius: CGFloat, scale: CGFloat) -> Piece {
        let m = AgentWindowGlowStage.margin
        let r = max(radius, 0)
        let side = 2 * (m + r) + 2
        let px = Int(ceil(side * scale))
        var pixels = [UInt8](repeating: 0, count: px * px * 4)
        let half = side / 2
        let core = half - m - r          // half-size of the window's straight part (1 pt)
        for y in 0..<px {
            for x in 0..<px {
                let p = CGPoint(x: (CGFloat(x) + 0.5) / scale - half, y: (CGFloat(y) + 0.5) / scale - half)
                let qx = abs(p.x) - core, qy = abs(p.y) - core
                // Signed distance to the window's rounded rectangle, positive outside.
                let outside = hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - r
                guard outside > -0.5 / scale else { continue }
                let coverage = min(1, max(0, outside * scale + 0.5))
                let d = max(outside, 0)
                let (white, black) = rimProfile(d)
                let alpha = min(1, white + black * (1 - white)) * coverage

                // Optical prismatic dispersion along the glass rim: subtle cool/warm spectral
                // split keyed to distance from the rim core and diagonal light direction.
                let d0 = AgentWindowGlowStage.rimOffset
                let diag = (p.x - p.y) / max(hypot(p.x, p.y), 1)
                let coolBand = exp(-pow((d - (d0 + 0.85)) / 1.35, 2)) * (0.20 + 0.10 * max(0, -diag))
                let warmBand = exp(-pow((d - (d0 - 0.55)) / 1.15, 2)) * (0.16 + 0.08 * max(0, diag))

                let rVal = min(1, white + warmBand * 0.55 - coolBand * 0.28) * coverage
                let gVal = min(1, white + coolBand * 0.12 + warmBand * 0.14) * coverage
                let bVal = min(1, white + coolBand * 0.65 - warmBand * 0.25) * coverage

                let i = (y * px + x) * 4
                pixels[i] = UInt8(min(255, max(0, rVal * 255)))
                pixels[i + 1] = UInt8(min(255, max(0, gVal * 255)))
                pixels[i + 2] = UInt8(min(255, max(0, bVal * 255)))
                pixels[i + 3] = UInt8(min(255, max(0, alpha * 255)))
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(width: px, height: px, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: px * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
        let c = (m + r) / side
        return Piece(image: image, center: CGRect(x: c, y: c, width: 2 / side, height: 2 / side))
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

    nonisolated(unsafe) private static let functions: Functions? = {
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
