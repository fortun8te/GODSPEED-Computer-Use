import CoreGraphics
import Vision
import Foundation

enum LocalOCR {
    struct Match {
        let text: String
        /// Vision reports fractions from the bottom left.
        let bounds: CGRect
    }

    enum Scan {
        case missing
        case ambiguous
        case unavailable
        case point(CGPoint)
    }

    // One instance per captured window or crop. Never carry recognized text
    // into the next observation. Multiple queries share the same two passes.
    final class Page {
        private var passes: [Bool: [Match]] = [:]

        func scan(label: String, accurate: Bool, deadline: TimeInterval,
                  recognize: @escaping @Sendable () -> [Match]?) -> Scan {
            guard !RequestCancellation.requested, ProcessInfo.processInfo.systemUptime < deadline else { return .unavailable }
            if let matches = passes[accurate] { return LocalOCR.match(matches,label:label) }
            guard let matches = worker.read(deadline:deadline,recognize) else { return .unavailable }
            passes[accurate] = matches
            return LocalOCR.match(matches,label:label)
        }
    }

    private static let worker = Worker()

    /// A first Vision request can spend many seconds compiling on the ANE.
    /// Bound the caller's wait and keep the slot until the request really ends.
    final class Worker: Sendable {
        private let slot = DispatchSemaphore(value:1)
        private final class Output: @unchecked Sendable {
            let ready = DispatchSemaphore(value:0)
            var matches: [Match]?
        }

        /// `waits`: queue behind a read that is already running, up to the deadline, instead of giving up at once.
        func read(deadline: TimeInterval, waits: Bool = false, _ body: @escaping @Sendable () -> [Match]?) -> [Match]? {
            let clock = ProcessInfo.processInfo
            guard deadline.isFinite, clock.systemUptime < deadline, !RequestCancellation.requested,
                  slot.wait(timeout: .now() + (waits ? deadline - clock.systemUptime : 0)) == .success else { return nil }
            let output = Output()
            DispatchQueue.global(qos:.userInitiated).async { [slot] in
                output.matches = autoreleasepool(invoking:body)
                slot.signal()
                output.ready.signal()
            }
            while !RequestCancellation.requested {
                let left = deadline - clock.systemUptime
                guard left > 0 else { return nil }
                if output.ready.wait(timeout:.now()+min(0.05,left)) == .success {
                    return !RequestCancellation.requested && clock.systemUptime < deadline ? output.matches : nil
                }
            }
            return nil
        }
    }

    static func scan(_ image: CGImage, label: String, level: VNRequestTextRecognitionLevel) -> Scan {
        guard let matches = recognize(image,level:level) else { return .unavailable }
        return match(matches,label:label)
    }

    static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel) -> [Match]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        let matches = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { Match(text: $0.string, bounds: observation.boundingBox) }
        }
        return matches
    }

    static func match(_ matches: [Match], label: String) -> Scan {
        let found = matches.filter { VisionFallback.sameName($0.text, label) }
        guard found.count < 2 else { return .ambiguous }
        guard let box = found.first?.bounds, box.width > 0, box.height > 0,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(box) else { return .missing }
        return .point(CGPoint(x: box.midX, y: 1 - box.midY))
    }
}
