import CryptoKit
import Foundation

/// A provider may advise one action on one observation. The caller owns the
/// budget, target binding and the final dispatch. No frame bytes are retained.
struct RankedObservation {
    private let started: TimeInterval
    private let expires: TimeInterval
    private var imageDigest: SHA256.Digest?

    init(now: TimeInterval, deadline: TimeInterval, maximum: TimeInterval) {
        started = now
        expires = min(deadline, now + maximum)
    }

    func remaining(at now: TimeInterval) -> TimeInterval {
        guard now >= started, now < expires, !RequestCancellation.requested else { return 0 }
        return expires - now
    }

    mutating func recordImage(_ base64: String?) {
        imageDigest = base64.map { SHA256.hash(data: Data($0.utf8)) }
    }

    func accepts(_ state: String, now: () -> TimeInterval, read: () -> String?,
                 capture: () -> Data?) -> Bool {
        guard remaining(at: now()) > 0, let current = read(),
              current.utf8.elementsEqual(state.utf8), remaining(at: now()) > 0 else { return false }
        if let imageDigest {
            guard let image = capture(),
                  SHA256.hash(data: Data(image.base64EncodedString().utf8)) == imageDigest else { return false }
        }
        return remaining(at: now()) > 0
    }
}
