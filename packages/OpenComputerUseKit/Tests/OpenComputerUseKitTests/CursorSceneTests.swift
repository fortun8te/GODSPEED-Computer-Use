import AppKit
import QuartzCore
import XCTest
@testable import OpenComputerUseKit

/// Composes the native cursor view and the real window artwork on a small, reproducible document.
/// No screenshots, window ordering or input. Also runs when the Mac has no recording permission.
@MainActor
final class CursorSceneTests: XCTestCase {
    private let size = CGSize(width: 472, height: 310)
    private let window = CGRect(x: 37, y: 38, width: 398, height: 234)
    private let radius: CGFloat = 16

    func testNativeComposition() throws {
        guard let directory = ProcessInfo.processInfo.environment["GODSPEED_SCENES"] else { return }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let saved = SoftwareCursorGlyphRenderer.style
        SoftwareCursorGlyphRenderer.style = .codex
        defer { SoftwareCursorGlyphRenderer.style = saved }
        for dark in [true, false] {
            for scale: CGFloat in [1, 2] {
                for sample in ["click", "type", "wait", "done", "fail", "drag", "key", "hover", "scroll", "sent", "uncertain"] {
                    let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    ctx.scaleBy(x: scale, y: scale)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                    defer { NSGraphicsContext.restoreGraphicsState() }
                    drawDocument(context: ctx, dark: dark, completed: sample == "done")
                    drawRim(context: ctx, scale: scale)
                    try drawPointer(context: ctx, scale: scale, sample: sample)
                    let image = try XCTUnwrap(ctx.makeImage())
                    let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    try data.write(to: root.appendingPathComponent("\(sample)-\(dark ? "dark" : "light")@\(Int(scale))x.png"))
                }
            }
        }
    }

