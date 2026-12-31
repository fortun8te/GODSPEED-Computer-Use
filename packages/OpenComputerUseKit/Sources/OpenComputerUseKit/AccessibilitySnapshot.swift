import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit

final class ElementRecord {
    let index: Int
    let identifier: String?
    let element: AXUIElement?
    let localFrame: CGRect?
    let role: String?
    let title: String?
    let value: String?
    let rawActions: [String]
    let prettyActions: [String]
    let isSyntheticText: Bool
    /// What the snapshot showed at this index, checked before any action on it; nil where no check applies.
    let identity: ElementIdentity?
    let completionField: DoneCheck.Field?
    let completionControl: NativeControlState?

    init(
        index: Int,
        identifier: String?,
        element: AXUIElement?,
        localFrame: CGRect?,
        role: String? = nil,
        title: String? = nil,
        value: String? = nil,
        rawActions: [String],
        prettyActions: [String],
        isSyntheticText: Bool = false,
        identity: ElementIdentity? = nil,
        completionField: DoneCheck.Field? = nil,
        completionControl: NativeControlState? = nil
    ) {
        self.index = index
        self.identifier = identifier
        self.element = element
        self.localFrame = localFrame
        self.role = role
        self.title = title
        self.value = value
        self.rawActions = rawActions
        self.prettyActions = prettyActions
        self.isSyntheticText = isSyntheticText
        self.identity = identity
        self.completionField = completionField
        self.completionControl = completionControl
    }
}

enum SnapshotMode {
    case accessibility
    case fixture
}

/// OPEN_COMPUTER_USE_BACKGROUND_ONLY=1: the user keeps working on this Mac. Nothing OCU does may
/// bring an app or window in front of their work or take focus: no unhide, activate or raise to
/// read or click, no foreground launch, no Raise action, no physical-pointer fallback.
enum BackgroundContinuation {
    @TaskLocal static var required = false
}

func backgroundOnlyMode(environment: [String: String] = GodspeedSettings.environment) -> Bool {
    BackgroundContinuation.required || StrictBackground.enabled(environment: environment)
        || StrictBackground.enabledFlag(environment["OPEN_COMPUTER_USE_BACKGROUND_ONLY"])
}

let backgroundOnlyRaiseRefusedMessage = "Raise is refused in background-only mode (OPEN_COMPUTER_USE_BACKGROUND_ONLY=1): it would bring the window in front of the user's work. Clicks, set_value and keys work while the window stays behind."

enum SnapshotRecoveryPolicy: Equatable {
    case allowActivation
    case readOnly
}

public struct AccessibilityTreeLimits: Equatable, Sendable {
    public static let defaultMaxNodeCount = 1200
    public static let defaultMaxDepth = 64
    public static let defaults = AccessibilityTreeLimits(
        maxNodeCount: defaultMaxNodeCount,
        maxDepth: defaultMaxDepth
    )

    public let maxNodeCount: Int
    public let maxDepth: Int

    public init(maxNodeCount: Int = defaultMaxNodeCount, maxDepth: Int = defaultMaxDepth) {
        self.maxNodeCount = maxNodeCount
        self.maxDepth = maxDepth
    }

    public func replacing(maxNodeCount: Int? = nil, maxDepth: Int? = nil) -> AccessibilityTreeLimits {
        AccessibilityTreeLimits(
            maxNodeCount: maxNodeCount ?? self.maxNodeCount,
            maxDepth: maxDepth ?? self.maxDepth
        )
    }
}

@usableFromInline
let defaultTextLimit = 500

public struct SnapshotTextLimit: Equatable, Sendable {
    public static let maxKeyword = "max"
    public static let defaults = SnapshotTextLimit(maxCount: defaultTextLimit)
    public static let max = SnapshotTextLimit(maxCount: nil)

    public let maxCount: Int?

    public init(maxCount: Int = defaultTextLimit) {
        precondition(maxCount > 0, "text limit must be positive")
        self.maxCount = maxCount
    }

    private init(maxCount: Int?) {
        self.maxCount = maxCount
    }
}

let accessibilityTreeMaxNodeCount = AccessibilityTreeLimits.defaultMaxNodeCount
let accessibilityTreeMaxDepth = AccessibilityTreeLimits.defaultMaxDepth
let screenshotResultMaxDimension: CGFloat = 1280
private let windowVisibilityRecoveryDelay: TimeInterval = 0.7
private let axWebAreaRole = "AXWebArea"
// A lazy web engine can need up to ~2 s after the accessibility flags before its tree exists.

/// Layer-0 windows ordered above `windowID` on screen, excluding this process
/// (the visual cursor overlay must not count as cover).
func coveringWindowBounds(above windowID: CGWindowID) -> [CGRect] {
    let infoList = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], windowID) as? [[String: Any]] ?? []
    let ownPID = ProcessInfo.processInfo.processIdentifier
    return infoList.compactMap { info in
        guard
            let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != ownPID,
            let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
            let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: boundsDictionary)
        else {
            return nil
        }
        return bounds
    }
}
private let axContentsAttribute = "AXContents"
private let axVisibleChildrenAttribute = "AXVisibleChildren"
private let axVisibleRowsAttribute = "AXVisibleRows"
private let compactGenericActionTargetMaxWidth: CGFloat = 240
private let compactGenericActionTargetMaxHeight: CGFloat = 120

public struct AppSnapshot {
    public let app: RunningAppDescriptor
    public let windowTitle: String?
    public let windowBounds: CGRect?
    let targetWindowID: CGWindowID?
    let targetWindowLayer: Int?
    public let screenshotData: Data?
    @available(*, deprecated, message: "Use screenshotData; screenshots may be JPEG")
    public var screenshotPNGData: Data? {
        guard let data = screenshotData, data.starts(with: [0x89, 0x50, 0x4e, 0x47]) else { return nil }
        return data
    }
    let mode: SnapshotMode
    let treeLines: [String]
    let focusedSummary: String?
    let focusedElement: AXUIElement?
    let selectedText: String?
    /// The AX window the tree was rendered from (nil for fixture snapshots).
    let windowElement: AXUIElement?

    let elements: [Int: ElementRecord]
    var screenshotNote: String? = nil
    var observation: SnapshotObservationOptions = .defaults
    var treeIndentationStyle: AXTreeIndentationStyle = .current
    /// Set when element numbers are stable across reads (see ElementNumbering): every number below it was
    /// shown at some point, so one this snapshot lacks belongs to an element that is gone. Nil: fixture or numbered per read.
    var numberingHighWater: Int? = nil

    /// The window sits in the Dock: its controls can be read and pressed, but it has no picture and takes no keys.
    var isMinimized = false
    var nativeWindow: NativeWindowObservation? = nil
    var elementRefs: NativeSnapshotRefs? = nil

    var completionFields: [DoneCheck.Field] {
        guard observation.includeAX, DoneCheck.supportsAbsenceCheck(treeLines.joined(separator: "\n")) else { return [] }
        return elements.values.compactMap(\.completionField)
    }

    /// The capture and AX tree shared an exact window ID at observation time.
    public var observedWindowID: CGWindowID? { nativeWindow?.id }

    public var renderedText: String {
        renderedText(style: .fullState)
    }

    public func renderedText(style: SnapshotTextStyle) -> String {
        var lines: [String] = []
        let displayTitle = displayWindowTitle(windowTitle, appName: app.name)
        let appReference = app.bundleIdentifier ?? app.name

        lines.append("App=\(appReference) (pid \(app.pid))")
        lines.append("Window: \(quoted(displayTitle)), App: \(app.name).")
        if let observedWindowID { lines.append("Window ID: \(observedWindowID)") }
        if observation.includeAX && mode == .accessibility { lines.append(AXTreeTextFormatting.legend(for: treeIndentationStyle)) }
        lines.append(contentsOf: treeLines)
        if !observation.includeAX {
            lines.append(SnapshotObservationOptions.accessibilityOmittedNote)
        }

        if let selectedText, !selectedText.isEmpty {
            lines.append("")
            lines.append("Selected text: [\(selectedText)]")
        } else if let focusedSummary {
            lines.append("")
            lines.append("The focused UI element is \(focusedSummary).")
        }

        return lines.joined(separator: "\n")
    }
}

public enum SnapshotTextStyle {
    case fullState
    case actionResult
}

enum SnapshotBuilder {
    @TaskLocal static var publishesElementNumbers = true

    /// Captures the observed window alone, with the same frame used by its AX context.
    static func localWindowImage(_ context: TargetedAX.WindowContext) -> CGImage? {
        guard let capture = WindowCapture.resolve(for: context.app.pid, exactWindowID: context.windowID),
              capture.bounds == context.windowBounds, let image = capture.image else { return nil }
        return image
    }

    static func build(
        for app: RunningAppDescriptor,
        textLimit: SnapshotTextLimit = .defaults,
        treeLimits: AccessibilityTreeLimits = .defaults,
        recoveryPolicy: SnapshotRecoveryPolicy = .allowActivation,
        observation: SnapshotObservationOptions = .defaults,
        windowID: CGWindowID? = nil
    ) throws -> AppSnapshot {
        try observation.validate()
        if let windowID {
            try requireUsableComputerUseSession()
            let context = try resolveTargetWindow(for: app, windowID: windowID)
            guard let capture = WindowCapture.resolve(
                for: app.pid, exactWindowID: windowID,
                capture: observation.includeScreenshot && !AppWindowPresence.isMinimized(context.windowElement)
            ), capture.bounds == context.windowBounds else {
                throw ComputerUseError.stateUnavailable("The requested window changed during observation. Read it again.")
            }
            let systemWide = AXUIElementCreateSystemWide()
            return buildAccessibilitySnapshot(
                app: app, appElement: context.appElement, rootElement: context.windowElement,
                windowTitle: stringValue(of: context.windowElement, attribute: kAXTitleAttribute),
                windowCapture: capture,
                focusedApplication: copyElement(systemWide, attribute: kAXFocusedApplicationAttribute),
                systemWide: systemWide, textLimit: textLimit, treeLimits: treeLimits,
                lazyWebAccessibility: appHasLazyWebAccessibility(bundleURL: app.runningApplication.bundleURL),
                observation: observation, scopeFocusToWindow: true
            )
        }
        // OPEN_COMPUTER_USE_BACKGROUND_ONLY=1: never raise, unhide or activate the app to read it.
        let recoveryPolicy: SnapshotRecoveryPolicy = backgroundOnlyMode() ? .readOnly : recoveryPolicy
        if app.name == FixtureBridge.appName, let fixtureState = try FixtureBridge.readState() {
            return buildFixtureSnapshot(app: app, state: fixtureState, observation: observation)
        }

        try requireUsableComputerUseSession()

        guard PermissionDiagnostics.accessibilityGranted else {
            throw ComputerUseError.permissionDenied("Accessibility permission is required. Run `open-computer-use doctor` and grant access to Open Computer Use.")
        }

        let appElement = AXUIElementCreateApplication(app.pid)
        let lazyWebAccessibility = observation.includeAX && (enableBestEffortAccessibilityModes(appElement)
            || appHasLazyWebAccessibility(bundleURL: app.runningApplication.bundleURL))
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApplication = copyElement(systemWide, attribute: kAXFocusedApplicationAttribute)
        var focusedWindow = preferredFocusedWindow(appElement: appElement, appPID: app.pid, focusedApplication: focusedApplication, systemWide: systemWide)
        if focusedWindow == nil,
           recoveryPolicy == .allowActivation,
           recoverVisibleWindow(for: app, appElement: appElement, preferredWindow: nil) {
            focusedApplication = copyElement(systemWide, attribute: kAXFocusedApplicationAttribute)
            focusedWindow = preferredFocusedWindow(appElement: appElement, appPID: app.pid, focusedApplication: focusedApplication, systemWide: systemWide)
        } else if focusedWindow == nil, let minimized = minimizedWindow(for: appElement) {
            // Read it where it is. Restoring it would put a window in front of the person.
            focusedWindow = minimized
        } else if focusedWindow == nil {
            // Nothing is raised or unhidden here, but a window the app is still creating (after `open`) is picked up.
            focusedWindow = awaitWindowWithoutActivation(appElement: appElement, appPID: app.pid)
        }

        var rootWindow: AXUIElement
        guard let resolvedFocusedWindow = focusedWindow else {
            // A launching app can also miss one answer: only a finished launch that misses twice is frozen.
            if app.runningApplication.isFinishedLaunching,
               !Self.appAnswersAccessibility(pid: app.pid),
               { Thread.sleep(forTimeInterval: 0.3); return !Self.appAnswersAccessibility(pid: app.pid) }() {
                throw ComputerUseError.stateUnavailable(Self.appNotRespondingMessage(name: app.runningApplication.localizedName))
            }
            throw ComputerUseError.stateUnavailable(computerUseNoWindowFoundMessage + FocusBorrow.retryHint(pid: app.pid))
        }
        rootWindow = resolvedFocusedWindow

        var windowTitle = stringValue(of: rootWindow, attribute: kAXTitleAttribute)
        // Bind the AX window to its CGWindowID directly when the SPI allows it, so
        // the tree, the capture and every element frame refer to the same window;
        // the title/area heuristics remain the fallback.
        let isMinimized = AppWindowPresence.isMinimized(rootWindow)
        var windowCapture = TimingLog.measure("snapshot.window_capture") {
            WindowCapture.resolve(for: app.pid, exactWindowID: SkyLightSPI.shared.windowID(for: rootWindow),
                                  capture: observation.includeScreenshot && !isMinimized)
                ?? WindowCapture.resolve(for: app.pid, titleHint: windowTitle, capture: observation.includeScreenshot)
        }
        if windowCapture == nil,
           recoveryPolicy == .allowActivation,
           recoverVisibleWindow(for: app, appElement: appElement, preferredWindow: rootWindow) {
            focusedApplication = copyElement(systemWide, attribute: kAXFocusedApplicationAttribute)
            if let recoveredWindow = preferredFocusedWindow(appElement: appElement, appPID: app.pid, focusedApplication: focusedApplication, systemWide: systemWide) {
                rootWindow = recoveredWindow
                windowTitle = stringValue(of: recoveredWindow, attribute: kAXTitleAttribute)
                windowCapture = WindowCapture.resolve(for: app.pid, exactWindowID: SkyLightSPI.shared.windowID(for: recoveredWindow), capture: observation.includeScreenshot)
                    ?? WindowCapture.resolve(for: app.pid, titleHint: windowTitle, capture: observation.includeScreenshot)
            }
        }

        guard let windowCapture else {
            throw ComputerUseError.stateUnavailable(computerUseNoWindowFoundMessage + FocusBorrow.retryHint(pid: app.pid))
        }

        return buildAccessibilitySnapshot(
            app: app,
            appElement: appElement,
            rootElement: rootWindow,
            windowTitle: windowTitle,
            windowCapture: windowCapture,
            focusedApplication: focusedApplication,
            systemWide: systemWide,
            textLimit: textLimit,
            treeLimits: treeLimits,
            lazyWebAccessibility: lazyWebAccessibility,
            observation: observation
        )
    }

