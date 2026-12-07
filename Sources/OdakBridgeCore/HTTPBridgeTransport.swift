import Foundation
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
    let url: URL
    let session: URLSession
    let probeTimeout: TimeInterval

    public init(port: Int, requestTimeout: TimeInterval = 3600, probeTimeout: TimeInterval = 1) {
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

    public func probe() async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: probeTimeout)
        request.httpMethod = "GET"
        request.setValue(BridgeHeaders.accept, forHTTPHeaderField: "Accept")
        return (try? await send(request)) != nil
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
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
            task.resume()
        }
    }
}