    /// A deterministic 60 Hz walkthrough using the production motion math, cursor view
    /// and edge artwork. The document is synthetic. No timing claims come from this movie.
    func testNativeMotionPreview() throws {
        guard let directory = ProcessInfo.processInfo.environment["GODSPEED_SCENE_MOVIE"] else { return }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = SoftwareCursorGlyphRenderer.style
        let savedClock = SoftwareCursorGlyphRenderer.caretClock
        SoftwareCursorGlyphRenderer.style = .codex
        defer {
            SoftwareCursorGlyphRenderer.style = saved
            SoftwareCursorGlyphRenderer.caretClock = savedClock
        }
        let rate = 60.0
        let scale: CGFloat = 4
        let click = CGPoint(x: 68, y: 133)
        let textOrigin = CGPoint(x: 86, y: 101)
        let editorFont = NSFont.systemFont(ofSize: 14)
        func caret(_ text: String) -> CGPoint {
            let width = (text as NSString).size(withAttributes: [.font: editorFont]).width
            return CGPoint(x: textOrigin.x + width + 2, y: textOrigin.y)
        }
        func route(_ start: CGPoint, _ end: CGPoint, at time: Double, appear: Bool = false) -> CursorGlide {
            visualCursorPlanGlide(from: start, to: end, velocity: .zero, poseAngle: 0, screenFrame: window,
                                  dragging: false, changesDisplay: false, route: nil, at: time, speed: 1,
                                  queuedBehind: 0, fadesIn: appear)
        }
        let first = route(CGPoint(x: 286, y: 186), click, at: 0.08, appear: true)
        let second = route(click, caret("Check the captions"), at: 2.45)
        let suffix = " and audio"
        let pause = CursorRest(start: 6.05)
        let finish = CursorRetirement(start: 6.8, opacity: PureCursorLook.restAlpha)
        var codexPose = CodexCursorPose()
        var pose = CursorPoseDynamics()
        var typing = CursorTypingTransition()
        var caption = CursorCaption.Motion()
        for index in 0..<438 {
            try autoreleasepool {
                let t = Double(index) / rate
                SoftwareCursorGlyphRenderer.caretClock = { t }
                let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                defer { NSGraphicsContext.restoreGraphicsState() }
                context.scaleBy(x: scale, y: scale)
                let added = String(suffix.prefix(min(suffix.count, max(0, Int((t - 3.04) * 11)))))
                drawDocument(context: context, dark: true, completed: t > 0.76, suffix: added)
                context.saveGState()
                context.setAlpha(PureCursorLook.smooth((t - 0.12) / AgentWindowGlowStage.fadeIn)
                                 * (1 - PureCursorLook.smooth((t - 5.2) / AgentWindowGlowStage.fadeOut)))
                drawRim(context: context, scale: scale)
                context.restoreGState()

                let glide = t < second.startTime ? first : second
                let base = visualCursorRenderBaseHeading()
                let position = t < 3.04 ? glide.point(at: t) : caret("Check the captions" + added)
                let state = pose.advance(tip: position, velocity: glide.velocity(at: t),
                                         targetAngle: visualCursorGlideTargetAngle(glide, at: t, baseHeading: base),
                                         idleAngleOffset: 0, dt: 1 / rate, baseHeading: base, configuration: .fast(speed: 1))
                let elapsed = t - 0.68
                let active = elapsed >= 0 && elapsed < PureCursorLook.ringDuration
                let ring = active ? CursorClickRipple(progress: elapsed / PureCursorLook.ringDuration, strength: 1,
                                                      reducesMotion: false) : nil
                let press = active ? CodexCursorMotion.press(at: elapsed) : 0
                var status: CursorStatusFrame?
                switch t {
                case 0.43..<0.68: status = .init(kind: .hovering, age: t - 0.43)
                case 1.07..<1.73: status = .init(kind: .thinking, age: t - 1.07)
                case 1.73..<2.45: status = .init(kind: .done, age: t - 1.73)
                case 4.31..<4.72: status = .init(kind: .pressing, age: t - 4.31)
                case 4.72..<5.72: status = .init(kind: .done, age: t - 4.72)
                default: break
                }
                let editing = t >= 2.8 && t < 4.12
                typing.update(typing: editing, at: t, duration: PureCursorLook.typingDuration)
                caption.update(mark: CursorCaption.Mark.resolve(status: status?.kind, label: "⌘S", indicator: nil,
                                                                 awaitingDrop: false), at: t, reduced: false)
                let rest = pause.frame(at: t)
                let tip = SoftwareCursorPanelMetrics.tipAnchor
                let snapshot = try XCTUnwrap(SoftwareCursorOverlay.snapshotForTesting(
                    name: ProcessInfo.processInfo.environment["GODSPEED_SCENE_NAME"], status: status, ripple: ring, indicator: editing ? .init(feedback: .typing) : nil,
                    press: press, scale: scale, keyLabel: "⌘S", typingBlend: typing.value,
                    light: state.rotation * 4, captionOpacity: rest.caption, accessoryWidth: caption.width,
                    travel: codexPose.advance(glide: t >= glide.startTime && !glide.isFinished(at: t) ? glide : nil, at: t, dt: 1 / rate)))
                let frame = CGRect(origin: CGPoint(x: ((position.x - tip.x) * scale).rounded() / scale,
                                                    y: ((position.y - tip.y) * scale).rounded() / scale),
                                   size: SoftwareCursorPanelMetrics.size)
                context.setAlpha(first.alpha(at: t) * (t < finish.start ? rest.arrow : finish.alpha(at: t)))
                context.draw(try XCTUnwrap(snapshot.cgImage), in: frame)
                let url = folder.appendingPathComponent(String(format: "%04d.png", index))
                let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
                XCTAssertTrue(CGImageDestinationFinalize(writer))
            }
        }
    }

    private func drawRim(context ctx: CGContext, scale: CGFloat) {
        let view = AgentGlowView(frame: .zero)
        view.configure(windowSize: window.size, radius: radius, scale: scale)
        view.fade(to: 1, duration: 0, completion: nil)
        ctx.saveGState()
        let margin = AgentWindowGlowStage.margin
        ctx.translateBy(x: window.minX - margin, y: window.minY - margin)
        view.glowLayerForTesting.render(in: ctx)
        ctx.restoreGState()

    }