    private static func buildAccessibilitySnapshot(
        app: RunningAppDescriptor,
        appElement: AXUIElement,
        rootElement: AXUIElement,
        windowTitle: String?,
        windowCapture: WindowCapture,
        focusedApplication: AXUIElement?,
        systemWide: AXUIElement,
        textLimit: SnapshotTextLimit,
        treeLimits: AccessibilityTreeLimits,
        lazyWebAccessibility: Bool,
        observation: SnapshotObservationOptions,
        scopeFocusToWindow: Bool = false
    ) -> AppSnapshot {
        let windowBounds = windowCapture.bounds
        let isMinimized = AppWindowPresence.isMinimized(rootElement)
        let appIdentity = TargetedAppIdentity(app: app)
        func bindWindow() -> NativeWindowObservation? {
            guard !app.runningApplication.isTerminated,
                  SkyLightSPI.shared.windowID(for: rootElement) == windowCapture.windowID else { return nil }
            return NativeWindowObservation(id: windowCapture.windowID, app: appIdentity)
        }
        // The image is already captured; encoding it is pure CPU work, so it runs beside the
        // tree walk instead of in front of it.
        let encoding = ScreenshotEncodingJob(
            observation.includeScreenshot ? windowCapture : nil,
            concurrent: observation.includeAX
        )
        guard observation.includeAX else {
            let screenshot = encoding.result()
            let screenshotData = screenshot.data
            return AppSnapshot(app: app, windowTitle: windowTitle, windowBounds: windowBounds,
                               targetWindowID: windowCapture.windowID, targetWindowLayer: windowCapture.layer,
                               screenshotData: screenshotData, mode: .accessibility, treeLines: [],
                               focusedSummary: nil, focusedElement: nil, selectedText: nil,
                               windowElement: rootElement, elements: [:], screenshotNote: screenshot.note,
                               observation: observation, nativeWindow: bindWindow())
        }
        let appFocus = preferredFocusedElement(appElement: appElement, appPID: app.pid, focusedApplication: focusedApplication, systemWide: systemWide)
        let focusedElement = appFocus.flatMap { element in
            !scopeFocusToWindow || belongsToWindow(element, window: rootElement) ? element : nil
        }
        let selectedText = focusedElement.flatMap { copySelectedText($0, textLimit: textLimit) }
        var context = RenderContext(
            windowBounds: windowBounds,
            focusedElement: focusedElement,
            textLimit: textLimit,
            treeLimits: treeLimits
        )

        let numbering = publishesElementNumbers && ElementNumbering.isEnabled ? ElementNumbering.forApp(pid: app.pid) : nil
        context.numbering = numbering
        numbering?.beginSnapshot()
        var renderer = TreeRenderer(context: context)
        // Timed here so the shared profile learns this app's AX latency (the tree read is the AX work).
        let walkStart = TimingLog.now()
        TimingLog.measure("snapshot.tree_walk") { AXSnapshotReadCache.withSnapshot { renderer.render(rootElement) } }
        AppTiming.shared.record(app: AppTiming.key(pid: app.pid), axLatencyMs: (TimingLog.now() - walkStart) * 1000)

        // Pin the window's visible state (WindowServer occlusion notifications
        // off) so covering it or moving it to another Space later does not hide
        // its content. Only possible while it is currently unoccluded.
        let pinned = !isMinimized && WindowOcclusionKeepAlive.shared.keepVisible(windowID: windowCapture.windowID, bounds: windowBounds)

        // Engines that accept AXManualAccessibility build their web tree lazily
        // and drop it while hidden. Re-walk briefly while the window is visible;
        // when it is hidden, say so instead of waiting. Remember per-(pid, windowID)
        // misses for 30 s so apps like Spotify/CEF that accept AXManualAccessibility
        // without exposing an AXWebArea do not stall every subsequent read.
        var occlusionNote: String?
        if isMinimized {
            occlusionNote = AppWindowPresence.minimizedNote
        } else if lazyWebAccessibility, !renderer.hasWebArea {
            if pinned {
                if !LazyWebAreaProbeCache.recentlyMissed(pid: app.pid, windowID: windowCapture.windowID) {
                    refreshLazyWebArea(timeout: 1.2, interval: 0.05, probe: { shallowWebAreaIsPresent(in: rootElement) }) {
                        numbering?.beginSnapshot()
                        renderer = TreeRenderer(context: context)
                        TimingLog.measure("snapshot.tree_walk") { AXSnapshotReadCache.withSnapshot { renderer.render(rootElement) } }
                    }
                    LazyWebAreaProbeCache.record(pid: app.pid, windowID: windowCapture.windowID, foundWebArea: renderer.hasWebArea)
                }
            } else {
                var note = "Note: this window is covered or on another Space, so the app hides its web content and it is not in the tree. Bring the window into view once (covering it afterwards keeps working)."
                if VirtualDisplayConfig.current.enabled {
                    note += " Alternatively, call get_app_state with window_placement=agent_display to park it on the agent's own display."
                }
                occlusionNote = note
            }
        } else if renderer.hasWebArea {
            LazyWebAreaProbeCache.record(pid: app.pid, windowID: windowCapture.windowID, foundWebArea: true)
        }

        // The menu bar is appended for display, but its elements belong to the app, not the window.
        let refIndexes = observation.includeRefs ? renderer.records.values.compactMap { record -> Int? in
            guard !record.isSyntheticText, record.element != nil, record.identity?.role != nil else { return nil }
            return record.index
        } : []
        observation.readMenuBar {
            if let menuBar = copyElement(appElement, attribute: kAXMenuBarAttribute), !CFEqual(menuBar, rootElement) {
                TimingLog.measure("snapshot.menu_tree_walk") {
                    AXSnapshotReadCache.withSnapshot { renderer.render(menuBar) }
                }
            }
        }

        numbering?.endSnapshot(windowID: windowCapture.windowID)
        var treeLines = renderer.lines
        if let occlusionNote {
            treeLines.append(occlusionNote)
        }
        let screenshot = encoding.result()
        let screenshotData = screenshot.data
        let nativeWindow = bindWindow()
        let elementRefs = nativeWindow?.app.launchedAt != nil && !refIndexes.isEmpty
            ? NativeSnapshotRefs(elementIndexes: refIndexes) : nil

        return AppSnapshot(
            app: app,
            windowTitle: windowTitle,
            windowBounds: windowBounds,
            targetWindowID: windowCapture.windowID,
            targetWindowLayer: windowCapture.layer,
            screenshotData: screenshotData,
            mode: .accessibility,
            treeLines: treeLines,
            focusedSummary: renderer.focusedSummary,
            focusedElement: focusedElement,
            selectedText: selectedText,
            windowElement: rootElement,
            elements: renderer.records,
            screenshotNote: screenshot.note,
            observation: observation,
            numberingHighWater: numbering?.highWater,
            isMinimized: isMinimized,
            nativeWindow: nativeWindow,
            elementRefs: elementRefs
        )
    }

    /// How long a read waits for a window that is still appearing (a just-launched app), without changing its visibility.
    static let windowAppearanceWait: TimeInterval = 1.0

    private static func awaitWindowWithoutActivation(appElement: AXUIElement, appPID: pid_t) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        let deadline = Date().addingTimeInterval(windowAppearanceWait)
        while true {
            let focusedApplication = copyElement(systemWide, attribute: kAXFocusedApplicationAttribute)
            if let window = preferredFocusedWindow(appElement: appElement, appPID: appPID, focusedApplication: focusedApplication, systemWide: systemWide) {
                return window
            }
            guard Date() < deadline else { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private static func recoverVisibleWindow(for app: RunningAppDescriptor, appElement: AXUIElement, preferredWindow: AXUIElement?) -> Bool {
        // Recovery unhides, activates and raises the app, which takes focus from the user and is not handed back.
        // Only an app that is borrowed (a batch with foreground: true) or already in front may be changed here.
        guard FocusBorrow.isBorrowed(pid: app.pid) || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid else {
            return false
        }
        var recovered = false

        if let runningApplication = NSRunningApplication(processIdentifier: app.pid) {
            recovered = runningApplication.unhide() || recovered
            recovered = runningApplication.activate(options: [.activateAllWindows]) || recovered
        }

        if let bundleIdentifier = app.bundleIdentifier {
            recovered = openBundleIdentifier(bundleIdentifier) || recovered
        }

        if let window = preferredWindow ?? firstAnyWindow(for: appElement) {
            recovered = unminimize(window) || recovered
            recovered = raise(window) || recovered
            recovered = setBoolAttribute(named: kAXMainAttribute as String, on: window) || recovered
            recovered = setBoolAttribute(named: kAXFocusedAttribute as String, on: window) || recovered
        }

        if recovered {
            // Wait for the window to finish appearing (frame-driven, capped at the old fixed delay).
            if WindowSettle.enabled, let window = preferredWindow ?? firstAnyWindow(for: appElement),
               let windowID = SkyLightSPI.shared.windowID(for: window),
               !LockedUseActionScope.requiresScreenCaptureKit {
                WindowSettle.waitUntilStill(floor: 0.1, cap: windowVisibilityRecoveryDelay) {
                    SkyLightSPI.shared.hardwareCaptureWindow(windowID).flatMap(WindowSettle.fingerprint(of:))
                }
            } else {
                Thread.sleep(forTimeInterval: windowVisibilityRecoveryDelay)
            }
        }

        return recovered
    }

    private static func openBundleIdentifier(_ bundleIdentifier: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-b", bundleIdentifier]
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func firstWindow(for appElement: AXUIElement) -> AXUIElement? {
        guard let windows = copyArray(appElement, attribute: kAXWindowsAttribute) else {
            return nil
        }

        return windows.first(where: isUsableWindowElement(_:))
    }

    /// The app's first minimized window, only when it has no other window to read.
    static func minimizedWindow(for appElement: AXUIElement) -> AXUIElement? {
        let windows = (copyArray(appElement, attribute: kAXWindowsAttribute) ?? []).filter {
            isSnapshotRootRole(stringValue(of: $0, attribute: kAXRoleAttribute))
        }
        guard !windows.contains(where: { !AppWindowPresence.isMinimized($0) }) else { return nil }
        return windows.first
    }

    private static func firstAnyWindow(for appElement: AXUIElement) -> AXUIElement? {
        copyElement(appElement, attribute: kAXFocusedWindowAttribute)
            ?? copyArray(appElement, attribute: kAXWindowsAttribute)?.first(where: { stringValue(of: $0, attribute: kAXRoleAttribute) == kAXWindowRole as String })
    }

    private static func unminimize(_ window: AXUIElement) -> Bool {
        guard boolValue(of: window, attribute: kAXMinimizedAttribute) == true else {
            return false
        }

        return AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
    }

    private static func raise(_ window: AXUIElement) -> Bool {
        guard copyActions(window)?.contains(where: { $0.caseInsensitiveCompare(kAXRaiseAction as String) == .orderedSame }) == true else {
            return false
        }

        return AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
    }

    private static func setBoolAttribute(named attribute: String, on element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, attribute as CFString, kCFBooleanTrue) == .success
    }

    private static func preferredFocusedWindow(appElement: AXUIElement, appPID: pid_t, focusedApplication: AXUIElement?, systemWide: AXUIElement) -> AXUIElement? {
        if let focusedApplication, pid(of: focusedApplication) == appPID {
            return usableWindowElement(from: copyElement(systemWide, attribute: kAXFocusedWindowAttribute))
                ?? usableWindowElement(from: copyElement(focusedApplication, attribute: kAXFocusedWindowAttribute))
                ?? firstWindow(for: focusedApplication)
                ?? usableWindowElement(from: copyElement(appElement, attribute: kAXFocusedWindowAttribute))
                ?? firstWindow(for: appElement)
        }

        return usableWindowElement(from: copyElement(appElement, attribute: kAXFocusedWindowAttribute)) ?? firstWindow(for: appElement)
    }

    private static func usableWindowElement(from element: AXUIElement?) -> AXUIElement? {
        guard let element, isUsableWindowElement(element) else {
            return nil
        }

        return element
    }

    static func isUsableWindowElement(_ element: AXUIElement) -> Bool {
        isSnapshotRootRole(stringValue(of: element, attribute: kAXRoleAttribute))
            && boolValue(of: element, attribute: kAXMinimizedAttribute) != true
    }

    /// Strict background sends nothing but accessibility actions, which reach a minimized window too.
    static func acceptsActionWindow(_ element: AXUIElement) -> Bool {
        isUsableWindowElement(element)
            || (StrictBackground.enabled() && isSnapshotRootRole(stringValue(of: element, attribute: kAXRoleAttribute)))
    }

    private static func preferredFocusedElement(appElement: AXUIElement, appPID: pid_t, focusedApplication: AXUIElement?, systemWide: AXUIElement) -> AXUIElement? {
        if let focusedApplication, pid(of: focusedApplication) == appPID {
            return copyElement(systemWide, attribute: kAXFocusedUIElementAttribute)
                ?? copyElement(focusedApplication, attribute: kAXFocusedUIElementAttribute)
                ?? copyElement(appElement, attribute: kAXFocusedUIElementAttribute)
        }

        return copyElement(appElement, attribute: kAXFocusedUIElementAttribute)
    }

    static func buildFixtureSnapshot(app: RunningAppDescriptor, state: FixtureAppState,
                                     observation: SnapshotObservationOptions = .defaults) -> AppSnapshot {
        var lines: [String] = []

        var records: [Int: ElementRecord] = [:]
        let focusedIdentifier = state.focusedIdentifier
        var focusedSummary: String?

        for element in (observation.includeAX ? state.elements.sorted(by: { $0.index < $1.index }) : []) {
            let titleSegment = element.title.map { " \($0)" } ?? ""
            let valueSegment = element.value.map { " Value: \($0)" } ?? ""
            let actionsSegment = element.actions.isEmpty ? "" : " Secondary Actions: \(element.actions.joined(separator: ", "))"
            let focusSegment = focusedIdentifier == element.identifier ? " (focused)" : ""
            lines.append("\(String(repeating: "    ", count: element.index == 0 ? 0 : 1))\(element.index) \(element.role)\(titleSegment)\(focusSegment) ID: \(element.identifier)\(valueSegment)\(actionsSegment) Frame: \(element.frame.cgRect.renderedLocalFrame)")

            let record = ElementRecord(
                index: element.index,
                identifier: element.identifier,
                element: nil,
                localFrame: element.frame.cgRect,
                role: element.role,
                title: element.title,
                value: element.value,
                rawActions: element.actions,
                prettyActions: element.actions,
                completionField: HandoffTool.fieldRoles.contains(element.role)
                    ? element.title.map { DoneCheck.Field(label: $0, value: element.value) } : nil
            )
            records[element.index] = record

            if focusedIdentifier == element.identifier {
                focusedSummary = "\(element.index) \(element.role)"
            }
        }

        return AppSnapshot(
            app: app,
            windowTitle: state.windowTitle,
            windowBounds: state.windowBounds.cgRect,
            targetWindowID: nil,
            targetWindowLayer: nil,
            screenshotData: nil,
            mode: .fixture,
            treeLines: lines,
            focusedSummary: focusedSummary,
            focusedElement: nil,
            selectedText: observation.includeAX ? state.selectedText : nil,
            windowElement: nil,
            elements: records,
            screenshotNote: observation.includeScreenshot ? nil : SnapshotObservationOptions.screenshotOmittedNote,
            observation: observation
        )
    }
}

/// A sheet (an open/save panel, a "Leave site?" prompt) is the app's focused
/// window while it blocks the window under it, so it roots the snapshot itself:
/// the tree, the screenshot and the input target then all come from the sheet,
/// also in apps whose own window tree leaves the sheet out (Firefox).
func isSnapshotRootRole(_ role: String?) -> Bool {
    role == kAXWindowRole as String || role == kAXSheetRole as String
}

/// Per-PID cache for `enableBestEffortAccessibilityModes` so we do not re-write
/// `AXManualAccessibility` / `AXEnhancedUserInterface` on every snapshot read.
private enum AccessibilityModeCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var manualAcceptedByPID: [pid_t: (accepted: Bool, launched: Date?)] = [:]

    static func cached(pid: pid_t) -> Bool? {
        guard pid > 0 else { return nil }
        guard let entry = lock.withLock({ manualAcceptedByPID[pid] }) else { return nil }
        // A process id is reused after an app quits. The new app has not been asked yet.
        return entry.launched == launchDate(pid) ? entry.accepted : nil
    }

    static func record(pid: pid_t, accepted: Bool) {
        guard pid > 0 else { return }
        let launched = launchDate(pid)
        lock.withLock {
            if manualAcceptedByPID.count >= 64 { manualAcceptedByPID.removeAll() }
            manualAcceptedByPID[pid] = (accepted, launched)
        }
    }

    private static func launchDate(_ pid: pid_t) -> Date? {
        NSRunningApplication(processIdentifier: pid)?.launchDate
    }
}

func accessibilityModeAnswerIsFinal(_ answer: AXError) -> Bool {
    answer != .cannotComplete
}

/// Returns `true` when the app accepts `AXManualAccessibility`, i.e. it builds
/// its (web) accessibility tree lazily on request. Native AppKit apps report
/// the attribute as unsupported, which is the app-agnostic signal used instead
/// of bundle-identifier lists.
@discardableResult
private func enableBestEffortAccessibilityModes(_ appElement: AXUIElement) -> Bool {
    let targetPID = pid(of: appElement)
    if let cached = AccessibilityModeCache.cached(pid: targetPID) {
        return cached
    }
    // Chromium/Electron apps may withhold parts of their AX tree until manual
    // accessibility is enabled. These private attributes are best-effort and
    // harmlessly fail on apps that do not support them.
    let manual = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    // Chrome builds a fresh page's tree as soon as the app element's role is read right after the flags; otherwise
    // the page shows about 2 s later, whatever else is read first. Chrome rejects AXManualAccessibility, so the read
    // can't depend on that write succeeding.
    _ = stringValue(of: appElement, attribute: kAXRoleAttribute)
    let accepted = manual == .success
    // A busy app that did not answer has not refused: ask it again at the next read.
    if accessibilityModeAnswerIsFinal(manual) { AccessibilityModeCache.record(pid: targetPID, accepted: accepted) }
    return accepted
}

struct WindowCapture {
    let windowID: CGWindowID
    let layer: Int
    let bounds: CGRect
    let image: CGImage?
    var imageConfig = ImageCaptureConfig.defaults

