// GodspeedSentinel plays the person who keeps typing while Godspeed works in the background.
// It sits frontmost, types into its own window and logs every disturbance it can observe as
// JSON lines. A separate analyzer judges the log, so this program only records and never decides.

import AppKit

struct Options {
    var out: String
    var duration: Double
    var intervalMs: Int
}

/// Strict on purpose: a mistyped flag must not silently produce a test run with other settings.
func parseOptions(_ arguments: [String]) -> Options? {
    var values: [String: String] = [:]
    var index = 0
    while index < arguments.count {
        let flag = arguments[index]
        guard ["--out", "--duration", "--interval-ms"].contains(flag),
              values[flag] == nil, index + 1 < arguments.count
        else { return nil }
        values[flag] = arguments[index + 1]
        index += 2
    }
    guard let out = values["--out"], !out.isEmpty,
          let duration = values["--duration"].flatMap(Double.init), duration.isFinite, duration > 0,
          let intervalMs = Int(values["--interval-ms"] ?? "120"), intervalMs > 0
    else { return nil }
    return Options(out: out, duration: duration, intervalMs: intervalMs)
}

/// The event log. Lines go straight to the descriptor with write(2), so there is no user-space
/// buffer to lose if the harness kills the process. Main-actor isolation keeps `t` ordered.
@MainActor
final class EventLog {
    private let descriptor: Int32
    private var origin = DispatchTime.now().uptimeNanoseconds

    /// Refuses existing paths and symlinks so a run never appends to or overwrites anything.
    init?(path: String) {
        descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        // The umask can strip owner bits from the mode given to open.
        fchmod(descriptor, 0o600)
    }

    var elapsed: Double { Double(DispatchTime.now().uptimeNanoseconds - origin) / 1e9 }

    func restartClock() { origin = DispatchTime.now().uptimeNanoseconds }

    /// `fields` is preformatted JSON. Every value is a number or a boolean, so nothing needs escaping.
    func write(_ event: String, _ fields: String = "", at time: Double? = nil) {
        let t = ((time ?? elapsed) * 10_000).rounded() / 10_000
        let line = "{\"t\":\(t),\"e\":\"\(event)\"\(fields.isEmpty ? "" : ",")\(fields)}\n"
        let bytes = Array(line.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress! + offset, bytes.count - offset)
            }
            if written < 0 && errno == EINTR { continue }
            // A truncated log could read as a clean run, so fail loudly instead.
            guard written > 0 else {
                fputs("GodspeedSentinel: cannot write the log\n", stderr)
                exit(1)
            }
            offset += written
        }
    }

    func close() { Darwin.close(descriptor) }
}

