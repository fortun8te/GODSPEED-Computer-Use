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
/// - The shimmer is two soft highlights travelling the rim at constant speed: a Core Animation keyframe
///   animation, so no per-frame work in this process. Reduce Motion: a static rim.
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
            previous.setHeld(isHeld(old))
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
    private let onFinished: (CGWindowID) -> Void
    private var panel: AgentGlowPanel?
    private var view: AgentGlowView?
    private var held = false
    private var lit = false
    private var fadingOut = false
    private var lingerTimer: Timer?
    private var watchTimer: Timer?
    private var tick = 0
    private var lastAction = Date()
    private var frame: CGRect
    private var spaceObserver: NSObjectProtocol?
    private let frameOwner: String

    init(target: AgentGlowTarget, onFinished: @escaping (CGWindowID) -> Void) {
        self.target = target
        self.onFinished = onFinished
        self.frame = target.bounds
        self.frameOwner = "glow-\(target.windowID)"
    }

    var panelWindowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }

    func light(target: AgentGlowTarget, held: Bool) {
        self.target = target
        self.held = held
        lastAction = Date()
        CursorWindowFrameTracker.register(windowID: target.windowID, element: target.element?.element, owner: frameOwner)
        frame = CursorWindowFrameTracker.liveFrame(for: target.windowID) ?? target.bounds
        lingerTimer?.invalidate(); lingerTimer = nil
        guard let info = Self.windowInfo(target.windowID), info[kCGWindowIsOnscreen as String] as? Bool == true else {
            // Minimised, hidden, on another Space or covered by a full-screen Space: nothing to light here.
            if lit { hideNow() }
            if !held { scheduleLinger() }
            return
        }
        if !lit || fadingOut { present(layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? target.layer) }
        else { panel?.order(.above, relativeTo: Int(target.windowID)) }
        if !held { scheduleLinger() }
    }

    func setHeld(_ value: Bool) {
        held = value
        if value { lingerTimer?.invalidate(); lingerTimer = nil }
        else if lingerTimer == nil { scheduleLinger() }
    }

    func teardown() {
        lingerTimer?.invalidate(); lingerTimer = nil
        stopWatch()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        CursorWindowFrameTracker.forget(windowID: target.windowID, owner: frameOwner)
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
                        inset: fillsScreen, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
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
        if tick % 6 == 0 { checkVisibility(reorder: false) }
        guard lit, let panel, let live = CursorWindowFrameTracker.liveFrame(for: target.windowID),
              CursorRestingAnchor.isUsable(live) else { return }
        if live != frame {
            frame = live
            place(panel)
        }
    }

    private func checkVisibility(reorder: Bool) {
        let info = Self.windowInfo(target.windowID)
        let onscreen = info?[kCGWindowIsOnscreen as String] as? Bool == true
        if !onscreen {
            if info == nil { held = false; finish(); return }   // closed
            if lit { hideNow() }
            return
        }
        guard !fadingOut else { return }
        if !lit {
            // Back on this Space (or restored) while the agent is still working here.
            if held || lingerTimer != nil { present(layer: (info?[kCGWindowLayer as String] as? NSNumber)?.intValue ?? target.layer) }
            return
        }
        guard let panel else { return }
        if reorder || !Self.isDirectlyAbove(panel.windowNumber, target.windowID) {
            panel.order(.above, relativeTo: Int(target.windowID))
        }
    }

    private static func windowInfo(_ id: CGWindowID) -> [String: Any]? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
    }

    /// True when the glow sits right above (or right below) its window, so nothing can come between them.
    private static func isDirectlyAbove(_ panelNumber: Int, _ id: CGWindowID) -> Bool {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], id) as? [[String: Any]] else { return true }
        // Front-to-back order: the last entry is the window immediately above the target.
        guard let nearest = above.last.flatMap({ ($0[kCGWindowNumber as String] as? NSNumber)?.intValue }) else { return false }
        return nearest == panelNumber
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