    /// Exact binding: the window the AX tree was walked from.
    static func resolve(for pid: pid_t, exactWindowID: CGWindowID?, capture: Bool = true) -> WindowCapture? {
        guard let exactWindowID else { return nil }

        func resolve(_ options: CGWindowListOption, relativeTo id: CGWindowID) -> WindowCapture? {
            guard let infoList = CGWindowListCopyWindowInfo(options, id) as? [[String: Any]] else { return nil }
            for info in infoList {
                guard
                    let number = info[kCGWindowNumber as String] as? NSNumber, number.uint32Value == exactWindowID,
                    let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                    let layer = info[kCGWindowLayer as String] as? Int,
                    let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                    let bounds = CGRect(dictionaryRepresentation: boundsDictionary), WindowCaptureGeometry.isValid(bounds)
                else {
                    continue
                }
                let config = capture ? ImageCaptureConfig.current : .defaults
                return WindowCapture(windowID: exactWindowID, layer: layer, bounds: bounds, image: capture ? captureImage(windowID: exactWindowID, bounds: bounds, config: config) : nil, imageConfig: config)
            }
            return nil
        }

        // Rechecking a pinned window normally needs just that compositor row.
        // Fall back to the full list if the narrow read cannot confirm it.
        return resolve(.optionIncludingWindow, relativeTo: exactWindowID)
            ?? resolve(.optionAll, relativeTo: kCGNullWindowID)
    }

    static func resolve(for pid: pid_t, titleHint: String?, capture: Bool = true) -> WindowCapture? {
        // On-screen windows first (front-to-back order is meaningful there);
        // fall back to every window of the pid so a window on another Space
        // still resolves instead of triggering the activate-and-raise recovery.
        resolve(for: pid, titleHint: titleHint, options: [.optionOnScreenOnly], capture: capture)
            ?? resolve(for: pid, titleHint: titleHint, options: [.optionAll], capture: capture)
    }

    private static func resolve(for pid: pid_t, titleHint: String?, options: CGWindowListOption, capture: Bool) -> WindowCapture? {
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        let candidates = infoList.enumerated().compactMap { offset, info -> WindowCaptureCandidate? in
            guard
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                ownerPID == pid,
                let number = info[kCGWindowNumber as String] as? NSNumber,
                let layer = info[kCGWindowLayer as String] as? Int,
                let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                WindowCaptureGeometry.isValid(bounds),
                let area = Int(exactly: (bounds.width * bounds.height).rounded(.towardZero))
            else {
                return nil
            }

            let title = info[kCGWindowName as String] as? String
            return WindowCaptureCandidate(
                windowID: CGWindowID(number.uint32Value),
                layer: layer,
                bounds: bounds,
                title: title,
                area: area,
                frontToBackIndex: offset
            )
        }

        guard let best = preferredWindowCaptureCandidate(candidates, titleHint: titleHint) else {
            return nil
        }

        let config = capture ? ImageCaptureConfig.current : .defaults
        let image = capture ? captureImage(windowID: best.windowID, bounds: best.bounds, config: config) : nil

        return WindowCapture(windowID: best.windowID, layer: best.layer, bounds: best.bounds, image: image, imageConfig: config)
    }

    /// WindowServer's hardware window capture first (any Space, covered or not,
    /// ~10-40ms), ScreenCaptureKit when it is unavailable or when the window is
    /// partially off-screen or spans displays: the hardware path only yields the
    /// on-screen part, which would silently shift every screenshot coordinate.
    private static func captureImage(windowID: CGWindowID, bounds: CGRect, config: ImageCaptureConfig) -> CGImage? {
        WindowCaptureGeometry.capture(
            bounds: bounds, displayBounds: WindowCaptureGeometry.activeDisplayBounds(),
            hardware: {
                guard !LockedUseActionScope.requiresScreenCaptureKit else { return nil }
                return TimingLog.measure("snapshot.capture_hw") { SkyLightSPI.shared.hardwareCaptureWindow(windowID) }
            },
            fullWindow: {
                TimingLog.measure("snapshot.capture_sck") {
                    captureImageWithScreenCaptureKit(windowID: windowID, bounds: bounds, config: config)
                }
            }
        )
    }

    private static func captureImageWithScreenCaptureKit(windowID: CGWindowID, bounds: CGRect, config: ImageCaptureConfig) -> CGImage? {
        try? BlockingAsyncBridge.run(timeout: config.captureTimeout) {
            let shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let window = shareableContent.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }

            let configuration = SCStreamConfiguration()
            let scaleFactor = bestEffortScaleFactor(for: bounds)
            // 出屏窗口的 SCWindow.frame 仍是完整几何，但以 CG bounds 为准可和坐标映射保持同一来源。
            guard let width = Int(exactly: ceil(bounds.width * scaleFactor)),
                  let height = Int(exactly: ceil(bounds.height * scaleFactor)),
                  width > 0, height > 0 else { return nil }
            configuration.width = width
            configuration.height = height
            configuration.showsCursor = false
            configuration.scalesToFit = false
            configuration.ignoreShadowsSingleWindow = true

            let filter = SCContentFilter(desktopIndependentWindow: window)
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
    }

    private static func bestEffortScaleFactor(for bounds: CGRect) -> CGFloat {
        NSScreen.screens.first(where: { $0.frame.intersects(bounds) })?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 1
    }

    func screenshotResult() -> ScreenshotEncodingResult {
        guard let image else { return ScreenshotEncodingResult(data: nil, note: nil) }
        return TimingLog.measure("snapshot.screenshot_encode") {
            encodeScreenshot(for: image, config: imageConfig)
        }
    }

}

/// Encodes a captured window image, optionally on another thread, and hands the result back once.
private final class ScreenshotEncodingJob: @unchecked Sendable {
    private let capture: WindowCapture?
    private let group = DispatchGroup()
    private var encoded: ScreenshotEncodingResult?

    init(_ capture: WindowCapture?, concurrent: Bool) {
        self.capture = capture
        guard let capture, concurrent else { return }
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
            encoded = capture.screenshotResult()
        }
    }

    func result() -> ScreenshotEncodingResult {
        guard let capture else {
            return ScreenshotEncodingResult(data: nil, note: SnapshotObservationOptions.screenshotOmittedNote)
        }
        group.wait()
        if let encoded { return encoded }
        let result = capture.screenshotResult()
        encoded = result
        return result
    }
}

struct WindowCaptureCandidate {
    let windowID: CGWindowID
    let layer: Int
    let bounds: CGRect
    let title: String?
    let area: Int
    let frontToBackIndex: Int
}

func preferredWindowCaptureCandidate(_ candidates: [WindowCaptureCandidate], titleHint: String?) -> WindowCaptureCandidate? {
    let usable = candidates
        .filter { $0.layer == 0 && $0.area >= 20_000 }
        .sorted { lhs, rhs in
            lhs.frontToBackIndex < rhs.frontToBackIndex
        }

    guard !usable.isEmpty else {
        return candidates.sorted { lhs, rhs in
            lhs.area > rhs.area
        }.first
    }

    guard let titleHint, !titleHint.isEmpty,
          let hinted = usable.first(where: { $0.title == titleHint })
    else {
        return usable.first
    }

    guard let frontmost = usable.first else {
        return hinted
    }

    if frontmost.windowID != hinted.windowID,
       frontmost.bounds.intersects(hinted.bounds)
    {
        return frontmost
    }

    return hinted
}

func boundedScreenshotPNGData(
    for image: CGImage,
    maxDimension: CGFloat = screenshotResultMaxDimension
) -> Data? {
    boundedScreenshotData(for: image, config: ImageCaptureConfig(
        discardBelowPixelCount: 0, maxDimension: maxDimension
    ))
}

struct ScreenshotEncodingResult {
    let data: Data?
    let note: String?
}

func boundedScreenshotData(for image: CGImage, config: ImageCaptureConfig) -> Data? {
    encodeScreenshot(for: image, config: config).data
}

func encodeScreenshot(for image: CGImage, config: ImageCaptureConfig) -> ScreenshotEncodingResult {
    func omitted(_ reason: String) -> ScreenshotEncodingResult { .init(data: nil, note: "Screenshot omitted: " + reason) }
    guard image.width > 0, image.height > 0 else { return omitted("invalid dimensions") }
    guard config.maxDimension.map({ $0.isFinite && $0 >= 1 && $0.rounded(.down) == $0 }) ?? true else {
        return omitted("invalid image configuration")
    }
    func isTiny(_ width: Int, _ height: Int) -> Bool {
        Double(width) * Double(height) < Double(config.discardBelowPixelCount)
    }
    if isTiny(image.width, image.height) {
        return omitted("\(image.width)×\(image.height) has fewer than \(config.discardBelowPixelCount) pixels")
    }
    let longEdge = CGFloat(max(image.width, image.height))
    if let maximum = config.maxDimension, longEdge > maximum, !config.scaleDownAfterMaxSize {
        return omitted("long edge \(Int(longEdge)) exceeds maxLongEdgePixels \(Int(maximum)); scaleDownAfterMaxSize is false")
    }
    func encode(_ image: CGImage) -> Data? {
        switch config.format {
        case "png": return pngData(for: image)
        case "webp": return losslessWebPData(for: image)
        case "jpg", "jpeg": return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: config.jpegQuality])
        default: return nil
        }
    }
    let scale = min(1, (config.maxDimension ?? longEdge) / longEdge)
    let width = max(1, Int((CGFloat(image.width) * scale).rounded(.down)))
    let height = max(1, Int((CGFloat(image.height) * scale).rounded(.down)))
    if isTiny(width, height) {
        return omitted("resizing would fall below discardBelowPixelCount \(config.discardBelowPixelCount)")
    }
    guard let resized = scale == 1 ? image : resizedCGImage(image, scale: scale),
          let data = encode(resized) else { return omitted("\(config.format) encoding failed") }
    return .init(data: data, note: nil)
}

private func pngData(for image: CGImage) -> Data? {
    let bitmap = NSBitmapImageRep(cgImage: image)
    return bitmap.representation(using: .png, properties: [:])
}

private func resizedCGImage(_ image: CGImage, scale: CGFloat) -> CGImage? {
    let width = max(1, Int((CGFloat(image.width) * scale).rounded(.down)))
    let height = max(1, Int((CGFloat(image.height) * scale).rounded(.down)))
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        return nil
    }

    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
}

private final class AsyncResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

enum BlockingAsyncBridge {
    static func run<T>(timeout: TimeInterval? = nil, _ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = AsyncResultBox<T>()

        let task = Task.detached {
            do {
                resultBox.result = .success(try await operation())
            } catch {
                resultBox.result = .failure(error)
            }

            semaphore.signal()
        }

        guard waitForSignal(semaphore, timeout: timeout) else {
            task.cancel()
            throw ComputerUseError.message("ScreenCaptureKit screenshot task timed out after \(timeout ?? 0) seconds.")
        }

        return try resultBox.result?.get() ?? {
            throw ComputerUseError.message("ScreenCaptureKit screenshot task finished without producing a result.")
        }()
    }

    private static func waitForSignal(_ semaphore: DispatchSemaphore, timeout: TimeInterval?) -> Bool {
        let deadline = timeout.map { DispatchTime.now() + $0 }
        while !RequestCancellation.requested {
            let now = DispatchTime.now()
            if let deadline, now >= deadline { return false }
            if Thread.isMainThread {
                if semaphore.wait(timeout: .now()) == .success { return true }
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            } else {
                let next = now + .milliseconds(50)
                if semaphore.wait(timeout: min(deadline ?? next, next)) == .success { return true }
            }
        }
        return false
    }
}

private struct RenderContext {
    let windowBounds: CGRect?
    let focusedElement: AXUIElement?
    let textLimit: SnapshotTextLimit
    let treeLimits: AccessibilityTreeLimits
    var compactText = AXTreeTextFormatting.compactByDefault
    var indentationStyle: AXTreeIndentationStyle = .current
    /// Stable element numbers; nil numbers the tree from 0 on every read (fixtures, tests).
    var numbering: ElementNumbering? = nil
}

// Runs the real renderer against a scoped, injected AX provider. The returned
// records let semantic fixtures verify the actual numeric action lookup targets.
func renderAXSemanticFixture(root: AXUIElement, focused: AXUIElement? = nil, limits: AccessibilityTreeLimits = .defaults,
                             compactText: Bool = false, indentationStyle: AXTreeIndentationStyle = .tab4) -> (lines: [String], records: [Int: ElementRecord]) {
    var renderer = TreeRenderer(context: RenderContext(windowBounds: .zero, focusedElement: focused,
        textLimit: .max, treeLimits: limits, compactText: compactText, indentationStyle: indentationStyle))
    renderer.render(root)
    return (renderer.lines, renderer.records)
}

private struct TraversalElementKey: Hashable {
    let element: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

private struct TreeRenderer {
    let context: RenderContext
    var hasWebArea = false
    var nextIndex = 0
    var lines: [String] = []
    var records: [Int: ElementRecord] = [:]
    private var stoppedEarly = false
    var focusedSummary: String?
    private var selected: Set<TraversalElementKey> = []
    private var rendered: Set<TraversalElementKey> = []
    private var plannedChildren: [TraversalElementKey: [AXUIElement]] = [:]

    init(context: RenderContext) {
        self.context = context
    }

    mutating func render(_ root: AXUIElement) {
        let truncated = plan(root)
        renderSelected(root)
        if truncated || stoppedEarly { lines.append("[Accessibility tree truncated: prioritized visible controls; some nodes were omitted.]") }
    }