    private func drawPointer(context ctx: CGContext, scale: CGFloat, sample: String) throws {
        var tip = CGPoint(x: 68, y: 133)
        var status: CursorStatusFrame?
        var indicator: CursorInteractionIndicator?
        var ring: CursorClickRipple?
        var press: CGFloat = 0
        switch sample {
        case "click": ring = .init(progress: 0.26, strength: 1, reducesMotion: false); press = 0.56
        case "drag": indicator = .init(feedback: .drag); tip = CGPoint(x: 168, y: 137)
        case "type": indicator = .init(feedback: .typing); tip = CGPoint(x: 217, y: 134)
        case "sent": status = .init(kind: .delivered, age: 0.25)
        case "uncertain": status = .init(kind: .uncertain, age: 0.25)
        case "scroll": indicator = .init(feedback: .scroll(.init(dx: 0, dy: 80)))
        case "wait": status = .init(kind: .thinking, age: 0.72)
        case "done": status = .init(kind: .done, age: 0.43)
        case "fail": status = .init(kind: .failed, age: 0.46)
        case "hover": status = .init(kind: .hovering, age: 0.27)
        case "key": status = .init(kind: .pressing, age: 0.32)
        default: break
        }
        let snapshot = try XCTUnwrap(SoftwareCursorOverlay.snapshotForTesting(
            name: ProcessInfo.processInfo.environment["GODSPEED_SCENE_NAME"], status: status, ripple: ring, indicator: indicator, press: press, scale: scale, keyLabel: "⇧⌘S"))
        let hot = SoftwareCursorPanelMetrics.tipAnchor
        let box = CGRect(origin: CGPoint(x: ((tip.x - hot.x) * scale).rounded() / scale,
                                         y: ((tip.y - hot.y) * scale).rounded() / scale), size: SoftwareCursorPanelMetrics.size)
        ctx.draw(try XCTUnwrap(snapshot.cgImage), in: box)
    }

    private func drawDocument(context ctx: CGContext, dark: Bool, completed: Bool, suffix: String = "") {
        func rgb(_ hex: Int, _ a: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: a)
        }
        let bounds = CGRect(origin: .zero, size: size)
        let sky = (dark ? [0x11151e, 0x455366, 0x191c24] : [0x9ca5b0, 0xe7d7c1, 0x9ea5ae]).map { rgb($0) }
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: sky as CFArray, locations: [0, 0.6, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: bounds.width, y: bounds.height), options: [])
        let body = CGPath(roundedRect: window, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: rgb(0x000000, dark ? 0.52 : 0.24))
        ctx.addPath(body)
        ctx.setFillColor(rgb(dark ? 0x232326 : 0xfffefd))
        ctx.fillPath()
        ctx.restoreGState()
        let ink = dark ? 0xf6f5f2 : 0x1c1c1e
        func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
                  _ weight: NSFont.Weight = .regular, _ opacity: CGFloat = 1) {
            (string as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: NSColor(cgColor: rgb(ink, opacity))!])
        }
        for (i, c) in [0xff6057, 0xfdbc2c, 0x28c840].enumerated() {
            ctx.setFillColor(rgb(c))
            ctx.fillEllipse(in: CGRect(x: 54 + CGFloat(i * 19), y: 246, width: 12, height: 12))
        }
        for (index, symbol) in ["square.and.pencil", "square.and.arrow.up", "ellipsis.circle"].enumerated() {
            let item = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))?
                .withSymbolConfiguration(.init(paletteColors: [NSColor(cgColor: rgb(ink, 0.68))!]))
            item?.draw(in: CGRect(x: 337 + index * 32, y: 244, width: 16, height: 17))
        }
        text("Launch notes", 59, 196, 22, .bold)
        for (index, line) in ["Finish the storyboard", "Export the first cut", "Check the captions" + suffix].enumerated() {
            let y = CGFloat(165 - index * 32)
            let circle = CGRect(x: 60, y: y - 8, width: 16, height: 16)
            let checked = index == 0 || (index == 1 && completed)
            if checked {
                ctx.setFillColor(rgb(0xe4ac17))
                ctx.fillEllipse(in: circle)
                ctx.setLineCap(.round); ctx.setLineJoin(.round)
                ctx.setStrokeColor(rgb(0xffffff))
                ctx.setLineWidth(1.7)
                ctx.move(to: CGPoint(x: 64.5, y: y)); ctx.addLine(to: CGPoint(x: 67, y: y - 2.5))
                ctx.addLine(to: CGPoint(x: 71.5, y: y + 2.6)); ctx.strokePath()
            } else {
                ctx.setLineWidth(1.4)
                ctx.setStrokeColor(rgb(ink, 0.32))
                ctx.strokeEllipse(in: circle)
            }
            text(line, 86, y - 9, 14, .regular, checked ? 0.52 : 0.94)
        }
    }
}
