import AppKit
import Foundation

private final class PassivePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class PassiveTextField: NSTextField {
    override var acceptsFirstResponder: Bool { false }
}

/// A passive, synthetic target for the actual app-agent transport. The receipt is produced
/// by the controls themselves, independently of any accessibility observation or tool reply.
@MainActor
final class ControlsFixture: NSObject, NSApplicationDelegate {
    let root: URL
    private var window: NSPanel!
    private var secondary: NSPanel?
    private let secondaryLevel = NSSlider(value: 71, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let level = NSSlider(value: 20, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let entry = PassiveTextField(string: "Initial")
    private let week = NSButton(checkboxWithTitle: "Week", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "Ready")
    private let scroller = NSScrollView()
    private let confirm = NSButton(title: "Confirm", target: nil, action: nil)
    private var actions: [String] = []
    private var writes: [Double] = []
    private var submissions: [[String: String]] = []
    private var activations = 0
    private var switches = 0
    private var lastPID: pid_t?
    private var lastWrite: Data?
    private let initialPoint = NSEvent.mouseLocation
    private var moved = false
    private var everKey = false
    private let launchTime = ProcessInfo.processInfo.systemUptime

    init(root: URL) { self.root = root }

    func applicationDidFinishLaunching(_ note: Notification) {
        let frame = NSScreen.screens.first!.visibleFrame
        window = PassivePanel(contentRect: CGRect(x: frame.midX - 220, y: frame.midY - 177, width: 440, height: 354),
                         styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Control verification"
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0.001
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        box.spacing = 12
        level.setAccessibilityLabel("Level")
        level.setAccessibilityIdentifier("level")
        level.target = self
        level.action = #selector(changed(_:))
        entry.setAccessibilityLabel("Note")
        entry.setAccessibilityIdentifier("note")
        week.target = self
        week.action = #selector(changed(_:))
        confirm.target = self
        confirm.action = #selector(changed(_:))
        confirm.isEnabled = false
        for view in [level as NSView, entry, scroller] {
            view.widthAnchor.constraint(equalToConstant: 398).isActive = true
        }
        let prepare = NSButton(title: "Prepare", target: self, action: #selector(changed(_:)))
        box.addArrangedSubview(status)
        box.addArrangedSubview(level)
        box.addArrangedSubview(entry)
        box.addArrangedSubview(NSStackView(views: [week, prepare, confirm]))
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = false
        scroller.scrollerStyle = .legacy
        scroller.heightAnchor.constraint(equalToConstant: 130).isActive = true
        scroller.setAccessibilityLabel("Records")
        scroller.setAccessibilityIdentifier("records")
        let page = NSView(frame: CGRect(x: 0, y: 0, width: 368, height: 1024))
        for i in 1...32 {
            let item = NSTextField(labelWithString: "Row \(i)")
            item.setFrameOrigin(CGPoint(x: 12, y: page.frame.height - CGFloat(i * 31)))
            page.addSubview(item)
        }
        scroller.documentView = page
        box.addArrangedSubview(scroller)
        window.contentView = box
        window.contentView?.layoutSubtreeIfNeeded()
        lastPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        window.orderBack(nil)
        if ProcessInfo.processInfo.environment["PROBE_SIBLING"] == "1" {
            let other = PassivePanel(contentRect: CGRect(x: frame.midX + 260, y: frame.midY - 120, width: 270, height: 190),
                                     styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            other.title = "Another window"
            other.hidesOnDeactivate = false
            other.isReleasedWhenClosed = false
            other.animationBehavior = .none
            other.hasShadow = false
            other.ignoresMouseEvents = true
            other.alphaValue = 0.001
            secondaryLevel.setAccessibilityLabel("Level")
            secondaryLevel.setAccessibilityIdentifier("level")
            secondaryLevel.frame = CGRect(x: 20, y: 80, width: 230, height: 28)
            other.contentView?.addSubview(secondaryLevel)
            other.orderBack(nil)
            secondary = other
        }
        scroller.contentView.scroll(to: NSPoint(x: 0, y: page.frame.height - scroller.contentView.bounds.height))
        scroller.reflectScrolledClipView(scroller.contentView)
        publish()
        Timer.scheduledTimer(timeInterval: 0.025, target: self, selector: #selector(publish), userInfo: nil, repeats: true)
    }

    @objc func changed(_ sender: NSControl) {
        if sender === level { writes.append(level.doubleValue) }
        if let button = sender as? NSButton {
            actions.append(button.title)
            if button === confirm {
                submissions.append(["note": entry.stringValue, "level": level.stringValue, "week": week.state == .on ? "yes" : "no"])
                status.stringValue = "Submitted \(submissions.count)"
                confirm.isEnabled = false
            } else if button !== week {
                status.stringValue = "Preparing"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    self?.confirm.isEnabled = true
                    self?.status.stringValue = "Prepared"
                    self?.publish()
                }
            }
        }
        publish()
    }

    @objc func activated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.processIdentifier == getpid() { activations += 1 }
        if app.processIdentifier != lastPID { switches += 1 }
        lastPID = app.processIdentifier
        publish()
    }

    @objc func publish() {
        moved = moved || initialPoint != NSEvent.mouseLocation
        everKey = everKey || window.isKeyWindow || secondary?.isKeyWindow == true
        let state: [String: Any] = [
            "hasLaunchDate": NSRunningApplication.current.launchDate != nil,
            "other_window": secondary?.windowNumber ?? -1, "other_level": secondaryLevel.doubleValue,
            "window": window.windowNumber, "level": level.doubleValue, "note": entry.stringValue, "week": week.state == .on,
            "confirm": confirm.isEnabled, "status": status.stringValue, "actions": actions, "writes": writes,
            "submissions": submissions, "scroll": scroller.verticalScroller?.doubleValue ?? -1,
            "app_switches": switches, "activated": activations, "active": NSApp.isActive, "key": everKey, "pointer_changed": moved
        ]
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != lastWrite {
            try? data.write(to: root.appendingPathComponent("receipt.json"), options: .atomic)
            lastWrite = data
        }
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("finish").path)
            || ProcessInfo.processInfo.systemUptime - launchTime > 150 { NSApp.terminate(nil) }
    }
}

@main
struct ControlApp {
    @MainActor static func main() {
        guard let path = ProcessInfo.processInfo.environment["PROBE_ROOT"] else { return }
        let app = NSApplication.shared
        let delegate = ControlsFixture(root: URL(fileURLWithPath: path, isDirectory: true))
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