    // Discover before rendering: a large early list cannot consume the output budget
    // before later dialog controls. Render the selected graph in its original order.
    private mutating func plan(_ root: AXUIElement) -> Bool {
        struct Work {
            let node: AXUIElement
            let depth: Int
            let inCollection: Bool
            let viewport: CGRect?
        }
        selected = []; plannedChildren = [:]
        let limit = max(0, context.treeLimits.maxNodeCount - nextIndex)
        let scanLimit = max(64, min(limit, 2500) * 4)
        var scanned = 0, truncated = false
        var queues = Array(repeating: [Work](), count: 5)
        var offsets = Array(repeating: 0, count: 5)
        var discovered: Set<TraversalElementKey> = []
        func enqueue(_ work: Work) {
            guard work.depth < context.treeLimits.maxDepth, scanned < scanLimit else { truncated = true; return }
            scanned += 1
            guard discovered.insert(.init(element: work.node)).inserted else { return }
            let role = stringValue(of: work.node, attribute: kAXRoleAttribute) ?? ""
            let frame = resolveLocalFrame(of: work.node, windowBounds: nil)
            let hidden = frame.map { frame in
                frame.width > 0 && frame.height > 0 && work.viewport.map { !$0.intersects(frame) } == true
            } ?? false
            let control = ["AXButton", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton", "AXMenuButton", "AXSlider"].contains(role)
                || context.focusedElement.map { CFEqual($0, work.node) } == true
            let collection = work.inCollection || usesRowsAsPrimaryRole(role) || role == "AXScrollArea"
            let rank = hidden ? 4 : collection ? (control ? 2 : 3) : control ? 0 : 1
            queues[rank].append(work)
        }
        let rootFrame = resolveLocalFrame(of: root, windowBounds: nil)
        enqueue(.init(node: root, depth: 0, inCollection: false, viewport: rootFrame))
        while selected.count < limit, !AXSnapshotReadCache.walkMustStop, let rank = queues.indices.first(where: { offsets[$0] < queues[$0].count }) {
            let work = queues[rank][offsets[rank]]; offsets[rank] += 1
            let key = TraversalElementKey(element: work.node)
            selected.insert(key)
            let role = stringValue(of: work.node, attribute: kAXRoleAttribute)
            let collection = work.inCollection || usesRowsAsPrimaryRole(role) || role == "AXScrollArea"
            var viewport = work.viewport
            if role == "AXScrollArea", let frame = resolveLocalFrame(of: work.node, windowBounds: nil), frame.width > 0, frame.height > 0 {
                viewport = viewport.map { $0.intersection(frame) } ?? frame
            }
            // Skip child discovery for menu bar items (closed menus) and guaranteed leaf roles
            // so ExtensionKit/AppKit apps do not pay 4x GetAttributeValueCount IPCs per leaf.
            if let role, role == kAXMenuBarItemRole as String || AXRoleIPCPolicy.leafRoles.contains(role) {
                plannedChildren[key] = []
                continue
            }
            let remaining = work.depth + 1 >= context.treeLimits.maxDepth ? 0 : max(0, scanLimit - scanned)
            let raw = rawChildren(of: work.node, limit: remaining, truncated: &truncated)
            // Duplicate and skipped entries still cost provider traversal work.
            scanned += raw.inspected - raw.children.count
            plannedChildren[key] = raw.children
            for child in raw.children { enqueue(.init(node: child, depth: work.depth + 1, inCollection: collection, viewport: viewport)) }
        }
        return truncated || queues.indices.contains { offsets[$0] < queues[$0].count }
    }

    private mutating func renderSelected(_ root: AXUIElement, depth: Int = 0, ancestors: [AXUIElement] = []) {
        guard !AXSnapshotReadCache.walkMustStop else { stoppedEarly = true; return }
        guard selected.contains(.init(element: root)), rendered.insert(.init(element: root)).inserted else { return }
        guard shouldContinueRendering(nextIndex: nextIndex, depth: depth, limits: context.treeLimits) else {
            return
        }

        guard !ancestors.contains(where: { CFEqual($0, root) }) else {
            return
        }
        let nextAncestors = ancestors + [root]

        let rawRole = stringValue(of: root, attribute: kAXRoleAttribute)
        let role = rawRole ?? "AXUnknown"
        if role == axWebAreaRole {
            hasWebArea = true
        }
        let subrole = stringValue(of: root, attribute: kAXSubroleAttribute)
        // The subrole is already known. Reading the process environment costs more, and this runs per element.
        if AXLabelAndStaleGuard.isWindowChromeButton(subrole: subrole),
           AXLabelAndStaleGuard.shouldSkipWindowChromeButtons() {
            return
        }
        let baseRoleText = roleDescription(of: root, role: role, subrole: subrole)
        let label = stringValue(of: root, attribute: kAXDescriptionAttribute)
            .map { sanitizeText($0, textLimit: context.textLimit) }
        let help = stringValue(of: root, attribute: kAXHelpAttribute)
            .map { sanitizeText($0, textLimit: context.textLimit) }
        let webAreaDepth = webAreaDepth(role: role, ancestors: ancestors)
        let value = AXRoleIPCPolicy.shouldReadAXValue(role: role, subrole: subrole, insideWebArea: webAreaDepth != nil)
            ? sanitizedValue(of: root, textLimit: context.textLimit)
            : nil
        let axIdentifier = displayIdentifier(stringValue(of: root, attribute: kAXIdentifierAttribute))
        let traits = summarizeTraits(of: root, role: role, hasValue: value != nil)
        let actions = AXRoleIPCPolicy.shouldReadActions(role: role, insideWebArea: webAreaDepth != nil)
            ? (copyActions(root) ?? [])
            : []
        let exposesPrimaryClickAction = hasPrimaryClickAction(actions)
        let prettyActions = meaningfulActions(actions, role: role)
        let placeholder = placeholderValue(of: root, textLimit: context.textLimit)
        let localFrame = resolveLocalFrame(of: root, windowBounds: context.windowBounds)
        let rowTexts = role == kAXRowRole as String ? flattenedRowTexts(of: root, textLimit: context.textLimit) : []
        let childElements = children(of: root)
        let hasActionableLinkDescendant =
            (role == kAXGroupRole as String || role == kAXUnknownRole as String)
            && exposesPrimaryClickAction
            && containsActionableLinkDescendant(
                in: childElements,
                textLimit: context.textLimit
            )
        let rendersCompactGenericActionTarget = shouldRenderCompactGenericActionTarget(
            role: role,
            hasPrimaryClickAction: exposesPrimaryClickAction,
            localFrame: localFrame,
            hasActionableLinkDescendant: hasActionableLinkDescendant
        )
        let genericTextSummary: String?
        if hasActionableLinkDescendant {
            genericTextSummary = nil
        } else {
            genericTextSummary = summarizedGenericText(
                of: root,
                role: role,
                childElements: childElements,
                textLimit: context.textLimit,
                minimumTextCount: rendersCompactGenericActionTarget ? 1 : 2
            )
        }
        let summaryImageChildren = genericTextSummary == nil ? [] : summaryImageDescendants(of: root)
        let rendersSummaryAsChildren = !rendersCompactGenericActionTarget
            && shouldRenderGenericTextSummaryAsChildren(
                genericTextSummary,
                summaryImageCount: summaryImageChildren.count
            )
        let title = preferredDisplayTitle(
            for: root,
            role: role,
            label: label,
            identifier: axIdentifier,
            explicitValue: value,
            rowTexts: rowTexts,
            textLimit: context.textLimit
        )
        let linkText = role == "AXLink" ? markdownLinkText(for: root, title: title, label: label, value: value, textLimit: context.textLimit) : nil
        let synthesizedTitle = (linkText ?? title) == nil
            ? AXLabelAndStaleGuard.synthesizeLabel(
                role: role,
                existingTitle: title,
                existingLabel: label,
                children: childElements
            )
            : nil
        let displayTitle = linkText ?? title ?? synthesizedTitle
        let inlineRowSummary = outlineRowSummary(for: root, role: role, selectedChildren: childElements)
        let hidesChildren = synthesizedTitle != nil || shouldSuppressChildren(
            role: role,
            title: displayTitle,
            label: label,
            help: help,
            value: value,
            identifier: axIdentifier,
            traits: traits,
            actions: prettyActions,
            children: childElements,
            genericTextSummary: genericTextSummary
        )
        let roleText = displayRoleText(
            baseRoleText: baseRoleText,
            role: role,
            title: displayTitle,
            label: label,
            suppressChildren: hidesChildren
        )

        if shouldElideNode(
            role: role,
            title: displayTitle,
            label: label,
            value: value,
            identifier: axIdentifier,
            traits: traits,
            actions: prettyActions,
            childCount: childElements.count,
            genericTextSummary: genericTextSummary,
            webAreaDepth: webAreaDepth,
            preservesCompactGenericActionTarget: rendersCompactGenericActionTarget
        ) {
            for child in childElements {
                renderSelected(child, depth: depth, ancestors: nextAncestors)
            }
            return
        }

        let index = context.numbering?.number(for: root, role: role) ?? nextIndex
        nextIndex += 1

        let displayedTraits = AXTreeTextFormatting.traitTokens(traits, compact: context.compactText)
        let traitsSegment = displayedTraits.isEmpty ? "" : " (\(displayedTraits.joined(separator: ", ")))"
        let titleSegment = displayTitle.map { " \($0)" } ?? ""
        let rowSummary = inlineRowSummary ?? (rendersSummaryAsChildren ? nil : genericTextSummary)
        let rowSummarySegment = rowSummary.map { " \($0)" } ?? ""
        let labelSegment = formattedLabelSegment(label, title: displayTitle, linkText: linkText, textLimit: context.textLimit)
        let helpSegment = {
            guard let help else {
                return ""
            }
            if help == displayTitle || help == label {
                return ""
            }
            return " Help: \(help)"
        }()
        let urlSegment = formattedURLSegment(for: root, title: displayTitle, label: label, textLimit: context.textLimit)
        let identifierSegment = displayIdentifierSegment(for: root, role: role, identifier: axIdentifier, title: displayTitle)
        let rawValueSegment = AXTreeTextFormatting.valueSegment(
            formattedValueSegment(for: root, roleText: roleText, title: displayTitle, value: value), compact: context.compactText)
        let valueSegment = formattedValueSegmentWithSeparator(
            rawValueSegment,
            precedingSegments: [labelSegment, helpSegment, urlSegment, identifierSegment]
        )
        let placeholderSegment = formattedPlaceholderSegment(
            placeholder,
            title: displayTitle,
            label: label,
            value: value,
            precedingSegments: [labelSegment, helpSegment, urlSegment, identifierSegment, valueSegment]
        )
        let frameSegment = rendersCompactGenericActionTarget
            ? localFrame.map { " Frame: \($0.renderedLocalFrame)" } ?? ""
            : ""
        let actionsPrefix = shouldCommaSeparateActions(
            title: displayTitle,
            inlineRowSummary: inlineRowSummary,
            genericTextSummary: genericTextSummary,
            segments: [labelSegment, helpSegment, urlSegment, identifierSegment, valueSegment, placeholderSegment]
        ) ? ", Secondary Actions: " : " Secondary Actions: "
        let actionsSegment = prettyActions.isEmpty ? "" : "\(actionsPrefix)\(prettyActions.joined(separator: ", "))"
        let renderedRoleText = rendersCompactGenericActionTarget ? "button" : AXTreeTextFormatting.role(roleText, compact: context.compactText)
        let linePrefix = renderedRoleText.isEmpty ? "\(index)" : "\(index) \(renderedRoleText)"

        let lineBody = "\(linePrefix)\(traitsSegment)\(titleSegment)\(rowSummarySegment)\(labelSegment)\(helpSegment)\(urlSegment)\(identifierSegment)\(valueSegment)\(placeholderSegment)\(frameSegment)"
        lines.append("\(AXTreeTextFormatting.indentation(depth, compact: context.compactText, style: context.indentationStyle))\(lineBody)\(actionsSegment)")

        let identity = ElementIdentity(
            role: rawRole, subrole: subrole,
            title: stringValue(of: root, attribute: kAXTitleAttribute),
            description: stringValue(of: root, attribute: kAXDescriptionAttribute),
            identifier: stringValue(of: root, attribute: kAXIdentifierAttribute),
            value: ElementIdentity.valueIsName.contains(role) ? stringValue(of: root, attribute: kAXValueAttribute) : nil
        )
        let completionField: DoneCheck.Field?
        if ComputerUseService.typingRoles.contains(SmartSteps.roleKey(role)), let name = identity.name {
            completionField = DoneCheck.Field(label: name, value: isSecureTextField(subrole: subrole)
                ? nil : attributeValue(of: root, attribute: kAXValueAttribute) as? String)
        } else if let name = identity.name, NativeControlState.numericRoles.contains(role),
                  let number = attributeValue(of: root, attribute: kAXValueAttribute) as? NSNumber, number.doubleValue.isFinite {
            completionField = .init(label: name, value: number.stringValue)
        } else {
            completionField = nil
        }
        let control = identity.name.flatMap { name -> NativeControlState? in
            guard NativeControlState.canRepresent(role) else { return nil }
            var state = NativeControlState.read(label: name, role: role, identifier: identity.identifier) {
                attributeValue(of: root, attribute: $0)
            }
            state.identity = .init(element: root)
            return state
        }

        let record = ElementRecord(
            index: index,
            identifier: axIdentifier,
            element: root,
            localFrame: localFrame,
            role: role,
            rawActions: actions,
            prettyActions: prettyActions,
            identity: identity,
            completionField: completionField,
            completionControl: control
        )
        records[index] = record

        if let focusedElement = context.focusedElement, CFEqual(focusedElement, root) {
            focusedSummary = lineBody
        }

        if role == kAXRowRole as String, boolValue(of: root, attribute: kAXSelectedAttribute) != true {
            for text in Array(rowTexts.dropFirst()) {
                lines.append(text)
            }
            return
        }

        if rendersSummaryAsChildren, let genericTextSummary {
            renderSyntheticText(genericTextSummary, representedBy: root, depth: depth + 1)
            for image in summaryImageChildren {
                renderSelected(image, depth: depth + 1, ancestors: nextAncestors)
            }
            return
        }

        if hidesChildren {
            return
        }

        for child in childElements {
            renderSelected(child, depth: depth + 1, ancestors: nextAncestors)
        }
    }

    private mutating func renderSyntheticText(_ text: String, representedBy element: AXUIElement, depth: Int) {
        guard shouldContinueRendering(nextIndex: nextIndex, depth: depth, limits: context.treeLimits) else {
            return
        }

        let index = context.numbering?.number(for: element, role: "AXSyntheticText") ?? nextIndex
        nextIndex += 1
        lines.append("\(AXTreeTextFormatting.indentation(depth, compact: context.compactText, style: context.indentationStyle))\(index) text \(text)")

        records[index] = ElementRecord(
            index: index,
            identifier: nil,
            element: element,
            localFrame: resolveLocalFrame(of: element, windowBounds: context.windowBounds),
            rawActions: [],
            prettyActions: [],
            isSyntheticText: true
        )
    }

    private func webAreaDepth(role: String, ancestors: [AXUIElement]) -> Int? {
        if role == axWebAreaRole {
            return 0
        }

        guard let webAreaIndex = ancestors.firstIndex(where: { ancestor in
            stringValue(of: ancestor, attribute: kAXRoleAttribute) == axWebAreaRole
        }) else {
            return nil
        }

        return ancestors.count - webAreaIndex
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        (plannedChildren[.init(element: element)] ?? []).filter { selected.contains(.init(element: $0)) }
    }

    private func rawChildren(of element: AXUIElement, limit: Int, truncated: inout Bool) -> (children: [AXUIElement], inspected: Int) {
        let role = stringValue(of: element, attribute: kAXRoleAttribute)
        // Scalar prefetch must not materialize an unbounded child array. Counts select the
        // traversal lane, then the provider receives only the remaining discovery budget.
        let reader = AXSnapshotReadCache.current ?? AXSnapshotReadCache(batch: { _ in [:] })
        let collection = usesRowsAsPrimaryRole(role) || usesVisibleChildrenAsPrimaryRole(role)
        let rowCount = collection ? reader.arrayCount(element, kAXRowsAttribute) : 0
        let visibleCount = collection ? reader.arrayCount(element, axVisibleChildrenAttribute) : 0
        if rowCount == nil || visibleCount == nil { truncated = true }
        let attributes = childTraversalAttributes(role: role, hasRows: (rowCount ?? 0) > 0,
                                                  hasVisibleChildren: (visibleCount ?? 0) > 0)
        var children: [AXUIElement] = []
        var inspected = 0
        var seen: Set<TraversalElementKey> = []
        for planned in attributes {
            let attribute = planned == kAXRowsAttribute
                ? rowsAttribute(rowCount: rowCount ?? 0) { reader.arrayCount(element, axVisibleRowsAttribute) } : planned
            if attribute != planned { truncated = true }
            let page = reader.array(element, attribute, limit: max(0, limit - inspected))
            if page.truncated { truncated = true }
            var source = page.values
            inspected += source.count
            // OCU Fast: keep only the on-screen rows of a list/table/outline (capped), as before the
            // upstream planner. Some apps (SwiftUI lists such as Calculator's history) report every row
            // as visible and answer AX slowly, so rendering hundreds of off-screen rows took 15-30 s.
            if planned == kAXRowsAttribute || (attribute == axVisibleChildrenAttribute && usesRowsAsPrimaryRole(role)) {
                source = visibleCollectionRows(in: source, parent: element)
                if source.count < page.values.count { truncated = true }
            }
            for child in source {
                guard seen.insert(.init(element: child)).inserted else { continue }
                if !shouldSkipChild(child, of: element) { children.append(child) }
            }
        }
        return (children, inspected)
    }

    private func containsActionableLinkDescendant(
        in elements: [AXUIElement],
        textLimit: SnapshotTextLimit,
        ancestors: [AXUIElement] = [],
        depth: Int = 0
    ) -> Bool {
        guard depth < 8 else {
            return false
        }

        for element in elements {
            guard !ancestors.contains(where: { CFEqual($0, element) }) else {
                continue
            }

            let role = stringValue(of: element, attribute: kAXRoleAttribute) ?? ""
            if role == "AXLink",
               let url = urlValue(of: element, attribute: kAXURLAttribute, textLimit: textLimit),
               !url.isEmpty
            {
                return true
            }

            if containsActionableLinkDescendant(
                in: children(of: element),
                textLimit: textLimit,
                ancestors: ancestors + [element],
                depth: depth + 1
            ) {
                return true
            }
        }

        return false
    }
}

private let contentsContainerRoles: Set<String> = [
    kAXScrollAreaRole as String,
    kAXSplitGroupRole as String,
    kAXTabGroupRole as String,
]

/// `AXRows` starts at the first row, so in a long list scrolled far down the read budget ends before the rows on
/// screen. A table that can name its visible rows is asked for those instead.
func rowsAttribute(rowCount: Int, visibleRowCount: () -> Int?) -> String {
    guard rowCount > maxCollectionRows, let visible = visibleRowCount(), visible > 0, visible < rowCount else {
        return kAXRowsAttribute
    }
    return axVisibleRowsAttribute
}

func childTraversalAttributes(role: String?, hasRows: Bool, hasVisibleChildren: Bool) -> [String] {
    if hasVisibleChildren && usesRowsAsPrimaryRole(role) { return [axVisibleChildrenAttribute] }
    if hasVisibleChildren && usesVisibleChildrenAsPrimaryRole(role) { return [axVisibleChildrenAttribute] }
    if hasRows && usesRowsAsPrimaryRole(role) { return [kAXRowsAttribute, axVisibleChildrenAttribute] }
    var attributes: [String] = [kAXChildrenAttribute]
    if let role {
        if usesRowsAsPrimaryRole(role) {
            attributes.append(kAXRowsAttribute)
            attributes.append(axVisibleChildrenAttribute)
        } else if usesVisibleChildrenAsPrimaryRole(role) {
            attributes.append(axVisibleChildrenAttribute)
        }
        if contentsContainerRoles.contains(role) {
            attributes.append(axContentsAttribute)
        }
    }
    return attributes
}

private func usesRowsAsPrimaryRole(_ role: String?) -> Bool {
    return [
        kAXOutlineRole as String,
        kAXListRole as String,
        kAXTableRole as String,
        "AXBrowser",
    ].contains(role)
}

private func usesVisibleChildrenAsPrimaryRole(_ role: String?) -> Bool {
    role == kAXListRole as String
}

private func shouldSkipChild(_ child: AXUIElement, of parent: AXUIElement) -> Bool {
    let parentRole = stringValue(of: parent, attribute: kAXRoleAttribute)
    guard parentRole == kAXMenuBarRole as String else {
        return false
    }

    return stringValue(of: child, attribute: kAXTitleAttribute) == "Apple"
}

func shouldContinueRendering(
    nextIndex: Int,
    depth: Int,
    limits: AccessibilityTreeLimits = .defaults
) -> Bool {
    nextIndex < limits.maxNodeCount && depth < limits.maxDepth
}

/// Roles whose `AXValue` is never writable via `kAXValueAttribute`.
private let nonSettableValueRoles: Set<String> = [
    kAXWindowRole as String,
    kAXApplicationRole as String,
    kAXScrollAreaRole as String,
    kAXSplitGroupRole as String,
    kAXToolbarRole as String,
    kAXMenuBarRole as String,
    kAXMenuBarItemRole as String,
    kAXMenuRole as String,
    kAXMenuItemRole as String,
    axWebAreaRole,
    "AXLayoutArea",
    kAXListRole as String,
    kAXTableRole as String,
    kAXOutlineRole as String,
    kAXRowRole as String,
    kAXColumnRole as String,
    kAXImageRole as String,
    kAXStaticTextRole as String,
    kAXButtonRole as String,
    "AXToolbarButton",
    "AXSeparator",
    "AXHeading",
    "AXLink",
    kAXBusyIndicatorRole as String,
    kAXProgressIndicatorRole as String,
    "AXLandmarkNavigation",
    "AXLandmarkMain",
    "AXLandmarkBanner",
    "AXLandmarkContentInfo",
    "AXLandmarkSearch",
    "AXLandmarkRegion",
    "AXLandmarkComplementary",
]

private func summarizeTraits(of element: AXUIElement, role: String? = nil, hasValue: Bool = true) -> [String] {
    var values: [String] = []

    if boolValue(of: element, attribute: kAXSelectedAttribute) == true {
        values.append("selected")
    }

    if boolValue(of: element, attribute: kAXExpandedAttribute) == true {
        values.append("expanded")
    }

    if boolValue(of: element, attribute: kAXEnabledAttribute) == false {
        values.append("disabled")
    }

    // An AXGroup with no AXValue is a layout container (e.g. HTML <div> in Electron/Chromium)
    // and never has a settable value; skipping isSettable avoids hundreds of Mach IPC calls.
    let skipGroupSettable = role == kAXGroupRole as String && !hasValue
    let mayHaveSettableValue = !skipGroupSettable && (role.map { !nonSettableValueRoles.contains($0) } ?? true)
    if mayHaveSettableValue, isSettable(of: element, attribute: kAXValueAttribute) {
        values.append("settable")
        if let valueType = valueTypeTrait(of: element) {
            values.append(valueType)
        }
    }

    return values
}

private func valueTypeTrait(of element: AXUIElement) -> String? {
    guard isSettable(of: element, attribute: kAXValueAttribute) else {
        return nil
    }

    guard let value = attributeValue(of: element, attribute: kAXValueAttribute) else {
        return nil
    }

    if CFGetTypeID(value) == CFStringGetTypeID() {
        return "string"
    }

    if value is NSNumber {
        if numericValueRepresentsBoolean(for: element, value: value) {
            return "boolean"
        }

        return "float"
    }

    return nil
}

private func copyElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
    guard let value = attributeValue(of: element, attribute: attribute),
          CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

private func copyArray(_ element: AXUIElement, attribute: String) -> [AXUIElement]? {
    attributeValue(of: element, attribute: attribute) as? [AXUIElement]
}

private func copyActions(_ element: AXUIElement) -> [String]? {
    if let cache = AXSnapshotReadCache.current { return cache.actionNames(element) }
    var actions: CFArray?
    let error = AXUIElementCopyActionNames(element, &actions)
    guard error == .success else {
        return nil
    }

    return actions as? [String]
}

/// A password field's value is never read. AppKit answers an empty string, which type_text took for the field's text
/// and replaced the whole password with the typed characters; an app that answers the text in clear would put the
/// secret into snapshots, query matches and logs.
func isSecureTextField(subrole: String?) -> Bool {
    subrole == kAXSecureTextFieldSubrole as String
}

private func attributeValue(of element: AXUIElement, attribute: String) -> CFTypeRef? {
    if let cache = AXSnapshotReadCache.current { return cache.value(element, attribute) }
    if attribute == kAXValueAttribute as String || attribute == kAXSelectedTextAttribute as String {
        var subrole: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        // Query/action paths do not enter the snapshot cache. A failed classification is
        // still not permission to fetch a possible password value on those paths.
        guard AXSnapshotReadCache.permitsTextRead(subroleError: error, subrole: subrole) else { return nil }
    }
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard error == .success else {
        return nil
    }

    return value
}

private func stringValue(of element: AXUIElement, attribute: String) -> String? {
    guard let value = attributeValue(of: element, attribute: attribute) else {
        return nil
    }

    if CFGetTypeID(value) == CFStringGetTypeID() {
        guard let string = value as? String else {
            return nil
        }

        return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : string
    }

    return nil
}

private func copySelectedText(_ element: AXUIElement, textLimit: SnapshotTextLimit = .defaults) -> String? {
    guard let value = stringValue(of: element, attribute: kAXSelectedTextAttribute) else {
        return nil
    }

    let sanitized = sanitizeText(value, textLimit: textLimit)
    return sanitized.isEmpty ? nil : sanitized
}

private func boolValue(of element: AXUIElement, attribute: String) -> Bool? {
    guard let value = attributeValue(of: element, attribute: attribute) else {
        return nil
    }

    return value as? Bool
}

private func pid(of element: AXUIElement) -> pid_t {
    var processIdentifier: pid_t = 0
    AXUIElementGetPid(element, &processIdentifier)
    return processIdentifier
}

private func isSettable(of element: AXUIElement, attribute: String) -> Bool {
    if let cache = AXSnapshotReadCache.current { return cache.isSettable(element, attribute) }
    var settable = DarwinBoolean(false)
    let error = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
    return error == .success && settable.boolValue
}

private func sanitizedValue(of element: AXUIElement, textLimit: SnapshotTextLimit = .defaults) -> String? {
    if let string = stringValue(of: element, attribute: kAXValueAttribute) {
        let sanitized = sanitizeText(string, textLimit: textLimit)
        return sanitized.isEmpty ? nil : sanitized
    }

    guard let value = attributeValue(of: element, attribute: kAXValueAttribute) else {
        return nil
    }

    if let number = value as? NSNumber {
        if numericValueRepresentsBoolean(for: element, value: value) {
            return number.boolValue ? "on" : "off"
        }

        return number.stringValue
    }

    return nil
}

private func placeholderValue(of element: AXUIElement, textLimit: SnapshotTextLimit = .defaults) -> String? {
    for attribute in ["AXPlaceholderValue", "AXPlaceholder"] {
        if let string = stringValue(of: element, attribute: attribute) {
            let sanitized = sanitizeText(string, textLimit: textLimit)
            if !sanitized.isEmpty {
                return sanitized
            }
        }
    }

    return nil
}

private func numericValueRepresentsBoolean(for element: AXUIElement, value: CFTypeRef) -> Bool {
    guard let number = value as? NSNumber else {
        return false
    }

    guard number == 0 || number == 1 else {
        return false
    }

    let role = stringValue(of: element, attribute: kAXRoleAttribute) ?? ""
    let roleText = roleDescription(
        of: element,
        role: role,
        subrole: stringValue(of: element, attribute: kAXSubroleAttribute)
    )

    return roleText == "tab"
        || role == kAXCheckBoxRole as String
        || role == kAXRadioButtonRole as String
}

private func preferredDisplayTitle(
    for element: AXUIElement,
    role: String,
    label: String?,
    identifier: String?,
    explicitValue: String?,
    rowTexts: [String],
    textLimit: SnapshotTextLimit = .defaults
) -> String? {
    if let title = stringValue(of: element, attribute: kAXTitleAttribute), !title.isEmpty {
        return sanitizeText(title, textLimit: textLimit)
    }

    if role == kAXRowRole as String {
        return rowTexts.first
    }

    if (role == kAXOutlineRole as String || role == kAXListRole as String), let identifier {
        return identifier
    }

    if (role == kAXButtonRole as String || role == kAXPopUpButtonRole as String), let label, !label.isEmpty {
        return sanitizeText(label, textLimit: textLimit)
    }

    if role == kAXImageRole as String, let label, !label.isEmpty {
        return sanitizeText(label, textLimit: textLimit)
    }

    if (role == kAXGroupRole as String || role == kAXUnknownRole as String || role == "AXWebArea"),
       let label,
       !label.isEmpty
    {
        return sanitizeText(label, textLimit: textLimit)
    }

    guard roleDescription(of: element, role: role, subrole: stringValue(of: element, attribute: kAXSubroleAttribute)) == "search text field" else {
        return nil
    }

    return explicitValue
}

private func markdownLinkText(
    for element: AXUIElement,
    title: String?,
    label: String?,
    value: String?,
    textLimit: SnapshotTextLimit = .defaults
) -> String? {
    guard let url = urlValue(of: element, attribute: kAXURLAttribute, textLimit: textLimit), !url.isEmpty else {
        return nil
    }

    let text = [label, title, value]
        .compactMap { candidate -> String? in
            guard let candidate else {
                return nil
            }
            let sanitized = sanitizeText(candidate, textLimit: textLimit)
            return sanitized.isEmpty ? nil : sanitized
        }
        .first

    guard let text else {
        return nil
    }

    return "[\(markdownEscapedLinkText(text))](\(url))"
}

private func markdownEscapedLinkText(_ text: String) -> String {
    text
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "[", with: "\\[")
        .replacingOccurrences(of: "]", with: "\\]")
}

private func outlineRowSummary(for element: AXUIElement, role: String, selectedChildren: [AXUIElement]) -> String? {
    guard role == kAXOutlineRole as String || role == kAXListRole as String else {
        return nil
    }

    // Use arrayCount instead of materializing all AXRows (up to 10,000 elements) just to count them.
    let totalRows: Int
    if let cache = AXSnapshotReadCache.current, let count = cache.arrayCount(element, kAXRowsAttribute) {
        totalRows = count
    } else {
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(element, kAXRowsAttribute as CFString, &count) == .success else {
            return nil
        }
        totalRows = count
    }
    guard totalRows > 0 else { return nil }

    let included = selectedChildren.filter {
        let childRole = stringValue(of: $0, attribute: kAXRoleAttribute)
        return childRole == kAXRowRole as String || childRole == "AXOutlineRow"
    }.count
    guard included > 0, included < totalRows else { return nil }
    return "(\(included) of \(totalRows) items included)"
}

private func formattedValueSegment(for element: AXUIElement, roleText: String, title: String?, value: String?) -> String {
    guard let value, !value.isEmpty else {
        return ""
    }

    if roleText == "search text field", title == value {
        return ""
    }

    if title == nil, let role = stringValue(of: element, attribute: kAXRoleAttribute), role == kAXStaticTextRole as String {
        return " \(value)"
    }

    if ["scroll bar", "value indicator"].contains(roleText) {
        return " \(value)"
    }

    if roleText == "text entry area" {
        return " \(value)"
    }

    return " Value: \(value)"
}

func formattedLabelSegment(
    _ label: String?,
    title: String?,
    linkText: String?,
    textLimit: SnapshotTextLimit = .defaults
) -> String {
    guard let label, label != title else {
        return ""
    }

    let sanitizedLabel = sanitizeText(label, textLimit: textLimit)
    guard !sanitizedLabel.isEmpty, sanitizedLabel != title else {
        return ""
    }

    let comparableLabel = markdownEscapedLinkText(sanitizedLabel)
    if let linkText, linkText.hasPrefix("[\(comparableLabel)](") {
        return ""
    }

    return " Description: \(sanitizedLabel)"
}

private func formattedValueSegmentWithSeparator(_ valueSegment: String, precedingSegments: [String]) -> String {
    guard valueSegment.hasPrefix(" Value:"), precedingSegments.contains(where: { !$0.isEmpty }) else {
        return valueSegment
    }

    return ",\(valueSegment)"
}

func formattedPlaceholderSegment(_ placeholder: String?, title: String?, label: String?, value: String?, precedingSegments: [String]) -> String {
    guard let placeholder, !placeholder.isEmpty else {
        return ""
    }

    if placeholder == title || placeholder == label || placeholder == value {
        return ""
    }

    let prefix = precedingSegments.contains(where: { !$0.isEmpty }) || title != nil ? ", Placeholder: " : " Placeholder: "
    return "\(prefix)\(placeholder)"
}

private func shouldCommaSeparateActions(
    title: String?,
    inlineRowSummary: String?,
    genericTextSummary: String?,
    segments: [String]
) -> Bool {
    title != nil
        || inlineRowSummary != nil
        || genericTextSummary != nil
        || segments.contains(where: { !$0.isEmpty })
}

private func formattedURLSegment(
    for element: AXUIElement,
    title: String?,
    label: String?,
    textLimit: SnapshotTextLimit = .defaults
) -> String {
    guard stringValue(of: element, attribute: kAXRoleAttribute) == "AXWebArea" else {
        return ""
    }

    guard let url = urlValue(of: element, attribute: kAXURLAttribute, textLimit: textLimit), !url.isEmpty else {
        return ""
    }

    if url == title || url == label {
        return ""
    }

    return ", URL: \(url)"
}

private func urlValue(
    of element: AXUIElement,
    attribute: String,
    textLimit: SnapshotTextLimit = .defaults
) -> String? {
    guard let value = attributeValue(of: element, attribute: attribute) else {
        return nil
    }

    if CFGetTypeID(value) == CFStringGetTypeID(), let string = value as? String {
        let sanitized = sanitizeText(string, textLimit: textLimit)
        return sanitized.isEmpty ? nil : sanitized
    }

    if CFGetTypeID(value) == CFURLGetTypeID(), let url = value as? URL {
        let sanitized = sanitizeText(url.absoluteString, textLimit: textLimit)
        return sanitized.isEmpty ? nil : sanitized
    }

    return nil
}

private func displayIdentifierSegment(for element: AXUIElement, role: String, identifier: String?, title: String?) -> String {
    guard let identifier else {
        return ""
    }

    if (role == kAXOutlineRole as String || role == kAXListRole as String), title == identifier {
        return ""
    }

    return " ID: \(identifier)"
}

private func resolveLocalFrame(of element: AXUIElement, windowBounds: CGRect?) -> CGRect? {
    guard let positionValue = attributeValue(of: element, attribute: kAXPositionAttribute),
          let sizeValue = attributeValue(of: element, attribute: kAXSizeAttribute),
          CFGetTypeID(positionValue) == AXValueGetTypeID(),
          CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }

