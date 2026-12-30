import AppKit
import QuartzCore
import XCTest
@testable import OpenComputerUseKit

/// An offscreen product film, with a fictional schedule and an unsent reply.
/// The renderer, spring clock, action marks, light pass and glyph are shared with the host.
@MainActor
final class GodspeedFilmTests: XCTestCase {
    func testProductFilm() throws {
        let env = ProcessInfo.processInfo.environment
        guard let output = env["GODSPEED_FILM"] else { throw XCTSkip("Set GODSPEED_FILM to a directory") }
        let root = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let saved = SoftwareCursorGlyphRenderer.style
        let clock = SoftwareCursorGlyphRenderer.caretClock
        defer { SoftwareCursorGlyphRenderer.style = saved; SoftwareCursorGlyphRenderer.caretClock = clock }
        SoftwareCursorGlyphRenderer.style = .codex
        let film = GodspeedFilm()
        let stills = env["GODSPEED_STILLS"] != nil
        for strip in [false, true] {
            let w = 1920, h = strip ? 660 : 1080
            let fps = strip ? 30 : 60
            let c = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4*w,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            c.scaleBy(x: 2, y: 2)
            let base = strip ? "feedback" : "godspeed-film"
            let pipe = Pipe(), encoder = Process()
            if !stills {
                encoder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                encoder.arguments = ["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pixel_format", "bgra",
                    "-video_size", "\(w)x\(h)", "-framerate", String(fps), "-i", "-", "-an", "-vf",
                    "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
                    "-c:v", "h264_videotoolbox", "-b:v", strip ? "5M" : "9M", "-color_primaries", "bt709",
                    "-color_trc", "bt709", "-colorspace", "bt709", "-movflags", "+faststart",
                    root.appendingPathComponent(base + ".mp4").path]
                encoder.standardInput = pipe
                try encoder.run()
            }
            defer {
                if !stills {
                    pipe.fileHandleForWriting.closeFile()
                    encoder.waitUntilExit()
                    XCTAssertEqual(encoder.terminationStatus, 0)
                }
            }
            let frames = strip ? [0, 37, 65, 98, 137] : [0, 73, 176, 254, 314, 359, 421, 473, 563, 650, 761, 849, 931, 1040]
            for i in 0..<(strip ? 6 : 18) * fps {
                try autoreleasepool {
                    let t = Double(i) / Double(fps)
                    SoftwareCursorGlyphRenderer.caretClock = { t }
                    let pose = film.advance(t)
                    if stills && !frames.contains(i) { return }
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
                    defer { NSGraphicsContext.restoreGraphicsState() }
                    c.saveGState()
                    if strip { film.strip(c, t) } else { film.draw(c, t, pose) }
                    c.restoreGState()
                    if frames.contains(i) {
                        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(c.makeImage()))
                        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                        try png.write(to: root.appendingPathComponent("\(base)-\(i).png"))
                    }
                    if !stills {
                        let raw = Data(bytesNoCopy: try XCTUnwrap(c.data), count: h*c.bytesPerRow, deallocator: .none)
                        try pipe.fileHandleForWriting.write(contentsOf: raw)
                    }
                }
            }
        }
    }
}

