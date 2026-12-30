import AppKit

// The practice window for scripts/godspeed_taskset.py. Everything a job is scored on is written to
// state.json by the controls themselves, never by accessibility, so a driver cannot vouch for itself.
// The runner writes {"serial": n} to command.json to start a clean round.

/// A link the way System Settings draws some: it has the link role, no press action, and only a real
/// click opens it.
final class BareLink: NSView {
    var opened: () -> Void = {}
    override func draw(_ dirtyRect: NSRect) {
        NSAttributedString(string: "More details", attributes: [
            .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: 13),
        ]).draw(at: NSPoint(x: 2, y: 3))
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) { if event.clickCount == 1 { opened() } }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .link }
    override func accessibilityLabel() -> String? { "More details" }
    override func accessibilityActionNames() -> [NSAccessibility.Action] { [] }
}

@MainActor
final class Practice: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let root: URL
    private var window: NSWindow!
    private var serial = 0
    private var input = "", left = 0, answer = -1
    private let result = NSTextField(labelWithString: "Result: none")
    private let document = NSTextView(frame: NSRect(x: 0, y: 0, width: 260, height: 70))
    private let nickname = NSTextField(string: "")
    private let weekly = NSButton(checkboxWithTitle: "Weekly", target: nil, action: nil)
    private let priority = NSPopUpButton()
    private let level = NSSlider(value: 20, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let table = NSTableView()
    private let files = (1...6).map { "report-\($0).txt" }
    private let prepare = NSButton(title: "Prepare", target: nil, action: nil)
    private let confirm = NSButton(title: "Confirm", target: nil, action: nil)
    private let progress = NSTextField(labelWithString: "Idle")
    private var confirms = 0
    private let guest = NSTextField(string: ""), date = NSTextField(string: "")
    private let formNote = NSTextField(labelWithString: "")
    private var bookings: [[String: String]] = []
    private var refusals = 0
    private let records = NSScrollView()
    private let linkNote = NSTextField(labelWithString: "Details closed")
    private var linkOpens = 0
    private var detailsPresses = 0
    private let detailsNote = NSTextField(labelWithString: "Preview hidden")
    private var activations = 0
    private var desktopSwitches = 0
    private var last: Data?
    private let started = ProcessInfo.processInfo.systemUptime

    init(root: URL) { self.root = root }

    private func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
        view.frame = NSRect(x: x, y: y, width: w, height: h)
        window.contentView!.addSubview(view)
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 600, height: 560),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Godspeed Practice"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none

        for (index, title) in ["Digit 2", "Digit 3", "Digit 4", "Digit 7", "Multiply", "Equals"].enumerated() {
            place(button(title, #selector(key(_:))), 16 + CGFloat(index) * 94, 518, 90, 28)
        }
        place(result, 16, 494, 260, 18)

        let page = NSScrollView()
        page.borderType = .bezelBorder
        document.isRichText = false
        document.setAccessibilityLabel("Notes")
        page.documentView = document
        place(page, 16, 410, 270, 76)
        nickname.setAccessibilityLabel("Nickname")
        place(nickname, 16, 376, 270, 24)
        place(weekly, 16, 344, 90, 22)
        priority.addItems(withTitles: ["Low", "Normal", "High"])
        priority.setAccessibilityLabel("Priority")
        place(priority, 120, 342, 166, 26)
        level.setAccessibilityLabel("Level")
        place(level, 16, 310, 270, 24)

        let column = NSTableColumn(identifier: .init("file"))
        column.width = 240
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Files")
        let list = NSScrollView()
        list.borderType = .bezelBorder
        list.documentView = table
        place(list, 310, 344, 270, 142)

        prepare.target = self; prepare.action = #selector(startPreparing)
        confirm.target = self; confirm.action = #selector(finish)
        place(prepare, 310, 306, 90, 28)
        place(confirm, 404, 306, 90, 28)
        place(progress, 500, 310, 90, 18)

        guest.setAccessibilityLabel("Guest")
        date.setAccessibilityLabel("Date")
        place(guest, 16, 262, 160, 24)
        place(date, 184, 262, 160, 24)
        place(button("Save booking", #selector(save)), 352, 260, 120, 28)
        place(formNote, 16, 236, 560, 18)

        // Overlay scrollers and no page action: the window that made a whole page end as uncertain.
        records.hasVerticalScroller = true
        records.scrollerStyle = .overlay
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 330, height: 150))
        text.isEditable = false
        text.string = (1...200).map { "Record \($0)" }.joined(separator: "\n")
        text.sizeToFit()
        text.setAccessibilityLabel("Records")
        records.documentView = text
        place(records, 16, 60, 340, 160)

        let link = BareLink()
        link.opened = { [weak self] in
            guard let self else { return }
            linkOpens += 1
            linkNote.stringValue = "Details open"
            publish()
        }
        place(link, 380, 190, 120, 24)
        place(linkNote, 380, 164, 180, 18)

        if ProcessInfo.processInfo.environment["GODSPEED_PRACTICE_COMMANDS"] == "1" {
            place(button("Details", #selector(showDetails)), 380, 122, 120, 26)
            place(detailsNote, 380, 98, 206, 18)
        }

        clear()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(desktopSwitched),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        window.orderBack(nil)
        Timer.scheduledTimer(timeInterval: 0.02, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
    }

    @objc private func showDetails() {
        detailsPresses += 1
        detailsNote.stringValue = "Preview available"
        publish()
    }

    private func clear() {
        detailsPresses = 0
        detailsNote.stringValue = "Preview hidden"
        (input, left, answer, confirms, refusals, linkOpens) = ("", 0, -1, 0, 0, 0)
        result.stringValue = "Result: none"
        document.string = ""
        nickname.stringValue = ""
        weekly.state = .off
        priority.selectItem(at: 0)
        level.doubleValue = 20
        table.deselectAll(nil)
        prepare.isEnabled = true
        confirm.isEnabled = false
        progress.stringValue = "Idle"
        guest.stringValue = ""; date.stringValue = ""; formNote.stringValue = ""
        bookings = []
        records.contentView.scroll(to: .zero)
        records.reflectScrolledClipView(records.contentView)
        linkNote.stringValue = "Details closed"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: files[row])
    }

    @objc private func key(_ sender: NSButton) {
        switch sender.title {
        case "Multiply": left = Int(input) ?? 0; input = ""
        case "Equals":
            answer = left * (Int(input) ?? 0)
            result.stringValue = "Result: \(answer)"
        default: input += sender.title.suffix(1)
        }
        publish()
    }

    @objc private func startPreparing() {
        prepare.isEnabled = false
        progress.stringValue = "Preparing"
        let round = serial
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, round == serial else { return }
            progress.stringValue = "Ready"
            confirm.isEnabled = true
            publish()
        }
        publish()
    }

    @objc private func finish() {
        confirms += 1
        confirm.isEnabled = false
        progress.stringValue = "Confirmed"
        publish()
    }

    @objc private func save() {
        guard date.stringValue.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            refusals += 1
            formNote.stringValue = "Date must look like 2027-01-31"
            publish()
            return
        }
        bookings.append(["guest": guest.stringValue, "date": date.stringValue])
        formNote.stringValue = "Booking saved"
        publish()
    }

    @objc private func activated(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.processIdentifier == getpid() { activations += 1 }
    }

    @objc private func desktopSwitched() { desktopSwitches += 1 }

    @objc private func tick() {
        if let data = try? Data(contentsOf: root.appendingPathComponent("command.json")),
           let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let next = command["serial"] as? Int, next > serial {
            serial = next
            clear()
        }
        publish()
        // Never outlive a runner that died.
        if getppid() == 1 || ProcessInfo.processInfo.systemUptime - started > 1800 { exit(0) }
    }

    private func publish() {
        let state: [String: Any] = [
            "serial": serial, "window": window.windowNumber, "answer": answer, "notes": document.string,
            "nickname": nickname.currentEditor()?.string ?? nickname.stringValue,
            "weekly": weekly.state == .on, "priority": priority.titleOfSelectedItem ?? "",
            "level": level.doubleValue, "file": table.selectedRow >= 0 ? files[table.selectedRow] : "",
            "confirms": confirms, "bookings": bookings, "refusals": refusals,
            "scroll": Double(records.contentView.bounds.origin.y), "page": Double(records.contentView.bounds.height),
            "link": linkOpens, "details": detailsPresses, "activations": activations,
            "switches": desktopSwitches, "away": !window.isOnActiveSpace,
            // A driver may make the app believe it is active; what counts is who macOS has in front.
            "front": NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != last else { return }
        try? data.write(to: root.appendingPathComponent("state.json"), options: .atomic)
        last = data
    }
}

@main
struct PracticeApp {
    @MainActor static func main() {
        guard CommandLine.arguments.count == 2 else { return }
        let app = NSApplication.shared
        let delegate = Practice(root: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