    let positionAXValue = positionValue as! AXValue
    let sizeAXValue = sizeValue as! AXValue
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionAXValue, .cgPoint, &position), AXValueGetValue(sizeAXValue, .cgSize, &size),
          [position.x, position.y, size.width, size.height].allSatisfy(\.isFinite) else {
        // AX 偶尔给出 NaN / 无穷的 frame（Contacts 新建卡片的编辑态实测）；当作没有几何信息。
        return nil
    }

    return validatedAXFrame(position: position, size: size, windowBounds: windowBounds)
}

/// AX geometry is untrusted. Validate again after translating into window coordinates.
func validatedAXFrame(position: CGPoint, size: CGSize, windowBounds: CGRect? = nil) -> CGRect? {
    guard [position.x, position.y, size.width, size.height].allSatisfy(\.isFinite),
          size.width >= 0, size.height >= 0 else { return nil }
    let global = CGRect(origin: position, size: size)
    let frame = windowBounds.map { windowRelativeFrame(elementFrame: global, windowBounds: $0) } ?? global
    guard [frame.origin.x, frame.origin.y, frame.maxX, frame.maxY].allSatisfy(\.isFinite) else { return nil }
    return frame
}

func shouldElideNode(
    role: String,
    title: String?,
    label: String?,
    value: String?,
    identifier: String?,
    traits: [String],
    actions: [String],
    childCount: Int,
    genericTextSummary: String? = nil,
    webAreaDepth: Int? = nil,
    preservesCompactGenericActionTarget: Bool = false
) -> Bool {
    let genericRoles = [kAXGroupRole as String, kAXUnknownRole as String]
    guard genericRoles.contains(role) else {
        return false
    }

    if preservesCompactGenericActionTarget {
        return false
    }

    if genericTextSummary != nil {
        return false
    }

    if shouldPreserveWebAreaGenericContainer(childCount: childCount, webAreaDepth: webAreaDepth) {
        return false
    }

    if childCount == 1,
       title == nil,
       label == nil,
       value == nil,
       identifier == nil,
       actions.isEmpty,
       traitsAreNonDescriptiveWrapperTraits(traits)
    {
        return true
    }

    return title == nil
        && label == nil
        && value == nil
        && identifier == nil
        && traits.isEmpty
        && actions.isEmpty
}

