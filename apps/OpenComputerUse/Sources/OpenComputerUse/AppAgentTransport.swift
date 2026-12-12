import CoreFoundation
import Darwin
import Foundation
import OpenComputerUseKit

/// The app agent and its proxies exchange newline-terminated JSON. A partial
/// frame is never executable, even if it happens to contain valid JSON.
enum AppAgentWire {
    static let requestLimit = 16 * 1024 * 1024
    static let responseLimit = 64 * 1024 * 1024 // Also carries inline images.
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    static let deadlineKey = "deadlineUptime"
    // The local proxy and agent share the monotonic clock. Let the agent
    // finish a receipt and retire any outstanding input before socket expiry.
    static let drainMargin: TimeInterval = 4

    static func workDeadline(for request: [String: Any], at start: TimeInterval) throws -> TimeInterval {
        let cap = start + AppAgentSocketClient.responseTimeout - drainMargin
        guard let value = request[deadlineKey] else { return cap } // Legacy proxy
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue > start else {
            throw AppAgentRefusal(message: "Request deadline elapsed or invalid before dispatch. Nothing was sent.")
        }
        return min(cap, number.doubleValue)
    }

    static func wait(_ fd: Int32, event: Int32, until deadline: TimeInterval) throws {
        var item = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            let left = deadline - now
            guard left > 0 else { throw AppAgentResponseTimeout() }
            let ready = poll(&item, 1, Int32(ceil(min(86_400, left) * 1_000)))
            if ready > 0 {
                guard now < deadline else { throw AppAgentResponseTimeout() }
                return
            }
            if ready < 0 && errno != EINTR { throw AppAgentConnectionLost() }
        }
    }

    /// JSON-RPC keeps numeric and string IDs distinct, including in an error.
    /// NSNumber alone compares true equal to 1.
    static func matches(_ reply: [String: Any], id: Any) -> Bool {
        guard let line = reply["response"] as? String,
              let rpc = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              rpc["jsonrpc"] as? String == "2.0",
              (rpc["result"] != nil) != (rpc["error"] != nil) else { return false }
        if let sent = id as? String, let returned = rpc["id"] as? String {
            return sent.utf8.elementsEqual(returned.utf8)
        }
        guard let sent = id as? NSNumber, let returned = rpc["id"] as? NSNumber,
              CFGetTypeID(sent) != CFBooleanGetTypeID(), CFGetTypeID(returned) != CFBooleanGetTypeID()
        else { return false }
        return sent == returned
    }
}

/// One reader per descriptor. Preserve a following frame from the same read,
/// and use a single monotonic deadline across all chunks of a partial line.
final class AppAgentFrameReader {
    private let descriptor: Int32
    private let limit: Int
    private var bytes = [UInt8](repeating: 0, count: 16_384)
    private var offset = 0
    private var available = 0

    init(_ descriptor: Int32, limit: Int = AppAgentWire.requestLimit) {
        self.descriptor = descriptor
        self.limit = limit
    }

    func readLine(until deadline: TimeInterval? = nil) throws -> String? {
        var line = Data()
        var end = deadline
        while true {
            if offset == available {
                if let end { try AppAgentWire.wait(descriptor, event: POLLIN, until: end) }
                let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                if count == 0 && line.isEmpty { return nil }
                guard count > 0 else { throw AppAgentConnectionLost() }
                available = count
                offset = 0
            }
            let newline = bytes[offset..<available].firstIndex(of: 10)
            let next = newline ?? available
            guard line.count + next - offset <= limit else { throw AppAgentConnectionLost() }
            line.append(contentsOf: bytes[offset..<next])
            offset = next
            if newline != nil {
                offset += 1
                guard let frame = String(data: line, encoding: .utf8) else { throw AppAgentConnectionLost() }
                return frame
            }
            // An idle client may keep a connection, but cannot occupy it
            // indefinitely by sending a single incomplete request.
            if end == nil { end = AppAgentWire.now + AppAgentSocketClient.responseTimeout }
        }
    }
}

/// Own the socket until both the reader and the writer have drained. A
/// disconnect can interrupt I/O without closing a descriptor another thread
/// might still reference. Only the writer lock serializes busy and normal replies.
final class AppAgentChannel: @unchecked Sendable {
    let descriptor: Int32
    let reader: AppAgentFrameReader
    private let writer = NSLock()

    init(owning descriptor: Int32, readLimit: Int) {
        self.descriptor = descriptor
        reader = AppAgentFrameReader(descriptor, limit: readLimit)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var noSigpipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close(descriptor) }

    func interrupt() { shutdown(descriptor, SHUT_RDWR) }

    func sendFrame(_ data: Data, until deadline: TimeInterval) throws {
        try writer.withLock {
            var frame = data
            frame.append(10)
            try frame.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    guard AppAgentWire.now < deadline else { throw AppAgentResponseTimeout() }
                    let n = send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_DONTWAIT | MSG_NOSIGNAL)
                    if n > 0 { offset += n; continue }
                    if n < 0 && errno == EINTR { continue }
                    guard n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) else {
                        throw AppAgentConnectionLost()
                    }
                    try AppAgentWire.wait(descriptor, event: POLLOUT, until: deadline)
                }
            }
        }
    }

    func reply(_ object: [String: Any]) {
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
            guard data.count <= AppAgentWire.responseLimit else { throw AppAgentConnectionLost() }
            try sendFrame(data, until: AppAgentWire.now + AppAgentSocketClient.responseTimeout)
        } catch { interrupt() }
    }

    func readRequests(into requests: MCPRequestStream) {
        defer { requests.disconnect() }
        do {
            var initialDeadline: TimeInterval? = AppAgentWire.now + 5
            while let line = try reader.readLine(until: initialDeadline) {
                initialDeadline = nil
                let intake = autoreleasepool {
                    let envelope = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                    let rpc = envelope?["kind"] as? String == "mcp" ? envelope?["line"] as? String : nil
                    return requests.intake(line, rpcLine: rpc)
                }
                switch intake {
                case .accepted: continue
                case .busy:
                    if let response = MCPRequestStream.busyEnvelope(for: line) { reply(response) }
                case .closed: interrupt(); return
                }
            }
        } catch { interrupt() }
    }
}