@MainActor
final class Sentinel: NSObject, NSApplicationDelegate {
    /// ANSI virtual key codes for a through z, so each event looks like a hardware keystroke.
    private static let keyCodes: [UInt16] = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
    ]
    private static let letters = Array("abcdefghijklmnopqrstuvwxyz").map(String.init)
    /// How long launch may take to bring the window forward before the window order baseline is
    /// taken as it is.
    private static let settleSeconds = 1.0

    private let options: Options
    private let log: EventLog
    private var window: NSWindow!
    private var textView: NSTextView!
    private var timers: [Timer] = []
    private var signalSources: [any DispatchSourceSignal] = []
    private var keyMonitor: Any?
    private var activity: (any NSObjectProtocol)?

    private var keysSent = 0
    private var keysReceived = 0
    /// Events this process created that the monitor has not seen yet. Anything else is foreign.
    private var pending: [(timestamp: TimeInterval, characters: String)] = []
    private var unverified: (seq: Int, letter: String, lengthBefore: Int)?

    private var startPointer = NSPoint.zero
    private var loggedDisplacement = NSPoint.zero
    private var clipboardCount = 0
    /// Other processes' windows already above ours once launch settled. Nil until then.
    private var baselineAhead: Set<Int>?
    private var raised: Set<Int> = []
    private let parent = getppid()

    init(options: Options, log: EventLog) {
        self.options = options
        self.log = log
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // App Nap would slow the timers exactly when another app takes focus, which is the
        // moment that has to be measured.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Sampling focus, input and clipboard disturbances"
        )
        makeWindow()

        startPointer = NSEvent.mouseLocation
        clipboardCount = NSPasteboard.general.changeCount
        log.restartClock()
        log.write(
            "start",
            "\"wall\":\(Date().timeIntervalSince1970),\"pid\":\(getpid()),\"interval_ms\":\(options.intervalMs)",
            at: 0
        )

        // Observers and the monitor go in before activation so the launch events are logged too.
        observe()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] event in
            let timestamp = event.timestamp
            let characters = event.characters ?? ""
            MainActor.assumeIsolated { self.sawKey(timestamp: timestamp, characters: characters) }
            return event
        }
        handleSignals()

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)

        schedule(Double(options.intervalMs) / 1000, #selector(typeNextKey), repeats: true)
        schedule(1.0 / 60, #selector(sampleInput), repeats: true)
        schedule(0.1, #selector(sampleWindowOrder), repeats: true)
        schedule(options.duration, #selector(stop), repeats: false)
    }

    private func makeWindow() {
        let frame = NSRect(x: 0, y: 0, width: 520, height: 280)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Godspeed Sentinel"
        window.isReleasedWhenClosed = false

        textView = NSTextView(frame: frame)
        textView.isRichText = false
        textView.allowsUndo = false
        // Any substitution or completion would change the length and read as a missed key.
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.inlinePredictionType = .no
        window.contentView = textView
        window.center()
    }

    private func observe() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resignedActive),
                           name: NSApplication.didResignActiveNotification, object: NSApp)
        center.addObserver(self, selector: #selector(becameActive),
                           name: NSApplication.didBecomeActiveNotification, object: NSApp)
        center.addObserver(self, selector: #selector(resignedKey),
                           name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(becameKey),
                           name: NSWindow.didBecomeKeyNotification, object: window)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func resignedActive() { log.write("resign_active") }
    @objc private func becameActive() { log.write("become_active") }
    @objc private func resignedKey() { log.write("resign_key") }
    @objc private func becameKey() { log.write("become_key") }

    @objc private func frontChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        log.write("front", "\"own\":\(app?.processIdentifier == getpid())")
    }

    /// Common modes keep sampling alive while a menu or a window drag runs its own loop.
    private func schedule(_ interval: TimeInterval, _ selector: Selector, repeats: Bool) {
        let timer = Timer(timeInterval: interval, target: self, selector: selector,
                          userInfo: nil, repeats: repeats)
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    private func handleSignals() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [unowned self] in MainActor.assumeIsolated { self.stop() } }
            source.resume()
            signalSources.append(source)
        }
    }

    @objc private func typeNextKey() {
        verifyLastKey()
        trimText()

        let index = keysSent % Self.letters.count
        let letter = Self.letters[index]
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: timestamp,
            windowNumber: window.windowNumber, context: nil, characters: letter,
            charactersIgnoringModifiers: letter, isARepeat: false, keyCode: Self.keyCodes[index]
        ) else { return }

        keysSent += 1
        // A stray click can move the caret, and the check below expects the letter at the end.
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        unverified = (keysSent, letter, textView.string.utf16.count)
        pending.append((timestamp, letter))
        if pending.count > 64 { pending.removeFirst() }
        NSApp.sendEvent(event)
        DispatchQueue.main.async { [unowned self] in self.verifyLastKey() }
    }

    /// Runs on the turn after a send. The next send and `stop` call it too, so no key goes unjudged.
    private func verifyLastKey() {
        guard let key = unverified else { return }
        unverified = nil
        let text = textView.string
        if text.utf16.count == key.lengthBefore + 1 && text.hasSuffix(key.letter) {
            keysReceived += 1
            log.write("key", "\"seq\":\(key.seq),\"own\":true")
        } else {
            log.write("missed", "\"seq\":\(key.seq)")
        }
    }

    /// Only called between a verification and the next length reading, so the check never sees it.
    private func trimText() {
        let length = textView.string.utf16.count
        guard length > 400 else { return }
        textView.textStorage?.deleteCharacters(in: NSRange(location: 0, length: length - 200))
    }

    private func sawKey(timestamp: TimeInterval, characters: String) {
        if let index = pending.firstIndex(where: { abs($0.timestamp - timestamp) < 0.001 && $0.characters == characters }) {
            pending.remove(at: index)
        } else {
            log.write("key", "\"own\":false")
        }
    }

    @objc private func sampleInput() {
        let location = NSEvent.mouseLocation
        let displacement = NSPoint(x: location.x - startPointer.x, y: location.y - startPointer.y)
        if hypot(displacement.x - loggedDisplacement.x, displacement.y - loggedDisplacement.y) >= 0.5 {
            loggedDisplacement = displacement
            log.write("pointer", "\"dx\":\(Double(displacement.x)),\"dy\":\(Double(displacement.y))")
        }

        let count = NSPasteboard.general.changeCount
        if count != clipboardCount {
            clipboardCount = count
            log.write("clipboard", "\"count\":\(count)")
        }
    }

    /// Reads only window numbers, layers and owner pids. Titles and owner names are never touched.
    @objc private func sampleWindowOrder() {
        // Whoever started it is gone, so nobody will stop it, and it would keep the keyboard until its time is up.
        if getppid() != parent { stop() }
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }

        var ahead: [Int] = []
        var foundOwn = false
        for info in list {
            guard let number = info[kCGWindowNumber as String] as? Int else { continue }
            if number == window.windowNumber {
                foundOwn = true
                break
            }
            if info[kCGWindowLayer as String] as? Int == 0,
               let owner = info[kCGWindowOwnerPID as String] as? Int, owner != Int(getpid()) {
                ahead.append(number)
            }
        }
        // Without our window in the list (another Space, hidden) there is no order to compare.
        guard foundOwn else { return }

        guard let baseline = baselineAhead else {
            // Activation is asynchronous: right after launch the previous app is still above us,
            // and recording it now would hide a later raise of that very window.
            if ahead.isEmpty || log.elapsed >= Self.settleSeconds { baselineAhead = Set(ahead) }
            return
        }
        for number in ahead where !baseline.contains(number) && raised.insert(number).inserted {
            log.write("raise")
        }
    }

    @objc private func stop() {
        timers.forEach { $0.invalidate() }
        verifyLastKey()
        log.write("stop", "\"keys_sent\":\(keysSent),\"keys_received\":\(keysReceived)")
        log.close()
        exit(0)
    }
}

// Top-level code is main-actor isolated only in Swift 6 mode, and this file has to build in both.
MainActor.assumeIsolated {
    guard let options = parseOptions(Array(CommandLine.arguments.dropFirst())) else {
        fputs("usage: GodspeedSentinel --out <path> --duration <seconds> [--interval-ms 120]\n", stderr)
        exit(2)
    }
    guard let eventLog = EventLog(path: options.out) else {
        fputs("GodspeedSentinel: cannot create the output file: \(String(cString: strerror(errno)))\n", stderr)
        exit(1)
    }

    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    // NSApplication holds its delegate weakly; this global keeps it alive for the whole run.
    let sentinel = Sentinel(options: options, log: eventLog)
    application.delegate = sentinel
    application.run()
}