func shouldPreserveWebAreaGenericContainer(childCount: Int, webAreaDepth: Int?) -> Bool {
    guard childCount > 0, webAreaDepth != nil else {
        return false
    }

    return childCount > 1
}

private func traitsAreNonDescriptiveWrapperTraits(_ traits: [String]) -> Bool {
    traits.isEmpty || traits == ["settable", "string"]
}

func hasPrimaryClickAction(_ actions: [String]) -> Bool {
    let primaryActions = [
        kAXPressAction as String,
        kAXConfirmAction as String,
        "AXOpen",
    ]

    return actions.contains { action in
        primaryActions.contains { $0.caseInsensitiveCompare(action) == .orderedSame }
    }
}

func shouldRenderCompactGenericActionTarget(
    role: String,
    hasPrimaryClickAction: Bool,
    localFrame: CGRect?,
    hasActionableLinkDescendant: Bool = false
) -> Bool {
    guard hasPrimaryClickAction else {
        return false
    }

    // A URL-bearing AXLink is the navigation target. Do not hide it behind a
    // generic action wrapper that happens to expose AXPress as well.
    guard !hasActionableLinkDescendant else {
        return false
    }

    guard role == kAXGroupRole as String || role == kAXUnknownRole as String else {
        return false
    }

    guard let localFrame,
          localFrame.width > 0,
          localFrame.height > 0,
          localFrame.width <= compactGenericActionTargetMaxWidth,
          localFrame.height <= compactGenericActionTargetMaxHeight
    else {
        return false
    }

    return true
}

private func shouldSuppressChildren(
    role: String,
    title: String?,
    label: String?,
    help: String?,
    value: String?,
    identifier: String?,
    traits: [String],
    actions: [String],
    children: [AXUIElement],
    genericTextSummary: String?
) -> Bool {
    if role == kAXMenuBarItemRole as String {
        return true
    }

    if role == "AXLink", title?.hasPrefix("[") == true {
        return true
    }

    return genericTextSummary != nil
}

private func summarizedGenericText(
    of element: AXUIElement,
    role: String,
    childElements: [AXUIElement],
    textLimit: SnapshotTextLimit = .defaults,
    minimumTextCount: Int = 2
) -> String? {
    guard role == kAXGroupRole as String || role == kAXUnknownRole as String else {
        return nil
    }

    guard !childElements.isEmpty else {
        return nil
    }

    guard isPlainGenericTextContainer(element, children: childElements) else {
        return nil
    }

    let texts = descendantTextsForSummary(of: element, textLimit: textLimit)
    guard texts.count >= minimumTextCount else {
        return nil
    }

    guard shouldMergeTextOnlySiblings(texts) else {
        return nil
    }

    let joined = sanitizeText(texts.joined(separator: " "), textLimit: textLimit)
        .replacingOccurrences(of: " : ", with: " :  ")
    return joined.isEmpty ? nil : joined
}

private func summaryImageDescendants(of element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 4 else {
        return []
    }

    let children = copyArray(element, attribute: kAXChildrenAttribute) ?? []
    var images: [AXUIElement] = []

    for child in children {
        let role = stringValue(of: child, attribute: kAXRoleAttribute) ?? ""
        if role == kAXImageRole as String {
            if !images.contains(where: { CFEqual($0, child) }) {
                images.append(child)
            }
        } else {
            for image in summaryImageDescendants(of: child, depth: depth + 1) {
                if !images.contains(where: { CFEqual($0, image) }) {
                    images.append(image)
                }
            }
        }

        if images.count >= 4 {
            return Array(images.prefix(4))
        }
    }

    return images
}

func shouldRenderGenericTextSummaryAsChildren(_ genericTextSummary: String?, summaryImageCount: Int) -> Bool {
    genericTextSummary != nil && summaryImageCount > 0
}

func shouldMergeTextOnlySiblings(_ texts: [String]) -> Bool {
    if texts.contains("日期") && texts.contains("时间") {
        return false
    }

    if texts.contains(where: isSiblingCounterText(_:)) {
        return false
    }

    if texts.contains(where: isStandaloneTimeRangeText(_:)) {
        return false
    }

    let totalLength = texts.reduce(0) { $0 + $1.count }
    return texts.count <= 8 && totalLength <= 220
}