@MainActor
private final class GodspeedFilm {
    let atmosphere = HeroAtmosphere()
    let ink = 0x101C2B, muted = 0x69717C, blue = 0x116AEE
    var c: CGContext!
    var pose = CodexCursorPose()
    var art: [Int: AgentGlowView] = [:]
    var icons: [String: NSImage] = [:]
    let win = CGRect(x: 120, y: 62, width: 720, height: 360)
    let start = CGPoint(x: 472, y: 256)
    lazy var find = route(CGPoint(x: 706, y: 166), start, 4.12)
    lazy var reply = route(CGPoint(x: 672, y: 280), CGPoint(x: 329, y: 178), 9.40)
    let body = "Moved it to Friday at 10. See you then!"
    lazy var final: CursorGlide = {
        let width = (body as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:15), .kern:0]).width
        return route(CGPoint(x:329+width,y:178), CGPoint(x: 674, y: 126), 13.42)
    }()
    func route(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CursorGlide {
        visualCursorPlanGlide(from: a, to: b, velocity: .zero, poseAngle: 0, screenFrame: win,
            dragging: false, changesDisplay: false, route: nil, at: t, speed: 1, queuedBehind: 0, fadesIn: false)
    }
    func advance(_ t: Double) -> CursorTravelPose {
        let g = t < 9 ? find : t < 13.4 ? reply : final
        return pose.advance(glide: t >= g.startTime && t < g.endTime ? g : nil, at: t, dt: 1 / 60)
    }
    func ease(_ t: Double, _ start: Double, _ end: Double) -> Double {
        let x = min(1, max(0, (t-start)/(end-start)))
        return x*x*x*(10 + x*(-15 + 6*x))
    }
    func group(_ alpha: Double = 1, _ scale: Double = 1, _ dx: Double = 0, _ dy: Double = 0,
               around p: CGPoint = CGPoint(x:480, y:270), _ draw: () -> Void) {
        guard alpha > 0.001 else { return }
        c.saveGState()
        c.translateBy(x: dx+p.x, y: dy+p.y)
        c.scaleBy(x: scale, y: scale)
        c.translateBy(x: -p.x, y: -p.y)
        if alpha < 0.999 { c.setAlpha(alpha); c.beginTransparencyLayer(auxiliaryInfo: nil) }
        draw()
        if alpha < 0.999 { c.endTransparencyLayer() }
        c.restoreGState()
    }
    func rgb(_ hex: Int, _ alpha: Double = 1) -> CGColor { CursorGlass.color(hex, alpha) }
    func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ radius: Double, _ color: Int,
             _ opacity: Double = 1, border: Double = 0, shadow: Double = 0) {
        let r = CGRect(x: x, y: y, width: w, height: h)
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        c.saveGState()
        if shadow > 0 { c.setShadow(offset: .init(width: 0, height: -shadow*0.36), blur: shadow, color: rgb(0x132A56,0.22)) }
        c.setFillColor(rgb(color, opacity)); c.addPath(path); c.fillPath()
        c.restoreGState()
        if border > 0 { c.setStrokeColor(rgb(0x15243B,border)); c.setLineWidth(0.7); c.addPath(path); c.strokePath() }
    }
    @discardableResult
    func text(_ string: String, _ x: Double, _ cy: Double, _ size: Double, _ weight: NSFont.Weight = .regular,
              _ color: Int = 0x101C2B, center: Bool = false, tracking: Double = 0) -> Double {
        let attr = NSAttributedString(string:string, attributes:[.font: NSFont.systemFont(ofSize:size,weight:weight),
            .foregroundColor:NSColor(cgColor:rgb(color))!, .kern:tracking])
        let sz = attr.size()
        attr.draw(at: CGPoint(x:x-(center ? sz.width/2 : 0),y:cy-sz.height/2))
        return sz.width
    }
    func symbol(_ name: String, _ x: Double, _ y: Double, _ s: Double, _ color: Int) {
        let key = "\(name)-\(color)-\(s)"
        if icons[key] == nil {
            icons[key] = NSImage(systemSymbolName:name,accessibilityDescription:nil)?
                .withSymbolConfiguration(.init(pointSize:s,weight:.medium))?
                .withSymbolConfiguration(.init(paletteColors:[NSColor(cgColor:rgb(color))!]))
        }
        guard let image = icons[key] else { return }
        let factor = s / max(image.size.width,image.size.height)
        let w = image.size.width*factor, h = image.size.height*factor
        image.draw(in:CGRect(x:x-w/2,y:y-h/2,width:w,height:h))
    }
    func pointer(_ p: CGPoint, _ time: Double, scale: Double = 1.26, travel: CursorTravelPose = .init(),
                 click: Double = -1, state: CursorStatus? = nil, age: Double = 0,
                 action: CursorInteractionFeedback? = nil, typing: Double = 0, name: String? = nil) {
        group(1,scale,around:p) {
            let h = SoftwareCursorGlyphMetrics.tipAnchor
            let bounds = CGRect(x:p.x-h.x, y:p.y-h.y,width:126,height:126)
            let ring = click >= 0 && click < PureCursorLook.ringDuration
                ? CursorClickRipple(progress:click/PureCursorLook.ringDuration, strength:1, reducesMotion:false) : nil
            let depth = click >= 0 ? CodexCursorMotion.press(at:click) : 0
            let frame = state.map { CursorStatusFrame(kind:$0,age:age) }
            SoftwareCursorGlyphRenderer.draw(in:bounds,context:c,
                state:.init(rotation:0,cursorBodyOffset:.zero,fogOffset:.zero,fogOpacity:0,fogScale:1,clickProgress:depth),
                ripple:ring,indicator:action.map { .init(feedback:$0) },typingBlend:typing,status:frame,
                pillLabel:"⌘S",presentation:.init(name:name,pointerScale:1,light:sin(travel.tilt)*2,travel:travel))
        }
    }
    func edge(_ index: Int, _ t: Double) {
        guard t > 0 else { return }
        if art[index] == nil {
            let view = AgentGlowView(frame:.zero)
            view.configure(windowSize:win.size,radius:20,scale:2)
            view.fade(to:1,duration:0,completion:nil)
            view.illuminate()
            art[index] = view
        }
        guard let view = art[index] else { return }
        let root = view.glowLayerForTesting
        // CALayer.render samples the model tree. Sample the live rim keyframes at film time.
        if let layer = root.sublayers?.first?.sublayers?.first as? CAGradientLayer,
           let pass = view.specularPassForTesting as? CAAnimationGroup {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            let f = min(t/pass.duration,1)
            for case let track as CAKeyframeAnimation in pass.animations ?? [] {
                guard let times = track.keyTimes, let values = track.values,
                      let i = times.indices.dropFirst().first(where:{times[$0].doubleValue >= f}) else { continue }
                let a = times[i-1].doubleValue, b = times[i].doubleValue, q = (f-a)/(b-a)
                if track.keyPath == "opacity", let u = values[i-1] as? NSNumber, let v = values[i] as? NSNumber {
                    layer.opacity = Float(u.doubleValue*(1-q) + v.doubleValue*q)
                } else if let u = (values[i-1] as? NSValue)?.pointValue, let v = (values[i] as? NSValue)?.pointValue {
                    let point = CGPoint(x:u.x+(v.x-u.x)*q,y:u.y+(v.y-u.y)*q)
                    if track.keyPath == "startPoint" { layer.startPoint = point } else { layer.endPoint = point }
                }
            }
            CATransaction.commit()
        }
        c.saveGState()
        c.translateBy(x:win.minX-AgentWindowGlowStage.margin, y:win.minY-AgentWindowGlowStage.margin)
        c.setAlpha(ease(t,0,0.2))
        root.render(in:c)
        c.restoreGState()
    }
    func chrome(_ title: String, _ icon: String) {
        box(120,62,720,360,20,0xFFFFFF,0.982,border:0.14,shadow:39)
        for (i,color) in [0xFF6058,0xFFBD44,0x29C940].enumerated() {
            box(140+Double(i)*18,392,11,11,5.5,color,border:0.06)
        }
        symbol(icon,224,398,19,blue)
        text(title,241,398,14,.semibold)
        box(120,374,720,0.6,0,ink,0.12)
    }
    func event(_ x: Double, _ y: Double, _ title: String, _ hour: String, _ bg: Int, _ fg: Int, raised: Bool = false) {
        box(x,y,153,51,8,bg,1,shadow:raised ? 16 : 0)
        box(x+5,y+7,2.7,37,1.35,fg,0.80)
        text(title,x+14,y+33,13,.semibold,fg)
        text(hour,x+14,y+16,11.5,.regular,fg)
    }
    func calendar(_ t: Double, _ travel: CursorTravelPose) {
        chrome("Calendar","calendar")
        box(628,385,93,26,13,0xEFF1F5)
        symbol("chevron.left",644,398,12,muted); text("Today",675,398,12,.medium,ink,center:true)
        symbol("chevron.right",705,398,12,muted); symbol("plus",753,398,17,muted)
        symbol("magnifyingglass",798,398,17,muted)
        text("June",141,351,22,.semibold,ink,tracking:-0.8)
        text("2026",198,351,22,.light,muted,tracking:-0.6)
        for (i,day) in ["Tue 9","Wed 10","Thu 11","Fri 12"].enumerated() {
            let x = 181+166*Double(i)
            box(x,62,0.6,264,0,ink,0.10)
            text(day,x+82,310,14,.medium,i == 3 && t > 6.4 ? blue : muted,center:true)
        }
        for i in 0...3 {
            let y = 287-Double(i)*58
            box(168,y,672,0.55,0,ink,0.12)
            text(["10 AM","11 AM","Noon","1 PM"][i],147,y,10.5,.regular,muted,center:true)
        }
        event(187,174,"Studio sync","11 – 11:45 AM",0xEEE9FF,0x6944BF)
        event(519,116,"Lunch","12 – 1 PM",0xFBECD9,0x9E5708)
        event(685,174,"Research","11 AM – Noon",0xDDF4EE,0x237460)
        let drag = ease(t,5.45,6.52), lift = ease(t,5.25,5.48)*(1-ease(t,6.5,6.69))
        let x = 353 + 332*drag, y = 232+16*sin(drag * .pi)
        if lift > 0 {
            box(353,232,153,51,8,blue,0.08*lift)
            box(685,232,153,51,8,blue,0.12*lift,border:0.14)
        }
        group(1,1+0.04*lift,around:.init(x:x+76,y:y+25)) {
            event(x,y,"Design review","10 – 11 AM",0xDCEBFF,0x0957B9,raised:lift>0.04)
        }
        edge(0,t-3.98)
        let p = t < 5.25 ? find.point(at:t) : CGPoint(x:x+119,y:y+24)
        group(ease(t,4.05,4.25)*(1-ease(t,7.85,8.35))) {
            pointer(p,t,travel:travel,click:t-5.22,state:t>6.78 ? .done : nil,age:t-6.78,
                    action:lift>0.02 ? .drag : nil)
        }
    }
    func replyDraft(_ t: Double, _ travel: CursorTravelPose) {
        chrome("Mail","envelope")
        for (i,s) in ["archivebox","trash","arrowshape.turn.up.left","square.and.pencil"].enumerated() {
            symbol(s,668+44*Double(i),398,18,muted)
        }
        box(121,82,158,292,0,0xF3F6FB)
        box(132,333,135,29,8,0xDFE8F7)
        for (i,row) in [("tray","Inbox"),("doc","Drafts"),("paperplane","Sent"),("archivebox","Archive")].enumerated() {
            let y = 348-Double(i)*35
            symbol(row.0,150,y,16,blue)
            text(row.1,167,y,13,.medium)
        }
        box(279,62,0.6,312,0,ink,0.09)
        text("Design review",307,341,22,.semibold,ink,tracking:-0.55)
        box(308,279,38,38,19,0xE2DEFC)
        text("JK",327,298,14,.semibold,0x625CA0,center:true)
        text("Jules Kim",356,306,14,.semibold)
        text("To me",356,289,12,.regular,muted)
        text("9:42 AM",750,305,12,.regular,muted)
        text("Could we move our review to Friday at ten?",307,252,15)
        box(307,93,505,131,12,0xFFFFFF,border:0.16,shadow:7)
        symbol("arrowshape.turn.up.left",329,205,15,muted)
        text("Jules Kim",344,205,12,.medium,muted)
        let part = String(body.prefix(max(0,Int((t-10.45)*15))))
        let length = text(part,327,178,15,.regular)
        let writing = ease(t,10.04,10.23)*(1-ease(t,13.16,13.36))
        box(321,105,73,28,14,0xEEF1F5)
        symbol("paperplane.fill",337,119,14,muted)
        text("Send",350,119,12,.medium,muted)
        symbol("paperclip",418,119,16,muted)
        if t>=13.75 { text("Draft saved",701,119,12,.medium,muted); symbol("checkmark",785,119,13,blue) }
        edge(1,t-9.17)
        let origin = CGPoint(x:329+length,y:178)
        let p = t < 10.05 ? reply.point(at:t) : (t < 13.42 ? origin : final.point(at:t))
        group(ease(t,9.34,9.56)*(1-ease(t,14.73,15.10))) {
            pointer(p,t,travel:travel,click:t-10.02,state:t>13.82 ? .done : (t>13.28 ? .pressing : nil),
                    age:t>13.82 ? t-13.82 : t-13.28,action:writing>0 ? .typing : nil,typing:writing)
        }
    }
    func draw(_ ctx: CGContext, _ t: Double, _ travel: CursorTravelPose) {
        c = ctx
        atmosphere.draw(c,time:t)
        let intro = 1-ease(t,1.53,2.27), outro = ease(t,15.72,16.62)
        group(intro+outro,0.94+0.06*(intro+outro),0,26*(1-intro-outro)) {
            text("Godspeed",513,278,76,.semibold,ink,center:true,tracking:-2.7)
            var spark = CursorTravelPose()
            spark.tilt = 0.14*sin(t * .pi / 3)
            pointer(.init(x:268,y:304+3*cos(t * .pi/3)),t,scale:3.75,travel:spark)
            text("Computer use for Mac",480,213,21,.medium,0x35485B,center:true,tracking:-0.55)
        }
        let prompt = ease(t,1.72,2.38)*(1-ease(t,15.67,16.18))
        let up = ease(t,3.10,3.93)
        let finish = ease(t,14.03,14.42)
        group(prompt,1.05-0.18*up,0,210*up-18*(1-prompt)) {
            box(204,239,552,62,31,0x132130,0.96,shadow:24)
            symbol(finish>0.5 ? "checkmark.circle.fill" : "command",239,270,24,0xFFFFFF)
            let label = finish>0.5 ? "Moved to Friday at 10. Reply saved as a draft." : "Move design review to Friday at 10 and draft a reply."
            group(1-0.96*sin(.pi*finish)) { text(label,268,270,17,.medium,0xFFFFFF,tracking:-0.25) }
            if finish < 0.5 { for i in 0...2 {
                let r = 2.2+0.9*sin(6*t-Double(i)*0.9)
                box(713+8*Double(i)-r,270-r,2*r,2*r,r,0xE2F3FF,0.9)
            } }
        }
        let appear = ease(t,3.21,4.10), change = ease(t,8.19,9.21), leave = ease(t,15.0,15.86)
        let zoom = ease(t,4.42,5.27)*(1-ease(t,7.49,8.19))
        group(appear*(1-change),0.9+0.1*appear+0.125*zoom-0.08*change,-240*change,-90*(1-appear)-24*zoom) {
            calendar(t,travel)
        }
        let close = ease(t,9.56,10.46)*(1-ease(t,13.5,14.51))
        group(change*(1-leave),0.9+0.1*change+0.23*close-0.1*leave,230*(1-change)-65*close,-25*close-80*leave) {
            replyDraft(t,travel)
        }
    }
    func strip(_ ctx: CGContext, _ t: Double) {
        c = ctx
        box(0,0,960,330,0,0xFFFFFF)
        for i in 0..<3 {
            let x = Double(i)*324
            let tint = [0xDAD6FF,0xE6F3FF,0xCDF3E5][i]
            box(x,0,312,330,0,tint)
            c.saveGState(); c.clip(to:CGRect(x:x,y:0,width:312,height:330))
            for a in 0..<18 {
                for b in 0..<14 {
                    let fade = (sin(t * .pi/3 + Double(a+b)*0.42)+1)*0.14
                    box(x+6+Double(a)*18,81+Double(b)*18,2,2,1,0xFFFFFF,fade+0.22)
                }
            }
            let p = (t + Double(i)*0.6).truncatingRemainder(dividingBy:3)
            group(1,1,0,3*sin(t * .pi/3 + Double(i))) {
                switch i {
                case 0:
                    let on = ease(p,0.96,1.16)*(1-ease(p,2.38,2.82))
                    box(x+54,158,204,62,16,0xFFFFFF,0.97,border:0.10,shadow:22)
                    text("Sync files",x+73,189,19,.medium,ink,tracking:-0.5)
                    box(x+192,175,48,28,14,0xD1D4DF)
                    box(x+192,175,48,28,14,0x2BB978,on)
                    box(x+194+20*on,177,24,24,12,0xFFFFFF,shadow:4)
                    let f = ease(p,0.34,0.89)*(1-ease(p,1.6,2.47))
                    pointer(.init(x:x+155+55*f,y:135+52*f),t,scale:1.75,click:p-0.96)
                case 1:
                    box(x+43,155,226,65,16,0xFFFFFF,0.98,border:0.09,shadow:19)
                    let str = String("Design review".prefix(Int(13*ease(p,0.25,1.65)*(1-ease(p,2.52,2.96)))))
                    let width = text(str,x+65,187,21,.medium,ink,tracking:-0.45)
                    pointer(.init(x:x+68+width,y:187),t,scale:1.6,action:.typing,typing:1)
                default:
                    let f = ease(p,0.95,1.29)*(1-ease(p,2.52,2.95))
                    box(x+61,149,190,75,15,0xFFFFFF,border:0.08,shadow:23)
                    symbol("doc.fill",x+93,187,34,0x4C9FEE)
                    text("Brief.pdf",x+120,195,17,.medium)
                    text(f>0.8 ? "Saved" : "Saving…",x+120,175,13,.regular,muted)
                    box(x+120,159,98,3,1.5,0xE5E8ED)
                    box(x+120,159,98*(0.2+0.8*f),3,1.5,blue)
                    pointer(.init(x:x+181,y:157),t,scale:1.78,state:p<1.17 || p>2.51 ? .thinking : .done,
                            age:p<1.17 ? p : p>2.51 ? p-2.51 : (p-1.17)/1.34)
                }
            }
            text(["Click","Type","Verify"][i],x+156,48,19,.semibold,ink,center:true,tracking:-0.4)
            c.restoreGState()
        }
    }
}
