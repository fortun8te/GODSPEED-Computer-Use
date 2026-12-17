import Foundation

/// Connects shadow evaluation to the handoff. The handoff only hands over copies of requests it has
/// already decided on; the replay starts after the handoff returned, on its own queue, and its result
/// is written to a content-free log and nowhere else.
extension ShadowEvaluator {
    static let shared = ShadowEvaluator()

    /// One replay at a time, at background priority, so it yields to the next real request.
    private static let queue = DispatchQueue(label: "godspeed.shadow", qos: .background)

    /// The provider for this request, or nil. The master model-helper switch turns shadow mode off too.
    static func provider(environment: [String: String] = GodspeedSettings.environment,
                         primary: URL? = Referee.handoffURL) -> ShadowProvider? {
        guard ModelHelperPolicy.isEnabled(environment: environment) else { return nil }
        return ShadowProvider.configured(environment: environment, primary: primary)
    }

    func replayAfterHandoff(provider: ShadowProvider, handoff: String,
                            directory: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".godspeed")) {
        Self.queue.async { [self] in
            flush(provider: provider, handoff: handoff, send: Self.post,
                  now: { ProcessInfo.processInfo.systemUptime }, wall: { Date() },
                  log: { _ = ShadowLog.append($0.row, directory: directory, now: Date()) })
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// A redirect could leave the loopback interface. Refuse every one.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ShadowReply.none
        func set(_ reply: ShadowReply) { lock.withLock { value = reply } }
        func get() -> ShadowReply { lock.withLock { value } }
    }

    static func post(_ url: URL, _ body: [String: Any], _ timeout: TimeInterval) -> ShadowReply {
        guard ShadowProvider.isLoopback(url), let payload = try? JSONSerialization.data(withJSONObject: body) else { return .none }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, _ in
            defer { done.signal() }
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 503 { box.set(.busy) }
            else if status == 200, let data, data.count <= 65_536,
                    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { box.set(.answer(object)) }
        }
        task.resume()
        if done.wait(timeout: .now() + timeout) != .success { task.cancel() }
        return box.get()
    }
}