private func isSiblingCounterText(_ text: String) -> Bool {
    text.range(of: #"^\d+\s*/\s*\d+$"#, options: .regularExpression) != nil
}

private func isStandaloneTimeRangeText(_ text: String) -> Bool {
    text.range(of: #"^\d{1,2}:\d{2}\s*-\s*\d{1,2}:\d{2}$"#, options: .regularExpression) != nil
}

private func isPlainGenericTextContainer(_ element: AXUIElement, children: [AXUIElement], depth: Int = 0) -> Bool {
    for child in children {
        let childRole = stringValue(of: child, attribute: kAXRoleAttribute) ?? ""

        if childRole == kAXStaticTextRole as String || childRole == kAXImageRole as String {
            continue
        }

        if childRole == "AXLink", summaryTextForLink(child) != nil {
            continue
        }

        if childRole == kAXGroupRole as String || childRole == kAXUnknownRole as String {
            // Crossing this boundary would collapse the actionable child into its parent's text summary.
            if isGenericPrimaryActionSummaryBoundary(
                role: childRole,
                actions: copyActions(child) ?? []
            ) {
                return false
            }

            guard depth < 3 else {
                return false
            }

            if isPlainGenericTextContainer(child, children: copyArray(child, attribute: kAXChildrenAttribute) ?? [], depth: depth + 1) {
                continue
            }
        }

        return false
    }

    return true
}

func isGenericPrimaryActionSummaryBoundary(role: String, actions: [String]) -> Bool {
    let genericRoles = [kAXGroupRole as String, kAXUnknownRole as String]
    return genericRoles.contains(role) && hasPrimaryClickAction(actions)
}

func displayRoleText(
    baseRoleText: String,
    role: String,
    title: String?,
    label: String?,
    suppressChildren: Bool
) -> String {
    if role == kAXMenuBarItemRole as String {
        return ""
    }

    if role == "AXLink" {
        return baseRoleText
    }

    if suppressChildren {
        return "container"
    }

    if baseRoleText == "radio group", role == kAXRadioGroupRole as String, title == nil, label != nil {
        return ""
    }

    return baseRoleText
}

func windowRelativeFrame(elementFrame: CGRect, windowBounds: CGRect) -> CGRect {
    CGRect(
        x: elementFrame.minX - windowBounds.minX,
        y: elementFrame.minY - windowBounds.minY,
        width: elementFrame.width,
        height: elementFrame.height
    )
}

private func roleDescription(of element: AXUIElement, role: String, subrole: String?) -> String {
    if role == kAXRowRole as String {
        return "row"
    }

    if role == kAXGroupRole as String {
        return "container"
    }

    if role == kAXMenuBarItemRole as String {
        return ""
    }

    if role == "AXLink" {
        return "link"
    }

    if role == "AXWebArea" {
        return stringValue(of: element, attribute: kAXRoleDescriptionAttribute) ?? "HTML 内容"
    }

    if let roleDescription = stringValue(of: element, attribute: kAXRoleDescriptionAttribute), !roleDescription.isEmpty {
        return roleDescription.lowercased()
    }

    if let subrole, subrole == kAXStandardWindowSubrole as String {
        return "standard window"
    }

    return humanizeAXToken(role)
}

func meaningfulActions(_ values: [String], role: String) -> [String] {
    let rawActions = meaningfulRawActions(values, role: role)
    let names = rawActions.map(secondaryActionDisplayName(_:))
    return names.indices.map { index in
        let collides = names.indices.contains { other in
            other != index && secondaryActionNamesEquivalent(names[index], names[other])
        }
        // Exact raw-action lookup takes precedence over display-name lookup,
        // including actions omitted from the rendered list.
        let shadowsRawAction = values.contains { rawAction in
            rawAction != rawActions[index]
                && rawAction.caseInsensitiveCompare(names[index]) == .orderedSame
        }
        return collides || shadowsRawAction ? rawActions[index] : names[index]
    }
}

func meaningfulRawActions(_ values: [String], role: String) -> [String] {
    values
        .filter {
            var ignored = [
                kAXPressAction as String,
                "AXShowDefaultUI",
                "AXShowAlternateUI",
                "AXShowMenu",
                "AXConfirm",
                "AXScrollToVisible",
            ]

            if [
                kAXMenuBarRole as String,
                kAXMenuBarItemRole as String,
                kAXMenuRole as String,
                kAXMenuItemRole as String,
            ].contains(role) {
                ignored.append(contentsOf: ["AXCancel", "AXPick"])
            }

            return !ignored.contains($0)
        }
        .filter {
            guard role == kAXScrollAreaRole as String else {
                return true
            }

            if values.contains("AXScrollUpByPage") || values.contains("AXScrollDownByPage") {
                return $0 != "AXScrollLeftByPage" && $0 != "AXScrollRightByPage"
            }

            return true
        }
}

func secondaryActionDisplayName(_ value: String) -> String {
    if let name = accessibilityActionDescriptionName(value) {
        return name
    }

    if value == "AXZoomWindow" {
        return "zoom the window"
    }

    let stripped = value.hasPrefix("AX") ? String(value.dropFirst(2)) : value
    let withoutPage = stripped.replacingOccurrences(of: "ByPage", with: "")
    return splitCamelCase(withoutPage)
}

func secondaryActionNamesEquivalent(_ lhs: String, _ rhs: String) -> Bool {
    !normalizedSecondaryActionCandidates(lhs).isDisjoint(with: normalizedSecondaryActionCandidates(rhs))
}

func accessibilityActionDescriptionName(_ value: String) -> String? {
    guard let nameStart = actionDescriptionValueStart(label: "name", in: value) else {
        return nil
    }

    let nameEnd = ["target", "selector", "button clicked"]
        .compactMap { actionDescriptionLabelStart(label: $0, in: value, from: nameStart) }
        .min() ?? value.endIndex
    let name = value[nameStart..<nameEnd].trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
}

private func actionDescriptionValueStart(label: String, in value: String) -> String.Index? {
    var searchStart = value.startIndex
    while let range = value.range(of: label, options: .caseInsensitive, range: searchStart..<value.endIndex) {
        if range.lowerBound != value.startIndex, !value[value.index(before: range.lowerBound)].isWhitespace {
            searchStart = range.upperBound
            continue
        }

        var cursor = range.upperBound
        while cursor < value.endIndex, value[cursor].isWhitespace {
            cursor = value.index(after: cursor)
        }
        guard cursor < value.endIndex, value[cursor] == ":" else {
            searchStart = range.upperBound
            continue
        }
        cursor = value.index(after: cursor)
        while cursor < value.endIndex, value[cursor].isWhitespace {
            cursor = value.index(after: cursor)
        }
        return cursor
    }
    return nil
}

private func actionDescriptionLabelStart(label: String, in value: String, from start: String.Index) -> String.Index? {
    var searchStart = start
    while let range = value.range(of: label, options: .caseInsensitive, range: searchStart..<value.endIndex) {
        if range.lowerBound != value.startIndex, !value[value.index(before: range.lowerBound)].isWhitespace {
            searchStart = range.upperBound
            continue
        }

        var cursor = range.upperBound
        while cursor < value.endIndex, value[cursor].isWhitespace {
            cursor = value.index(after: cursor)
        }
        guard cursor < value.endIndex, value[cursor] == ":" else {
            searchStart = range.upperBound
            continue
        }
        return range.lowerBound
    }
    return nil
}

private func normalizedSecondaryActionCandidates(_ value: String) -> Set<String> {
    var candidates = Set<String>()
    let normalized = normalizedSecondaryActionName(value)
    if !normalized.isEmpty {
        candidates.insert(normalized)
    }
    if let descriptionName = accessibilityActionDescriptionName(value) {
        candidates.insert(normalizedSecondaryActionName(descriptionName))
    }
    return candidates
}

private func normalizedSecondaryActionName(_ value: String) -> String {
    value
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: "-", with: " ")
        .split(whereSeparator: { $0.isWhitespace })
        .joined(separator: " ")
        .lowercased()
}

private func humanizeAXToken(_ value: String) -> String {
    let stripped = value.hasPrefix("AX") ? String(value.dropFirst(2)) : value
    return splitCamelCase(stripped).lowercased()
}

private func splitCamelCase(_ value: String) -> String {
    var result = ""
    for character in value {
        if character.isUppercase, !result.isEmpty {
            result.append(" ")
        }
        result.append(character)
    }
    return result
}

func sanitizeText(_ value: String, textLimit: SnapshotTextLimit = .defaults) -> String {
    let collapsed = value
        .replacingOccurrences(of: "\n", with: "\\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)

    if let maxCount = textLimit.maxCount, collapsed.count > maxCount {
        return String(collapsed.prefix(maxCount)) + "..."
    }

    return collapsed
}

private func flattenedRowTexts(
    of element: AXUIElement,
    textLimit: SnapshotTextLimit = .defaults
) -> [String] {
    let cells = copyArray(element, attribute: kAXChildrenAttribute) ?? []
    let texts = cells
        .flatMap { descendantTexts(of: $0, textLimit: textLimit) }
        .map { sanitizeText($0, textLimit: textLimit) }
        .filter { !$0.isEmpty }

    var unique: [String] = []
    var seen: Set<String> = []
    for text in texts {
        if seen.insert(text).inserted {
            unique.append(text)
        }
    }

    return unique
}

private func descendantTexts(
    of element: AXUIElement,
    depth: Int = 0,
    textLimit: SnapshotTextLimit = .defaults
) -> [String] {
    guard depth < 4 else {
        return []
    }

    var values: [String] = []
    let role = stringValue(of: element, attribute: kAXRoleAttribute) ?? ""
    if role == kAXStaticTextRole as String || role == kAXTextFieldRole as String {
        if let value = sanitizedValue(of: element, textLimit: textLimit) {
            values.append(value)
        } else if let title = stringValue(of: element, attribute: kAXTitleAttribute) {
            values.append(sanitizeText(title, textLimit: textLimit))
        }
    }

    for child in copyArray(element, attribute: kAXChildrenAttribute) ?? [] {
        values.append(contentsOf: descendantTexts(of: child, depth: depth + 1, textLimit: textLimit))
    }

    return values
}

private func descendantTextsForSummary(
    of element: AXUIElement,
    depth: Int = 0,
    textLimit: SnapshotTextLimit = .defaults
) -> [String] {
    guard depth < 8 else {
        return []
    }

    let role = stringValue(of: element, attribute: kAXRoleAttribute) ?? ""
    if role == "AXLink", let linkText = summaryTextForLink(element, textLimit: textLimit) {
        return [linkText]
    }

    if role == kAXStaticTextRole as String || role == kAXTextFieldRole as String {
        if let value = sanitizedValue(of: element, textLimit: textLimit), !value.isEmpty {
            return [value]
        }

        if let title = stringValue(of: element, attribute: kAXTitleAttribute) {
            let sanitized = sanitizeText(title, textLimit: textLimit)
            return sanitized.isEmpty ? [] : [sanitized]
        }
    }

    return (copyArray(element, attribute: kAXChildrenAttribute) ?? [])
        .flatMap { descendantTextsForSummary(of: $0, depth: depth + 1, textLimit: textLimit) }
}

private func summaryTextForLink(
    _ element: AXUIElement,
    textLimit: SnapshotTextLimit = .defaults
) -> String? {
    guard let url = urlValue(of: element, attribute: kAXURLAttribute, textLimit: textLimit), !url.isEmpty else {
        return nil
    }

    let childText = (copyArray(element, attribute: kAXChildrenAttribute) ?? [])
        .flatMap { descendantTextsForSummary(of: $0, textLimit: textLimit) }
        .joined(separator: " ")
    let sanitized = sanitizeText(childText, textLimit: textLimit)
    guard !sanitized.isEmpty else {
        return nil
    }

    return summaryMarkdownLinkText(text: sanitized, url: url)
}

func summaryMarkdownLinkText(text: String, url: String) -> String {
    "[\(markdownEscapedLinkText(text))](\(url))"
}

/// On-screen rows of a collection, at most `OPEN_COMPUTER_USE_MAX_COLLECTION_ROWS` (default 20).
/// Without usable frames the first rows are kept, so nothing disappears entirely.
private let maxCollectionRows: Int = {
    let raw = RequestConfiguration.environment["OPEN_COMPUTER_USE_MAX_COLLECTION_ROWS"] ?? ""
    return Int(raw).map { max(1, $0) } ?? 20
}()

private func visibleCollectionRows(in rows: [AXUIElement], parent: AXUIElement) -> [AXUIElement] {
    guard rows.count > maxCollectionRows else { return rows }
    guard let parentFrame = resolveLocalFrame(of: parent, windowBounds: nil), parentFrame.width > 0, parentFrame.height > 0 else {
        return Array(rows.prefix(maxCollectionRows))
    }
    var visible: [AXUIElement] = []
    for row in rows {
        if let frame = resolveLocalFrame(of: row, windowBounds: nil), frame.intersects(parentFrame) {
            visible.append(row)
            if visible.count >= maxCollectionRows { break }
        } else if !visible.isEmpty {
            break  // rows are ordered: the visible run has ended
        }
    }
    return visible.isEmpty ? Array(rows.prefix(maxCollectionRows)) : visible
}

private func displayIdentifier(_ value: String?) -> String? {
    guard let value, !value.isEmpty, !value.hasPrefix("_NS:") else {
        return nil
    }

    return value
}

private func displayWindowTitle(_ value: String?, appName: String) -> String {
    guard let value, !value.isEmpty else {
        return appName
    }

    if value.hasPrefix("\(appName) –") {
        return appName
    }

    return value
}

private func quoted(_ value: String) -> String {
    "\"\(value)\""
}

private extension CGRect {
    var renderedLocalFrame: String {
        "x=\(renderedCoordinate(origin.x)), y=\(renderedCoordinate(origin.y)), "
            + "w=\(renderedCoordinate(width)), h=\(renderedCoordinate(height))"
    }
}

/// `Int(Double)` 遇到 NaN / 无穷会直接 trap 并带崩整个 helper；渲染时用 "?" 代替，不信任上游几何。
func renderedCoordinate(_ value: CGFloat) -> String {
    guard value.isFinite, abs(value) < CGFloat(Int32.max) else { return "?" }
    return String(Int(value))
}

enum TargetedAX {
    struct LinkedField: Equatable, Sendable {
        let field: NativeControlState.Identity
        let title: NativeControlState.Identity
        let name: String
    }

    struct Criteria {
        var text: String?
        var exact: Bool
        var role: String?
        var limit: Int
        var maxNodes: Int
    }

    struct WindowContext {
        let app: RunningAppDescriptor
        let appElement: AXUIElement
        let windowElement: AXUIElement
        let windowID: CGWindowID?
        var windowLayer: Int?
        var windowBounds: CGRect?
        let focusedElement: AXUIElement?
    }

    struct SearchResult {
        let records: [ElementRecord]
        let truncated: Bool
        let stopReason: String?
        let visitedNodes: Int
        var hitLists: [[Int]] = []
    }

}

extension SnapshotBuilder {
    static let linkedFieldRoles: Set<String> = ["AXTextField", "AXTextArea"]

    static func linkedTitle(of field: AXUIElement, window: AXUIElement) -> (element: AXUIElement, name: String)? {
        guard let title = copyElement(field, attribute: kAXTitleUIElementAttribute), !CFEqual(title, field),
              belongsToWindow(title, window: window),
              stringValue(of: title, attribute: kAXRoleAttribute) == "AXStaticText",
              let name = stringValue(of: title, attribute: kAXValueAttribute) else { return nil }
        return (title, name)
    }

    static func linkedField(_ name: String, in context: TargetedAX.WindowContext) -> TargetedAX.LinkedField? {
        let criteria = TargetedAX.Criteria(text: nil, exact: true, role: nil, limit: 2, maxNodes: 1_200)
        guard let result = try? targetedSearch(criteria, in: context, timeout: 0.8, linkedFieldName: name),
              !result.truncated, result.records.count == 1, let record = result.records.first,
              let field = record.element, let bounds = context.windowBounds,
              linkedFieldRoles.contains(record.role ?? ""), let title = linkedTitle(of: field, window: context.windowElement),
              LinkedFieldCheck.matches(requested: name, linked: title.name,
                                       title: stringValue(of: field, attribute: kAXTitleAttribute),
                                       description: stringValue(of: field, attribute: kAXDescriptionAttribute)),
              [field, title.element].allSatisfy({ linkedFieldVisible($0, window: context.windowElement, bounds: bounds) }),
              !RequestCancellation.requested else { return nil }
        var subrole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard AXSnapshotReadCache.permitsTextRead(subroleError: status, subrole: subrole),
              (attributeValue(of: field, attribute: kAXEnabledAttribute) as? Bool) == true else { return nil }
        return .init(field: .init(element: field), title: .init(element: title.element), name: title.name)
    }

    private static func linkedFieldVisible(_ element: AXUIElement, window: AXUIElement, bounds: CGRect) -> Bool {
        guard let frame = resolveLocalFrame(of: element, windowBounds: nil), !frame.isEmpty, bounds.intersects(frame) else { return false }
        var current = element
        var visible = bounds.intersection(frame)
        for _ in 0..<32 {
            guard !RequestCancellation.requested, RequestDeadline.remaining.map({ $0 > 0 }) ?? true,
                  (attributeValue(of: current, attribute: "AXHidden") as? Bool) != true else { return false }
            if CFEqual(current, window) { return true }
            if stringValue(of: current, attribute: kAXRoleAttribute) == "AXScrollArea" {
                guard let viewport = resolveLocalFrame(of: current, windowBounds: nil) else { return false }
                visible = visible.intersection(viewport)
                if visible.isEmpty { return false }
            }
            guard let parent = copyElement(current, attribute: kAXParentAttribute), !CFEqual(parent, current) else { return false }
            current = parent
        }
        return false
    }

    /// Resolve a target window read-only: no activation, no raise, no screenshot.
    /// Mirrors the window-finding prologue of `build` without the tree walk or
    /// capture, so it never redirects input or steals focus. `windowID` selects a
    /// specific window; otherwise the app's current focused window is used.
    static func resolveTargetWindow(
        for app: RunningAppDescriptor, windowID: CGWindowID? = nil, matchingRoot: AXUIElement? = nil
    ) throws -> TargetedAX.WindowContext {
        if app.name == FixtureBridge.appName {
            throw ComputerUseError.message("targeted lookup is not supported for fixture apps")
        }

        guard PermissionDiagnostics.accessibilityGranted else {
            throw ComputerUseError.permissionDenied("Accessibility permission is required. Run `open-computer-use doctor` and grant access to Open Computer Use.")
        }

        let appElement = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appElement, 0.1)
        if let windowID, let matchingRoot,
           pid(of: matchingRoot) == app.pid,
           stringValue(of: matchingRoot, attribute: kAXRoleAttribute) == kAXWindowRole as String,
           acceptsActionWindow(matchingRoot),
           SkyLightSPI.shared.windowID(for: matchingRoot) == windowID,
           let meta = WindowCapture.resolve(for: app.pid, exactWindowID: windowID, capture: false) {
            AXUIElementSetMessagingTimeout(matchingRoot, 0.1)
            // The caller is revalidating an observed window, not finding keyboard
            // focus. Its AX identity and live compositor geometry are enough.
            return TargetedAX.WindowContext(
                app: app, appElement: appElement, windowElement: matchingRoot,
                windowID: meta.windowID, windowLayer: meta.layer, windowBounds: meta.bounds,
                focusedElement: nil
            )
        }

        // Revalidation must keep the same AX tree.
        if matchingRoot == nil { _ = enableBestEffortAccessibilityModes(appElement) }
        let systemWide = AXUIElementCreateSystemWide()
        // A timeout on the system-wide object also changes the timeout for
        // another worker's in-flight AX press. Parallel native batches only
        // set timeouts on their own application and window objects.
        let setsGlobalTimeout = ParallelNativeTarget.current == nil
        if setsGlobalTimeout { AXUIElementSetMessagingTimeout(systemWide, 0.1) }
        defer { if setsGlobalTimeout { AXUIElementSetMessagingTimeout(systemWide, 0) } }
        let focusedApplication = copyElement(systemWide, attribute: kAXFocusedApplicationAttribute)

        let rootWindow: AXUIElement
        if let windowID, let named = selectNativeWindow(
            listed: copyArray(appElement, attribute: kAXWindowsAttribute) ?? [],
            focused: {
                // AXWindows leaves sheets out. Check the focus sources that can
                // supply the original observation when looking for the same root.
                let appWindow = copyElement(appElement, attribute: kAXFocusedWindowAttribute)
                guard let matchingRoot, let focusedApplication, pid(of: focusedApplication) == app.pid else {
                    return appWindow
                }
                if let appWindow, CFEqual(appWindow, matchingRoot) { return appWindow }
                return [copyElement(systemWide, attribute: kAXFocusedWindowAttribute),
                        copyElement(focusedApplication, attribute: kAXFocusedWindowAttribute)]
                    .compactMap { $0 }.first { CFEqual($0, matchingRoot) }
            },
            matchesID: { SkyLightSPI.shared.windowID(for: $0) == windowID },
            matchesObservedRoot: matchingRoot.map { root in { CFEqual($0, root) } }
        ) {
            rootWindow = named
        } else if let windowID {
            throw ComputerUseError.stateUnavailable("window_id \(windowID) is not a current window of \(app.bundleIdentifier ?? app.name).")
        } else if let focused = preferredFocusedWindow(appElement: appElement, appPID: app.pid, focusedApplication: focusedApplication, systemWide: systemWide) {
            rootWindow = focused
        } else if let minimized = minimizedWindow(for: appElement) {
            rootWindow = minimized
        } else if let found = AppWindowPresence.reread(presence: { AppWindowPresence.read(pid: app.pid) }, find: {
            // The first read allows 0.1 s per answer; give a busy app longer.
            AXUIElementSetMessagingTimeout(appElement, 0.3)
            defer { AXUIElementSetMessagingTimeout(appElement, 0.1) }
            return preferredFocusedWindow(
                appElement: appElement, appPID: app.pid,
                focusedApplication: copyElement(systemWide, attribute: kAXFocusedApplicationAttribute), systemWide: systemWide)
                ?? minimizedWindow(for: appElement)
        }) {
            rootWindow = found
        } else {
            throw ComputerUseError.stateUnavailable(computerUseNoWindowFoundMessage)
        }

        AXUIElementSetMessagingTimeout(rootWindow, 0.1)
        guard matchingRoot == nil || acceptsActionWindow(rootWindow),
              let axWindowID = SkyLightSPI.shared.windowID(for: rootWindow),
              let meta = WindowCapture.resolve(for: app.pid, exactWindowID: axWindowID, capture: false) else {
            throw ComputerUseError.stateUnavailable("query could not bind this AX window to its current window geometry")
        }
        let focusedElement = matchingRoot == nil ? preferredFocusedElement(appElement: appElement, appPID: app.pid, focusedApplication: focusedApplication, systemWide: systemWide) : nil

        return TargetedAX.WindowContext(
            app: app,
            appElement: appElement,
            windowElement: rootWindow,
            windowID: meta.windowID,
            windowLayer: meta.layer,
            windowBounds: meta.bounds,
            focusedElement: focusedElement
        )
    }

    static func directFieldValue(_ label: String, in context: TargetedAX.WindowContext) -> String? {
        let name = DoneCheck.normalizedFieldLabel(label)
        guard !name.isEmpty else { return nil }
        let criteria = TargetedAX.Criteria(text: nil, exact: true, role: nil, limit: 2, maxNodes: 120)
        guard let scan = try? targetedSearch(criteria, in: context, timeout: 0.15, completionFieldName: name), !scan.truncated,
              scan.records.count == 1, let field = scan.records.first,
              ComputerUseService.typingRoles.contains(SmartSteps.roleKey(field.role)),
              let element = field.element, belongsToWindow(element, window: context.windowElement),
              let value = field.value else { return nil }
        return value
    }

    /// Current window bounds and element frame for a queried control, so an action
    /// lands correctly even if the window moved after the query.
    static func currentGeometry(of record: ElementRecord, in context: TargetedAX.WindowContext,
                                criteria: TargetedAX.Criteria) throws -> (TargetedAX.WindowContext, ElementRecord) {
        guard !context.app.runningApplication.isTerminated, let element = record.element else {
            throw ComputerUseError.stateUnavailable("Query target is no longer available; run query again")
        }
        let freshContext = try resolveTargetWindow(for: context.app, windowID: context.windowID)
        AXUIElementSetMessagingTimeout(element, 0.1)
        // Read budgets must not leak into the subsequent action: closing a sheet
        // can take longer than 50–100 ms even though AXPress succeeds.
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        guard belongsToWindow(element, window: freshContext.windowElement),
              let bounds = freshContext.windowBounds else {
            throw ComputerUseError.stateUnavailable("Query target no longer belongs to its window; run query again")
        }
        let scan = batchScan(element)
        guard scan.role == record.role,
              displayIdentifier(scan.identifier) == record.identifier,
              targetedRecordMatches(criteria, role: scan.role, title: scan.title, description: scan.description, value: scan.value, identifier: scan.identifier),
              let frame = scan.globalFrame, !frame.isEmpty, frame.intersects(bounds) else {
            throw ComputerUseError.stateUnavailable("Query target changed or its current position is unavailable; run query again")
        }
        let fresh = makeRecord(element, scan: scan, windowBounds: bounds, index: record.index)
        return (freshContext, fresh)
    }

    static func belongsToWindow(_ element: AXUIElement, window: AXUIElement) -> Bool {
        if CFEqual(element, window) { return true }
        // AppKit sheet controls can report the enclosing document as AXWindow.
        // A different AXWindow is not decisive: verify the bounded parent chain.
        return belongsToWindow(element, window: window, reportedOwner: copyElement(element, attribute: kAXWindowAttribute))
    }

    static func belongsToWindow(_ element: AXUIElement, window: AXUIElement, reportedOwner: AXUIElement?) -> Bool {
        if CFEqual(element, window) { return true }
        if let reportedOwner, CFEqual(reportedOwner, window) { return true }
        var current = element
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        for _ in 0..<64 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            AXUIElementSetMessagingTimeout(current, 0.05)
            guard let parent = copyElement(current, attribute: kAXParentAttribute), !CFEqual(parent, current) else { return false }
            if CFEqual(parent, window) { return true }
            current = parent
        }
        return false
    }

    static func selectNativeWindow<Root>(
        listed: [Root], focused: () -> Root?, matchesID: (Root) -> Bool, matchesObservedRoot: ((Root) -> Bool)?
    ) -> Root? {
        // Filter by both identities before choosing. A different AX object for
        // the same native ID must not hide the observed object.
        func matches(_ root: Root) -> Bool { matchesID(root) && matchesObservedRoot?(root) != false }
        return listed.first(where: matches) ?? focused().flatMap { matches($0) ? $0 : nil }
    }

    static func refreshLazyWebArea(
        timeout: TimeInterval = 3, interval: TimeInterval = 0.1, probe: () -> Bool, render: () -> Void
    ) {
        TimingLog.measure("snapshot.web_area_readiness") {
            _ = ReadinessPoll.first(timeout: timeout, interval: interval) { probe() ? true : nil }
        }
        guard !RequestCancellation.requested else { return }
        // Read once on readiness or once at the deadline for diagnosis. A
        // shallow miss says nothing about whether deep web content is present.
        render()
    }

    private static func shallowWebAreaIsPresent(in root: AXUIElement) -> Bool {
        let deadline = TimingLog.now() + 0.075
        let result = try? boundedTargetedWalk(
            root: AXSearchNode(element: root), maxNodes: 64, limit: 1, expired: { TimingLog.now() >= deadline },
            inspect: { node in
                let role = stringValue(of: node.element, attribute: kAXRoleAttribute)
                return (role == axWebAreaRole, role.map {
                    !largeContainerRoles.contains($0) && $0 != kAXMenuBarRole as String
                } ?? false)
            },
            children: { node, remaining in
                guard remaining > 0 else { return ([], true) }
                var children: CFArray?
                let size = min(remaining, 12)
                let status = AXUIElementCopyAttributeValues(node.element, kAXChildrenAttribute as CFString, 0, size, &children)
                guard status == .success, let children = children as? [AXUIElement] else { return ([], false) }
                return (children.map { AXSearchNode(element: $0) }, children.count == size)
            }
        )
        return result?.matches.isEmpty == false
    }

    // Attributes read for every visited node, in one batched IPC call. Position
    // and size ride along so we can (a) skip descending into off-screen subtrees
    // and (b) fill the record's frame without another round trip.
    private static let searchScanAttributes: [String] = [
        kAXRoleAttribute as String,
        kAXTitleAttribute as String,
        kAXDescriptionAttribute as String,
        kAXIdentifierAttribute as String,
        kAXPositionAttribute as String,
        kAXSizeAttribute as String,
        kAXSubroleAttribute as String,
    ]

    /// Use one bounded traversal so every app has the same visibility and match rules.
    static func targetedSearch(
        _ criteria: TargetedAX.Criteria, in context: TargetedAX.WindowContext, timeout: TimeInterval = 2,
        completionFieldName: String? = nil, texts: [String]? = nil, linkedFieldName: String? = nil
    ) throws -> TargetedAX.SearchResult {
        let deadline = TimingLog.now() + min(timeout, BrowserCallBudget.activeRemaining ?? timeout)
        let expired = { ProcessInfo.processInfo.systemUptime >= deadline }
        var scans: [AXSearchNode: NodeScan] = [:]
        var records: [AXSearchNode: ElementRecord] = [:]
        let group = texts.map { QueryGroup.criteria(criteria, terms: $0) }
        var termHits: [AXSearchNode: [Int]] = [:]
        var textTruncated = false
        var hiddenCompletionMatch = false
        var clip: CGRect?
        let root = AXSearchNode(element: context.windowElement)
        let result = try boundedTargetedWalk(root: root, maxNodes: criteria.maxNodes, limit: criteria.limit,
                                            expired: expired, inspect: { node in
            AXUIElementSetMessagingTimeout(node.element, 0.05)
            let scan = batchScan(node.element)
            guard scan.role != nil else { throw ComputerUseError.stateUnavailable("AX node could not be read") }
            scans[node] = scan
            if node == root { clip = scan.globalFrame }
            let visible = scan.globalFrame.map { frame in frame.isEmpty || clip.map { frame.intersects($0) } ?? true } ?? true
            let matches: Bool
            if let linkedFieldName {
                let names = [scan.title, scan.description, scan.identifier, linkedFieldRoles.contains(scan.role ?? "")
                    ? linkedTitle(of: node.element, window: context.windowElement)?.name : nil].compactMap { $0 }
                matches = ComputerUseService.typingRoles.contains(SmartSteps.roleKey(scan.role))
                    && names.contains { HandoffTool.sameLabel($0, linkedFieldName) }
            } else if let completionFieldName {
                let title = DoneCheck.normalizedFieldLabel(scan.title ?? "")
                let name = title.isEmpty ? DoneCheck.normalizedFieldLabel(scan.description ?? "") : title
                matches = ComputerUseService.typingRoles.contains(SmartSteps.roleKey(scan.role))
                    && name == completionFieldName
                if matches, [scan.title, scan.description, scan.value].contains(where: { ($0?.count ?? 0) > 1000 }) {
                    textTruncated = true
                }
            } else if let group {
                let hits = visible ? QueryGroup.hits(group, role: scan.role, title: scan.title,
                    description: scan.description, value: scan.value, identifier: scan.identifier) : []
                matches = !hits.isEmpty
                if matches { termHits[node] = hits }
            } else {
                matches = visible && targetedRecordMatches(criteria, role: scan.role, title: scan.title, description: scan.description, value: scan.value, identifier: scan.identifier)
            }
            if visible, completionFieldName == nil, criteria.text != nil || group != nil,
               QueryGroup.incompleteText(role: scan.role, filter: criteria, matched: matches,
                                         fields: [scan.title, scan.description, scan.value, scan.identifier]) {
                textTruncated = true
            }
            if matches {
                if (completionFieldName != nil || linkedFieldName != nil), !visible {
                    // An offscreen duplicate can disqualify a claim, not supply evidence.
                    hiddenCompletionMatch = true
                } else {
                    records[node] = makeRecord(node.element, scan: scan, windowBounds: context.windowBounds)
                }
            }
            return (matches, completionFieldName != nil || linkedFieldName != nil || visible)
        }, children: { node, remaining in
            guard !expired() else { return ([], true) }
            let role = scans[node]?.role
            let attributes = completionFieldName == nil && linkedFieldName == nil && role.map { largeContainerRoles.contains($0) } == true
                ? [axVisibleChildrenAttribute, kAXChildrenAttribute as String]
                : [kAXChildrenAttribute as String, "AXContents"]
            for attribute in attributes {
                var count: CFIndex = 0
                let error = AXUIElementGetAttributeValueCount(node.element, attribute as CFString, &count)
                if error == .attributeUnsupported || error == .noValue { continue }
                guard error == .success else { throw ComputerUseError.stateUnavailable("AX child count could not be read") }
                guard count > 0, remaining > 0 else { return ([], count > 0) }
                var values: CFArray?
                guard AXUIElementCopyAttributeValues(node.element, attribute as CFString, 0, min(count, remaining), &values) == .success,
                      let elements = values as? [AXUIElement] else {
                    throw ComputerUseError.stateUnavailable("AX children could not be read")
                }
                return (elements.map { AXSearchNode(element: $0) }, count > remaining)
            }
            return ([], false)
        })
        let reason = result.stopReason ?? (hiddenCompletionMatch ? "offscreen_match" : (textTruncated ? "text_limit" : nil))
        return .init(records: result.matches.compactMap { records[$0] }, truncated: reason != nil,
                     stopReason: reason, visitedNodes: result.visitedNodes,
                     hitLists: group == nil ? [] : result.matches.compactMap { termHits[$0] })
    }

    private struct AXSearchNode: Hashable {
        let element: AXUIElement
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    private static let largeContainerRoles: Set<String> = [
        kAXTableRole as String, kAXOutlineRole as String, kAXListRole as String,
        "AXBrowser", "AXCollection", "AXGrid",
    ]

    private struct NodeScan {
        let role: String?
        let title: String?
        let description: String?
        let value: String?
        let identifier: String?
        let globalFrame: CGRect?
    }

    /// Read the scan attributes in a single `AXUIElementCopyMultipleAttributeValues`
    /// IPC call (falls back to individual reads if the batch call is unsupported).
    private static func batchScan(_ element: AXUIElement) -> NodeScan {
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element,
            searchScanAttributes as CFArray,
            AXCopyMultipleAttributeOptions(),
            &values
        )
        let raw: [AnyObject]
        var subroleError = AXError.failure
        var subroleValue: CFTypeRef?
        if error == .success, let array = values as? [AnyObject], array.count == searchScanAttributes.count {
            raw = array
            // Reuse the batched classification. Re-reading AXSubrole for every ordinary
            // search node adds an avoidable IPC call; an unknown result must stay closed.
            if let classification = AXSnapshotReadCache.decodeBatch(array, names: searchScanAttributes)["AXSubrole"] {
                switch classification {
                case .absent: subroleError = .noValue
                case .value(let value): subroleError = .success; subroleValue = value
                }
            }
        } else {
            raw = searchScanAttributes.map { attribute -> AnyObject in
                var v: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &v)
                if attribute == kAXSubroleAttribute as String { subroleError = status; subroleValue = v }
                return v ?? (NSNull() as AnyObject)
            }
        }
        func str(_ i: Int) -> String? { (raw[i] as? String).map { String($0.prefix(1001)) } }
        // Password classification precedes any value request, including batch fallback.
        var value: String?
        if AXSnapshotReadCache.permitsTextRead(subroleError: subroleError, subrole: subroleValue) {
            var rawValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &rawValue) == .success,
               let string = rawValue as? String, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                value = String(string.prefix(1001))
            }
        }
        return NodeScan(
            role: str(0), title: str(1), description: str(2),
            value: value, identifier: str(3),
            globalFrame: axFrame(position: raw[4], size: raw[5])
        )
    }

    private static func axFrame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size,
              CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &extent),
              point.x.isFinite, point.y.isFinite, extent.width.isFinite, extent.height.isFinite,
              extent.width >= 0, extent.height >= 0 else {
            return nil
        }
        return validatedAXFrame(position: point, size: extent)
    }

    private static func makeRecord(_ element: AXUIElement, scan: NodeScan, windowBounds: CGRect?, index: Int = 0) -> ElementRecord {
        let rawActions = copyActions(element) ?? []
        // Reuse the frame from the batched scan; window-relative when we have bounds.
        let localFrame: CGRect?
        if let frame = scan.globalFrame {
            localFrame = validatedAXFrame(position: frame.origin, size: frame.size, windowBounds: windowBounds)
        } else {
            localFrame = resolveLocalFrame(of: element, windowBounds: windowBounds)
        }
        return ElementRecord(
            index: index, // reassigned by the caller when registered
            identifier: displayIdentifier(scan.identifier),
            element: element,
            localFrame: localFrame,
            role: scan.role,
            title: (scan.title ?? scan.description).map { String($0.prefix(1000)) },
            value: scan.value.map { String($0.prefix(1000)) },
            rawActions: rawActions,
            prettyActions: scan.role.map { meaningfulActions(rawActions, role: $0) } ?? rawActions
        )
    }


}

