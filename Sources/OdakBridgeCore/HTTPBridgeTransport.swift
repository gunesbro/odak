import Foundation
import LIFMCP
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `BridgeTransport` over URLSession to `http://127.0.0.1:<port>/mcp` (IPv4 loopback, as Odak binds; never
/// `localhost`, which may resolve to ::1 first). No proxy; long timeouts because a tool call (an export) may
/// take minutes before its single JSON response.
///
/// `@unchecked Sendable`: `URLSession` is thread-safe; the other properties are immutable.
public final class HTTPBridgeTransport: BridgeTransport, @unchecked Sendable {
    public let endpoint: String
    public let port: Int
    let url: URL
    let session: URLSession
    let probeTimeout: TimeInterval

    public init(port: Int, requestTimeout: TimeInterval = 3600, probeTimeout: TimeInterval = 1) {
        self.port = port
        endpoint = "http://127.0.0.1:\(port)/mcp"
        url = URL(string: endpoint)!
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = requestTimeout
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
        self.probeTimeout = probeTimeout
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func post(_ body: Data, headers: [String: String]) async throws -> BridgeHTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await send(request)
        let contentType = response.allHeaderFields.first { ($0.key as? String)?.lowercased() == "content-type" }?
            .value as? String
        return BridgeHTTPResponse(status: response.statusCode, contentType: contentType, body: data)
    }

    public func probe() async -> ProbeResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: probeTimeout)
        request.httpMethod = "GET"
        request.setValue(BridgeHeaders.accept, forHTTPHeaderField: "Accept")
        guard let result = try? await send(request) else { return .unreachable }
        return Self.classify(status: result.1.statusCode, body: result.0)
    }

    /// Odak answers `GET /mcp` with 405 and a JSON-RPC error body; anything else is another server.
    public static func classify(status: Int, body: Data) -> ProbeResult {
        guard status == 405, let value = try? JSONValue(parsing: body), value["jsonrpc"] == "2.0",
              value["error"] != nil else { return .notOdak(status: status) }
        return .odak
    }

    /// One request; cancelling the calling task cancels the URLSession task (the connection closes).
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let box = SessionTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let http = response as? HTTPURLResponse {
                        continuation.resume(returning: (data ?? Data(), http))
                    } else {
                        continuation.resume(throwing: BridgeError("No HTTP response."))
                    }
                }
                if box.set(task) {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// The URLSession task of one request, for cancellation from another thread.
private final class SessionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    /// Stores the task; false when the request was already cancelled (the task is then not started).
    func set(_ task: URLSessionTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        self.task = task
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}
