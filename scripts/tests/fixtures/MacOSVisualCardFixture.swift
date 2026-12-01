import AppKit

@MainActor
final class VisualCard: NSView {
    override var isFlipped: Bool { true }
    let labels = ["Proof desk", "Print desk", "Review", "Review"]
    let boxes = [CGRect(x: 24, y: 20, width: 180, height: 48), CGRect(x: 246, y: 20, width: 180, height: 48),
                 CGRect(x: 24, y: 110, width: 180, height: 48), CGRect(x: 246, y: 110, width: 180, height: 48)]
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        for (text, rect) in zip(labels, boxes) {
            NSColor(white: 0.9, alpha: 1).setFill()
            rect.fill()
            (text as NSString).draw(at: CGPoint(x: rect.minX + 8, y: rect.minY + 9),
                                     withAttributes: [.font: NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.black])
        }
    }
}

@main
enum VisualCardFixture {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 460, height: 190),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Visual card fixture"
        let view = VisualCard()
        window.contentView = view
        window.orderBack(nil)
        window.displayIfNeeded()
        let rectangles = view.boxes.map { local -> [CGFloat] in
            let rect = window.convertToScreen(view.convert(local, to: nil))
            return [(rect.minX-window.frame.minX)/window.frame.width, (window.frame.maxY-rect.maxY)/window.frame.height,
                    rect.width/window.frame.width, rect.height/window.frame.height]
        }
        let data = try JSONSerialization.data(withJSONObject: ["window":window.windowNumber, "rectangles":rectangles])
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
        withExtendedLifetime(window) { app.run() }
    }
}