/// Pure record filter, factored out so it is unit-testable without a live
/// accessibility tree. `text` matches title/description/value (substring, or a
/// full match when `exact`); `role` matches the AX role (the AX prefix optional).
func targetedRecordMatches(
    _ criteria: TargetedAX.Criteria,
    role: String?,
    title: String?,
    description: String?,
    value: String?,
    identifier: String? = nil
) -> Bool {
    if let wantedRole = criteria.role, !targetedRoleEquals(role, wantedRole) {
        return false
    }
    if let wantedText = criteria.text, !wantedText.isEmpty {
        let fields = [title, description, value, identifier]
        let hit = fields.contains { field in
            guard let field else { return false }
            if criteria.exact {
                return field.caseInsensitiveCompare(wantedText) == .orderedSame
            }
            return field.range(of: wantedText, options: .caseInsensitive) != nil
        }
        if !hit { return false }
    }
    return true
}

/// Role match tolerant of the `AX` prefix ("button" matches "AXButton").
func targetedRoleEquals(_ actual: String?, _ wanted: String) -> Bool {
    guard let actual else { return false }
    func normalize(_ s: String) -> String {
        var r = s.trimmingCharacters(in: .whitespaces).lowercased()
        if r.hasPrefix("ax") { r.removeFirst(2) }
        return r
    }
    return normalize(actual) == normalize(wanted)
}

extension SnapshotBuilder {
    /// True when the app answers one accessibility question within half a second. A frozen app
    /// (seen with Calculator after a day open) shows no windows and never answers, so "open a document"
    /// advice would send the agent in circles.
    static func appAnswersAccessibility(pid: pid_t, timeout: Float = 0.5) -> Bool {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, timeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        // A frozen-looking answer is an AX timeout; repeated ones mark the app unresponsive in the shared profile.
        if appLooksFrozen(error) { AppTiming.shared.recordTimeout(app: AppTiming.key(pid: pid)) }
        return !appLooksFrozen(error)
    }

    static func appLooksFrozen(_ error: AXError) -> Bool {
        error == .cannotComplete
    }

    static func appNotRespondingMessage(name: String?) -> String {
        let app = name.flatMap { $0.isEmpty ? nil : $0 } ?? "The app"
        return "\(app) is not responding (no window and no accessibility answer within 0.5 s), so it looks frozen. "
            + "Do not retry the same step. Ask the user before quitting it; once it is restarted, use open {app} and read it again."
    }
}

/// Policy governing which AX attributes are queried per role during tree walks,
/// eliminating redundant Mach IPC round trips on structural/non-value containers.
enum AXRoleIPCPolicy {
    static let nonValueRoles: Set<String> = [
        kAXWindowRole as String,
        kAXApplicationRole as String,
        kAXScrollAreaRole as String,
        kAXSplitGroupRole as String,
        kAXToolbarRole as String,
        kAXMenuBarRole as String,
        kAXMenuBarItemRole as String,
        kAXMenuRole as String,
        axWebAreaRole,
        "AXLayoutArea",
        kAXListRole as String,
        kAXTableRole as String,
        kAXOutlineRole as String,
        kAXColumnRole as String,
        kAXImageRole as String,
        "AXSeparator",
        "AXHeading",
        "AXLink",
        "AXLandmarkNavigation",
        "AXLandmarkMain",
        "AXLandmarkBanner",
        "AXLandmarkContentInfo",
        "AXLandmarkSearch",
        "AXLandmarkRegion",
        "AXLandmarkComplementary",
    ]

    /// Guaranteed leaf roles that never contain child AX elements; skipping `rawChildren`
    /// eliminates 4x `GetAttributeValueCount` Mach IPCs per leaf on ExtensionKit/AppKit apps.
    static let leafRoles: Set<String> = [
        kAXStaticTextRole as String,
        kAXImageRole as String,
        kAXCheckBoxRole as String,
        "AXSwitch",
        kAXRadioButtonRole as String,
        kAXSliderRole as String,
        kAXBusyIndicatorRole as String,
        kAXProgressIndicatorRole as String,
        kAXValueIndicatorRole as String,
        "AXSeparator",
        kAXColorWellRole as String,
    ]

    static let nonActionableContainerRoles: Set<String> = [
        kAXApplicationRole as String,
        kAXMenuBarRole as String,
        kAXSplitGroupRole as String,
        kAXSplitterRole as String,
        "AXSeparator",
        kAXColumnRole as String,
        axWebAreaRole,
    ]

    /// Roles that have no meaningful element actions outside web content (in Electron/web,
    /// static text or images can occasionally carry delegated click handlers).
    static let nativeNonActionableRoles: Set<String> = [
        kAXStaticTextRole as String,
        kAXImageRole as String,
        kAXScrollAreaRole as String,
        kAXToolbarRole as String,
    ]

    static func shouldReadActions(role: String, insideWebArea: Bool) -> Bool {
        if nonActionableContainerRoles.contains(role) { return false }
        if !insideWebArea && nativeNonActionableRoles.contains(role) { return false }
        return true
    }

    static func shouldReadAXValue(role: String, subrole: String?, insideWebArea: Bool = false) -> Bool {
        if nonValueRoles.contains(role) { return false }
        if role == kAXButtonRole as String {
            return subrole == "AXToggle" || subrole == "AXSwitch"
        }
        return true
    }
}

/// Remembers recent lazy `AXWebArea` readiness probe misses per `(pid, windowID)` so apps
/// that accept `AXManualAccessibility` without exposing an `AXWebArea` (e.g. Spotify/CEF)
/// do not stall every subsequent read for seconds.
enum LazyWebAreaProbeCache {
    private struct Key: Hashable {
        let pid: pid_t
        let windowID: CGWindowID
    }
    private static let lock = NSLock()
    private struct Miss { var expiresAt: TimeInterval; var streak: Int }
    /// Each miss in a row waits four times longer before the next 1.2 s probe, up to 30 minutes. Spotify never shows a
    /// web area and paid that probe again every 30 s. A read that does see one resets this without any probe.
    private static func pause(streak: Int) -> TimeInterval { min(1_800, 30 * pow(4, Double(streak - 1))) }
    nonisolated(unsafe) private static var misses: [Key: Miss] = [:]

    static func recentlyMissed(pid: pid_t, windowID: CGWindowID, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let key = Key(pid: pid, windowID: windowID)
        lock.lock()
        defer { lock.unlock() }
        return misses[key].map { now < $0.expiresAt } ?? false
    }

    static func record(pid: pid_t, windowID: CGWindowID, foundWebArea: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let key = Key(pid: pid, windowID: windowID)
        lock.lock()
        defer { lock.unlock() }
        if foundWebArea {
            misses.removeValue(forKey: key)
        } else {
            if misses.count >= 64 { misses.removeAll() }
            let streak = (misses[key]?.streak ?? 0) + 1
            misses[key] = Miss(expiresAt: now + pause(streak: streak), streak: streak)
        }
    }

    static func resetForTesting() {
        lock.lock()
        misses.removeAll()
        lock.unlock()
    }
}
