import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LocalWindowImage {
    static let maxSide = 1_280

    static func downscaled(_ image: CGImage, maxSide: Int = LocalWindowImage.maxSide) -> CGImage? {
        guard maxSide > 0 else { return nil }
        let side = max(image.width, image.height)
        guard side > maxSide else { return image }
        return resized(image,scale:Double(maxSide)/Double(side))
    }

    /// Only for read-only proposals. Enlarge small screen text without changing
    /// the coordinates returned to the caller or authorizing a click.
    static func searchDetail(_ image: CGImage) -> CGImage? {
        let side = max(image.width,image.height)
        let limit = VisionFallback.accurateOCRMaxSide
        if side <= limit/2 { return resized(image,scale:2) }
        return downscaled(image,maxSide:limit)
    }

    private static func resized(_ image: CGImage, scale: Double) -> CGImage? {
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Lossless PNG, used only for the local learning log's crop saves.
    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length <= 1_048_576 else { return nil }
        return data as Data
    }
}

/// Caches the loopback helper's advertised picture support across steps in a workflow.
final class RefereePictureCapabilityCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [URL: (supported: Bool, expires: TimeInterval)] = [:]

    func supports(_ url: URL, now: TimeInterval, probe: () -> Bool?) -> Bool {
        if let cached = lock.withLock({ entries[url] }), now < cached.expires {
            return cached.supported
        }
        let reply = probe()
        lock.withLock {
            entries = entries.filter { $0.value.expires > now }
            if entries.count >= 8, let oldest = entries.min(by: { $0.value.expires < $1.value.expires }) {
                entries.removeValue(forKey: oldest.key)
            }
            entries[url] = (reply == true, now + (reply == nil ? 1 : 15))
        }
        return reply == true
    }
}

/// Picture support is advertised by the helper. Older servers have a smaller text-only body limit.
enum RefereePicture {
    static func attachment(url: URL?, visionEnabled: Bool, state: String, remaining: TimeInterval?,
                           supportsPictures: (URL, TimeInterval) -> Bool, allowRichTree: Bool = false, thin: Bool? = nil,
                           capture: () -> Data?) -> String? {
        guard let url, HelperAutoStarter.isLoopback(url), visionEnabled, HandoffTool.observedWindowID(in: state) != nil,
              !PrivateEvidence.requiresMask(state),
              (remaining ?? .infinity) >= 1.2, allowRichTree || (thin ?? RefereeView.isThin(state)),
              supportsPictures(url.appendingPathComponent("health"), 0.15),
              let image = capture() else { return nil }
        return image.base64EncodedString()
    }
}