/// The rim, its bloom and the travelling sheen. All motion is Core Animation; the bitmaps are drawn once per
/// corner radius and scale and stretched as nine-part images, so moving or resizing the window costs nothing.
final class AgentGlowView: NSView {
    private let container = CALayer()
    private let rim = CALayer()
    private let sheen = CALayer()
    private let sheenMask = CALayer()
    /// 29 Nov 2026 redesign: Apple-Intelligence-style edge light, in mono. Three bands hug the rim (sharp line,
    /// soft bloom, wide haze), each a slowly rotating conic gradient masked to the rounded-rect stroke. GPU only.
    private struct Band { let holder: CALayer; let shape: CAShapeLayer; let gradient: CAGradientLayer }
    private var bands: [Band] = []
    private static let bandSpecs: [(width: CGFloat, blur: CGFloat, opacity: Float)] = [(1.3, 0, 0.9), (2.6, 5, 0.6), (7, 16, 0.38)]
    private static let conicAlphas: [CGFloat] = [0.06, 0.95, 0.22, 0.04, 0.55, 0.12, 0.04, 0.8, 0.18, 0.06]
    private var imageKey: (radius: CGFloat, scale: CGFloat)?
    private var pathSize: CGSize?
    private var epoch = CACurrentMediaTime()
    private var reduceMotion = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let root = CALayer()
        layer = root
        container.opacity = 0
        root.addSublayer(container)
        container.addSublayer(rim)
        rim.opacity = 0.55
        for spec in Self.bandSpecs {
            let holder = CALayer(), shape = CAShapeLayer(), gradient = CAGradientLayer()
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            gradient.colors = Self.conicAlphas.map { NSColor(white: 1, alpha: $0).cgColor }
            shape.fillColor = nil
            shape.strokeColor = NSColor.white.cgColor
            shape.lineWidth = spec.width
            shape.shadowColor = NSColor.white.cgColor
            shape.shadowOffset = .zero
            shape.shadowRadius = spec.blur
            shape.shadowOpacity = spec.blur > 0 ? 1 : 0
            holder.mask = shape
            holder.opacity = spec.opacity
            holder.addSublayer(gradient)
            container.addSublayer(holder)
            bands.append(Band(holder: holder, shape: shape, gradient: gradient))
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(windowSize: CGSize, radius: CGFloat, scale: CGFloat, inset: Bool, reduceMotion: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let m = AgentWindowGlowStage.margin
        let bounds = CGRect(x: 0, y: 0, width: windowSize.width + 2 * m, height: windowSize.height + 2 * m)
        // An edge-to-edge window gets its rim drawn just inside the screen edge.
        let shift: CGFloat = inset ? AgentWindowGlowStage.rimOffset + 3 : 0
        let art = bounds.insetBy(dx: shift, dy: shift)
        for layer in [container, rim, sheen, sheenMask] { layer.frame = layer === container ? bounds : (layer === rim || layer === sheenMask ? art : bounds) }
        if imageKey?.radius != radius || imageKey?.scale != scale {
            imageKey = (radius, scale)
            let images = AgentGlowArt.images(radius: radius, scale: scale)
            for (layer, image) in [(rim, images.rim), (sheenMask, images.mask)] {
                layer.contents = image.image
                layer.contentsScale = scale
                layer.contentsCenter = image.center
            }
        }
        if self.reduceMotion != reduceMotion || pathSize != art.size {
            self.reduceMotion = reduceMotion
            pathSize = art.size
            animateSpots(in: art, radius: radius)
        }
        CATransaction.commit()
    }

    private func animateSpots(in art: CGRect, radius: CGFloat) {
        let d = AgentWindowGlowStage.rimOffset
        let window = art.insetBy(dx: AgentWindowGlowStage.margin, dy: AgentWindowGlowStage.margin)
        let rimRect = window.insetBy(dx: -d, dy: -d)
        let r = min(radius + d, rimRect.width / 2, rimRect.height / 2)
        let path = CGPath(roundedRect: rimRect, cornerWidth: r, cornerHeight: r, transform: nil)
        let bounds = container.bounds
        let side = hypot(bounds.width, bounds.height)
        // One calm turn every 7 s; the three bands drift slightly apart so the light breathes instead of marching.
        let period = 7.0
        for (index, band) in bands.enumerated() {
            band.holder.frame = bounds
            band.shape.frame = bounds
            band.shape.path = path
            band.gradient.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            band.gradient.position = CGPoint(x: bounds.midX, y: bounds.midY)
            band.gradient.removeAnimation(forKey: "turn")
            guard !reduceMotion else { continue }
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = period * (1 + Double(index) * 0.08)
            turn.repeatCount = .infinity
            turn.isRemovedOnCompletion = false
            turn.timeOffset = (CACurrentMediaTime() - epoch).truncatingRemainder(dividingBy: turn.duration)
            band.gradient.add(turn, forKey: "turn")
        }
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

    /// Test seam: the layer tree to render offscreen.
    var glowLayerForTesting: CALayer { container }
}

/// The nine-part bitmaps: the static rim with its bloom, and the band the sheen may light.
enum AgentGlowArt {
    struct Piece { let image: CGImage; let center: CGRect }

    static func images(radius: CGFloat, scale: CGFloat) -> (rim: Piece, mask: Piece) {
        (draw(radius: radius, scale: scale, profile: rimProfile), draw(radius: radius, scale: scale, profile: sheenProfile))
    }

    /// Premultiplied (white, black) alpha at `d` points outside the window edge.
    static func rimProfile(_ d: CGFloat) -> (white: CGFloat, black: CGFloat) {
        let d0 = AgentWindowGlowStage.rimOffset
        let line = exp(-pow((d - d0) / 0.75, 2)) * 0.62
        let bloomOut = d >= d0 ? exp(-(d - d0) / 6.5) * 0.2 : 0
        let bloomIn = d < d0 ? 0.2 * (d / d0) : 0
        let tail = max(0, 1 - pow(d / (AgentWindowGlowStage.margin - 1), 2))
        // A faint dark contour keeps the rim readable on white windows and light wallpaper.
        let contour = exp(-pow((d - d0 - 2.1) / 1.1, 2)) * 0.2
        return (min(1, (line + bloomOut + bloomIn) * tail), contour * tail)
    }

    static func sheenProfile(_ d: CGFloat) -> (white: CGFloat, black: CGFloat) {
        let d0 = AgentWindowGlowStage.rimOffset
        let line = exp(-pow((d - d0) / 0.9, 2))
        let bloom = d >= d0 ? exp(-(d - d0) / 5) * 0.42 : 0.42 * (d / d0)
        let tail = max(0, 1 - pow(d / (AgentWindowGlowStage.margin - 1), 2))
        return (min(1, (line + bloom) * tail), 0)
    }

    private static func draw(radius: CGFloat, scale: CGFloat, profile: (CGFloat) -> (white: CGFloat, black: CGFloat)) -> Piece {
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
                let (white, black) = profile(max(outside, 0))
                let alpha = min(1, white + black * (1 - white)) * coverage
                let value = white * coverage
                let i = (y * px + x) * 4
                pixels[i] = UInt8(min(255, value * 255)); pixels[i + 1] = pixels[i]; pixels[i + 2] = pixels[i]
                pixels[i + 3] = UInt8(min(255, alpha * 255))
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

    static func radius(for windowID: CGWindowID) -> CGFloat {
        guard let f = functions,
              let query = f.query(f.connection(), [NSNumber(value: windowID)] as CFArray, 0)?.takeRetainedValue(),
              let iterator = f.copy(query)?.takeRetainedValue(), f.advance(iterator),
              let values = f.radii(iterator)?.takeRetainedValue() as? [Double],
              let largest = values.max(), largest.isFinite, largest >= 0, largest < 64
        else { return 16 }
        return CGFloat(largest)
    }
}
