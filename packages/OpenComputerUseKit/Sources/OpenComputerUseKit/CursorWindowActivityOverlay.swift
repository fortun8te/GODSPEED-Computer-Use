import CoreGraphics

enum CursorWindowActivityGeometry {
    /// Do not clamp the corners to a display: a window can straddle screens and the
    /// halo must retain the same frame as that window, including its off-screen portion.
    static func appKitFrame(for frame: CGRect, mappings: [VisualCursorScreenMapping]) -> CGRect? {
        guard CursorRestingAnchor.isUsable(frame) else { return nil }
        let mapping = mappings.max { lhs, rhs in
            let a = frame.intersection(lhs.screenStateFrame)
            let b = frame.intersection(rhs.screenStateFrame)
            return (a.isNull ? 0 : a.width * a.height) < (b.isNull ? 0 : b.width * b.height)
        }
        guard let mapping, frame.intersects(mapping.screenStateFrame) else { return nil }
        return CGRect(x: mapping.appKitFrame.minX + frame.minX - mapping.screenStateFrame.minX,
                      y: mapping.appKitFrame.maxY - (frame.maxY - mapping.screenStateFrame.minY),
                      width: frame.width, height: frame.height)
    }

    struct Edges: Equatable {
        var left = false
        var right = false
        var bottom = false
        var top = false
        var fullScreen: Bool { left && right && bottom && top }

        func inset(_ rect: CGRect, by amount: CGFloat) -> CGRect {
            CGRect(x: rect.minX + (left ? amount : 0), y: rect.minY + (bottom ? amount : 0),
                   width: rect.width - (left ? amount : 0) - (right ? amount : 0),
                   height: rect.height - (bottom ? amount : 0) - (top ? amount : 0))
        }
    }

    /// Keep a flush edge visible. An adjoining display is part of the desktop, not
    /// a wall. A spanning window therefore never gets a seam at a monitor boundary.
    static func exposedEdges(of rect: CGRect, on displays: [CGRect]) -> Edges {
        let outside: CGFloat = 1.0
        func flush(_ point: CGPoint, inset: CGVector) -> Bool {
            let insidePoint = CGPoint(x: point.x + inset.dx, y: point.y + inset.dy)
            let outsidePoint = CGPoint(x: point.x - inset.dx, y: point.y - inset.dy)
            return displays.contains { $0.contains(insidePoint) } && !displays.contains { $0.contains(outsidePoint) }
        }
        return Edges(left: flush(CGPoint(x: rect.minX, y: rect.midY), inset: CGVector(dx: outside, dy: 0)),
                     right: flush(CGPoint(x: rect.maxX, y: rect.midY), inset: CGVector(dx: -outside, dy: 0)),
                     bottom: flush(CGPoint(x: rect.midX, y: rect.minY), inset: CGVector(dx: 0, dy: outside)),
                     top: flush(CGPoint(x: rect.midX, y: rect.maxY), inset: CGVector(dx: 0, dy: -outside)))
    }
}
