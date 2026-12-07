import Foundation
#if canImport(Network)
import Network
#endif

// MARK: - HTTP/1.1 messages (portable)

/// A parsed HTTP/1.1 request. Header names are lower-cased; repeated headers are joined with ", ".
struct HTTPRequest: Sendable {
    var method: String
    var target: String
    var version: String
    var headers: [String: String]
    var body: Data

    /// The target without its query string.
    var path: String { target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target }

    var keepAlive: Bool {
        let tokens = (headers["connection"] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if version == "HTTP/1.0" { return tokens.contains("keep-alive") }
        return !tokens.contains("close")
    }
}

struct HTTPResponse: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 431: return "Request Header Fields Too Large"
        case 501: return "Not Implemented"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Status \(status)"
        }
    }

    /// An error response whose body is a JSON-RPC error without an id.
    static func error(_ status: Int, code: Int = JSONRPCErrorCode.serverError, _ message: String,
                      headers: [String: String] = [:]) -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "application/json"
        return HTTPResponse(status: status, headers: h,
                            body: JSONRPC.errorResponse(id: nil, code: code, message: message).serialized())
    }

    func serialized(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}

enum HTTPParseResult: Sendable {
    case needMore
    case request(HTTPRequest)
    /// The connection must answer with this status and close.
    case failure(status: Int, message: String)
}

/// Incremental HTTP/1.1 request parser: request line, headers, `Content-Length` body. No chunked bodies.
struct HTTPRequestParser {
    static let maxHeaderBytes = 64 * 1024

    let maxBodyBytes: Int
    private var buffer: [UInt8] = []
    private var scanFrom = 0
    private var pending: (head: HTTPRequest, bodyStart: Int, length: Int)?

    init(maxBodyBytes: Int) { self.maxBodyBytes = maxBodyBytes }

    var bufferedByteCount: Int { buffer.count }

    /// The head of a request whose body is still arriving.
    var pendingHead: HTTPRequest? { pending?.head }

    /// Declared body length of a request whose head is parsed but whose body is still arriving.
    var pendingContentLength: Int? { pending?.length }

    /// Whether that pending request asked for `Expect: 100-continue`.
    var pendingExpectsContinue: Bool { pending?.head.headers["expect"]?.lowercased() == "100-continue" }

    mutating func append(_ data: Data) { buffer.append(contentsOf: data) }

    mutating func next() -> HTTPParseResult {
        if pending == nil {
            switch parseHead() {
            case .needMore: return .needMore
            case .failure(let s, let m): return .failure(status: s, message: m)
            case .request: break
            }
        }
        guard let p = pending else { return .needMore }
        guard buffer.count >= p.bodyStart + p.length else { return .needMore }
        var request = p.head
        request.body = Data(buffer[p.bodyStart..<(p.bodyStart + p.length)])
        buffer.removeFirst(p.bodyStart + p.length)
        pending = nil
        scanFrom = 0
        return .request(request)
    }

    private mutating func parseHead() -> HTTPParseResult {
        // Find the blank line that ends the header section.
        var end: Int?
        var i = max(0, scanFrom - 3)
        while i + 3 < buffer.count {
            if buffer[i] == 13, buffer[i + 1] == 10, buffer[i + 2] == 13, buffer[i + 3] == 10 { end = i; break }
            i += 1
        }
        guard let headerEnd = end else {
            scanFrom = buffer.count
            if buffer.count > Self.maxHeaderBytes { return .failure(status: 431, message: "Header section too large") }
            return .needMore
        }
        if headerEnd > Self.maxHeaderBytes { return .failure(status: 431, message: "Header section too large") }

        let head = String(decoding: buffer[0..<headerEnd], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        // Lines end only in CRLF; a bare CR or LF anywhere (request smuggling vector) is rejected.
        if lines.contains(where: { $0.utf8.contains(13) || $0.utf8.contains(10) }) {
            return .failure(status: 400, message: "Bare CR or LF in header section")
        }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            return .failure(status: 400, message: "Malformed request line")
        }
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .failure(status: 505, message: "HTTP version not supported")
        }

        var headers: [String: String] = [:]
        for line in lines {
            guard let first = line.first, first != " ", first != "\t", let colon = line.firstIndex(of: ":") else {
                return .failure(status: 400, message: "Malformed header line")
            }
            let name = line[..<colon]
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else {
                return .failure(status: 400, message: "Malformed header name")
            }
            let key = name.lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if let existing = headers[key] {
                if key == "content-length" || key == "host" {
                    if existing != value { return .failure(status: 400, message: "Conflicting \(key) headers") }
                    continue
                }
                headers[key] = existing + ", " + value
            } else {
                headers[key] = value
            }
        }

        if headers["transfer-encoding"] != nil {
            // RFC 9112 §6.1: a server that does not understand a transfer coding responds 501.
            return .failure(status: 501, message: "Transfer-Encoding is not supported; send Content-Length")
        }
        var length = 0
        if let cl = headers["content-length"] {
            guard !cl.isEmpty, cl.count <= 18, cl.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(cl) else {
                return .failure(status: 400, message: "Invalid Content-Length")
            }
            length = n
        }
        if length > maxBodyBytes {
            return .failure(status: 413, message: "Request body exceeds \(maxBodyBytes) bytes")
        }
        let request = HTTPRequest(method: String(parts[0]), target: String(parts[1]), version: version,
                                  headers: headers, body: Data())
        pending = (request, headerEnd + 4, length)
        return .request(request)
    }
}

// MARK: - Server

extension NSLock {
    /// `NSLocking.withLock` is not available in every Foundation this package builds against.
    @inline(__always)
    func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

public enum HTTPServerError: Error, Equatable, Sendable {
    case alreadyRunning
    case unsupportedPlatform
}

/// Listener lifecycle, reported through `HTTPServer.onStateChange`.
public enum ServerState: Equatable, Sendable {
    case stopped
    case starting
    case running(port: UInt16)
    /// The listener could not start or failed later (e.g. the port is busy); the server is no longer running.
    case failed(String)
}

/// Loopback-only HTTP/1.1 front end for `MCPServer` (MCP Streamable HTTP, JSON responses, no SSE).
///
/// Routing: Host/Origin validation (403) → path `/mcp` (404) → method POST (405) → concurrency cap (503) →
/// `MCPServer`. Bodies are capped per request (413) and in total across connections (503). Each request runs
/// in its own `Task`, cancelled if the client closes the connection before the response is written. The
/// listener uses `Network.framework` and exists on Apple platforms only; parsing and routing are portable and
/// testable through `respond(toRawRequest:)`.
public final class HTTPServer: @unchecked Sendable {
    public static let defaultMaxBodyBytes = 8 * 1024 * 1024
    public static let defaultMaxBufferedBytes = 32 * 1024 * 1024
    public static let endpointPath = "/mcp"
    /// Minimum interval between `onConnectionsChange` calls (≤ 4 Hz).
    static let connectionsNotifyInterval: TimeInterval = 0.25

    public let allowedHosts: Set<String>
    public let maxConcurrentRequests: Int
    public let maxBodyBytes: Int
    /// Total request-body bytes held across all connections; further bodies are refused with 503.
    public let maxBufferedBytes: Int
    /// Deadline for a complete request to arrive (also closes idle keep-alive connections) and for a response
    /// to be written (a client that never reads cannot pin a connection).
    public let readTimeout: TimeInterval
    /// Further connections are closed immediately.
    public let maxConnections: Int

    let mcp: MCPServer
    private let requestedPort: UInt16
    private let lock = NSLock()
    private var _boundPort: UInt16 = 0
    private var _isRunning = false
    private var _state: ServerState = .stopped
    private var inFlight = 0
    private var bufferedBodyBytes = 0
    private var _onStateChange: (@Sendable (ServerState) -> Void)?
    private var _onConnectionsChange: (@Sendable (Int) -> Void)?
    /// State callbacks are enqueued here while `lock` is held, so they arrive in the order of the changes.
    private let stateDelivery = DispatchQueue(label: "app.odak.mcp.http.state")
    /// Tests only: when non-nil, every state change is appended in change order.
    var stateChangeLog: [ServerState]? {
        get { lock.synchronized { _stateChangeLog } }
        set { lock.synchronized { _stateChangeLog = newValue } }
    }
    private var _stateChangeLog: [ServerState]?

    #if canImport(Network)
    let queue = DispatchQueue(label: "app.odak.mcp.http")
    private var listener: NWListener?
    /// Incremented for every `start()`; callbacks carry the generation they were created for and act only
    /// while it is still the current one.
    private var generation: UInt64 = 0
    private var listenerGeneration: UInt64 = 0
    private var startWaiter: StartWaiter?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private var connectionsNotifyPending = false
    #endif

    /// - Parameter port: port to bind on 127.0.0.1; 0 picks a free one (see `boundPort`).
    public init(port: UInt16 = 0, allowedHosts: Set<String> = ["127.0.0.1", "localhost"], server: MCPServer,
                maxConcurrentRequests: Int = 8, maxBodyBytes: Int = HTTPServer.defaultMaxBodyBytes,
                maxBufferedBytes: Int = HTTPServer.defaultMaxBufferedBytes,
                readTimeout: TimeInterval = 30, maxConnections: Int = 16) {
        self.requestedPort = port
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        self.mcp = server
        self.maxConcurrentRequests = maxConcurrentRequests
        self.maxBodyBytes = maxBodyBytes
        self.maxBufferedBytes = maxBufferedBytes
        self.readTimeout = readTimeout
        self.maxConnections = maxConnections
    }

    public var isRunning: Bool { lock.synchronized { _isRunning } }
    /// The port actually bound while running; 0 when stopped.
    public var boundPort: UInt16 { lock.synchronized { _boundPort } }
    public var state: ServerState { lock.synchronized { _state } }

    /// Called whenever `state` changes, including a listener failure after start.
    ///
    /// Deliveries are asynchronous: they run one at a time on a private serial queue, in the order of the
    /// changes, and may arrive after the call that made the change (`start()`, `stop()`) has returned. Once
    /// the queue drains, the last value delivered equals `state`. The callback is captured when the change
    /// happens, so deliveries already queued still arrive after this property is set to `nil`.
    public var onStateChange: (@Sendable (ServerState) -> Void)? {
        get { lock.synchronized { _onStateChange } }
        set { lock.synchronized { _onStateChange = newValue } }
    }

    /// Called on an arbitrary thread with the number of open connections after it changes, at most 4 times
    /// a second (the last value is always delivered). Because of that throttle, one trailing call (with
    /// count 0) may arrive up to 250 ms after `stop()`.
    public var onConnectionsChange: (@Sendable (Int) -> Void)? {
        get { lock.synchronized { _onConnectionsChange } }
        set { lock.synchronized { _onConnectionsChange = newValue } }
    }

    /// The number of open client connections.
    public var activeConnectionCount: Int {
        #if canImport(Network)
        return lock.synchronized { connections.count }
        #else
        return 0
        #endif
    }

    /// The port Host/Origin headers must name: the bound port, else the requested one (0 = any).
    var expectedPort: UInt16 { lock.synchronized { _boundPort != 0 ? _boundPort : requestedPort } }

    /// Parses one complete raw HTTP request, routes it and returns the raw response (always `Connection: close`).
    public func respond(toRawRequest raw: Data) async -> Data {
        var parser = HTTPRequestParser(maxBodyBytes: maxBodyBytes)
        parser.append(raw)
        switch parser.next() {
        case .request(let r):
            guard reserveBody(r.body.count) else {
                return HTTPResponse.error(503, "Server busy", headers: ["Retry-After": "1"]).serialized(keepAlive: false)
            }
            let response = await route(r)
            releaseBody(r.body.count)
            return response.serialized(keepAlive: false)
        case .failure(let status, let message):
            return HTTPResponse.error(status, message).serialized(keepAlive: false)
        case .needMore:
            return HTTPResponse.error(400, "Incomplete request").serialized(keepAlive: false)
        }
    }

    // MARK: Routing

    func route(_ r: HTTPRequest) async -> HTTPResponse {
        if let reason = rejectionReason(r) { return .error(403, reason) }
        guard r.path == Self.endpointPath else { return .error(404, "Not found; the MCP endpoint is \(Self.endpointPath)") }
        guard r.method == "POST" else {
            return .error(405, "Method not allowed; this server answers POST only (no SSE stream)", headers: ["Allow": "POST"])
        }
        guard acquireSlot() else {
            return .error(503, "Server busy", headers: ["Retry-After": "1"])
        }
        let answer = await mcp.handle(body: r.body, headers: r.headers)
        releaseSlot()
        return HTTPResponse(status: answer.status, headers: answer.headers, body: answer.body ?? Data())
    }

    private func acquireSlot() -> Bool {
        lock.synchronized {
            guard inFlight < maxConcurrentRequests else { return false }
            inFlight += 1
            return true
        }
    }

    private func releaseSlot() { lock.synchronized { inFlight -= 1 } }

    /// Reserves `n` bytes of the global request-body budget.
    func reserveBody(_ n: Int) -> Bool {
        guard n > 0 else { return true }
        return lock.synchronized {
            guard bufferedBodyBytes + n <= maxBufferedBytes else { return false }
            bufferedBodyBytes += n
            return true
        }
    }

    func releaseBody(_ n: Int) {
        guard n > 0 else { return }
        lock.synchronized { bufferedBodyBytes -= n }
    }

    /// DNS-rebinding and cross-site protection: `Host` must name an allowed host (and our port, if it names
    /// one); `Origin`, when present, must be `http://<allowed host>:<our port>`.
    func rejectionReason(_ r: HTTPRequest) -> String? {
        let port = expectedPort
        guard let hostHeader = r.headers["host"], let host = Self.splitHostPort(hostHeader) else {
            return "Forbidden: missing or invalid Host header"
        }
        guard allowedHosts.contains(host.host.lowercased()) else { return "Forbidden: Host not allowed" }
        if let p = host.port, port != 0, p != port { return "Forbidden: Host port mismatch" }

        if let origin = r.headers["origin"] {
            let lower = origin.lowercased()
            guard lower.hasPrefix("http://"),
                  let o = Self.splitHostPort(String(lower.dropFirst("http://".count))),
                  allowedHosts.contains(o.host) else {
                return "Forbidden: Origin not allowed"
            }
            if port != 0, o.port != port { return "Forbidden: Origin not allowed" }
        }
        return nil
    }

    /// Splits `host[:port]` or `[v6]:port`; `nil` if malformed.
    static func splitHostPort(_ s: String) -> (host: String, port: UInt16?)? {
        guard !s.isEmpty, !s.contains("/"), !s.contains(" ") else { return nil }
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.isEmpty { return (host, nil) }
            guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) else { return nil }
            return (host, p)
        }
        guard let colon = s.lastIndex(of: ":") else { return (s, nil) }
        guard let p = UInt16(s[s.index(after: colon)...]) else { return nil }
        let host = String(s[..<colon])
        return host.isEmpty ? nil : (host, p)
    }

    /// Tests only: waits until every state delivery queued so far has run.
    func flushStateDeliveries() { stateDelivery.sync {} }

    /// Records a state change and enqueues its delivery. Call with `lock` held.
    private func setState(_ s: ServerState) {
        _state = s
        _stateChangeLog?.append(s)
        let callback = _onStateChange
        stateDelivery.async { callback?(s) }
    }

    // MARK: Listener

    #if canImport(Network)
    /// Binds 127.0.0.1 and returns once the listener is ready (`boundPort` is then set). Throws if the port
    /// is busy, if the server already runs, or `CancellationError` if `stop()` (or task cancellation)
    /// intervenes before the listener is ready.
    public func start() async throws {
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        params.requiredInterfaceType = .loopback
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let port = NWEndpoint.Port(rawValue: requestedPort) ?? .any
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)

        let listener = try NWListener(using: params)
        let waiter = StartWaiter()
        let id: UInt64 = try lock.synchronized {
            guard self.listener == nil else { throw HTTPServerError.alreadyRunning }
            generation += 1
            self.listener = listener
            listenerGeneration = generation
            self.startWaiter = waiter
            setState(.starting)
            return generation
        }

        // Late callbacks from an older listener are ignored: every handler checks its generation.
        listener.stateUpdateHandler = { [weak self] state in self?.listenerStateChanged(state, id: id) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection, from: id)
        }
        // `stop()` may already have run (e.g. from an `onStateChange` callback); then the waiter has failed.
        if lock.synchronized({ isCurrent(id) }) { listener.start(queue: queue) }

        try await withTaskCancellationHandler {
            try await waiter.wait()
        } onCancel: { [weak self] in
            self?.abortStart(id: id)
        }
    }

    /// Stops listening and closes every connection (in-flight requests are cancelled). A pending `start()`
    /// throws `CancellationError`. `onStateChange` gets `.stopped`; `onConnectionsChange` may still get one
    /// trailing call (count 0) up to 250 ms later.
    public func stop() {
        let (l, waiter, open): (NWListener?, StartWaiter?, [HTTPConnection]) = lock.synchronized {
            let l = listener
            let w = startWaiter
            listener = nil
            startWaiter = nil
            _isRunning = false
            _boundPort = 0
            if l != nil { setState(.stopped) }
            let open = Array(connections.values)
            connections = [:]
            return (l, w, open)
        }
        l?.cancel()
        waiter?.finish(.failure(CancellationError()))
        if !open.isEmpty {
            queue.async { for c in open { c.close() } }
            connectionsChanged()
        }
    }

    private func isCurrent(_ id: UInt64) -> Bool {
        listener != nil && listenerGeneration == id  // call with `lock` held
    }

    private func abortStart(id: UInt64) {
        let starting = lock.synchronized { isCurrent(id) && startWaiter != nil }
        if starting { stop() }
    }

    private func listenerStateChanged(_ state: NWListener.State, id: UInt64) {
        switch state {
        case .ready:
            let ready: (UInt16, StartWaiter?)? = lock.synchronized {
                guard isCurrent(id), let listener else { return nil }
                let port = listener.port?.rawValue ?? 0
                _boundPort = port
                _isRunning = true
                setState(.running(port: port))
                let w = startWaiter
                startWaiter = nil
                return (port, w)
            }
            guard let ready else { return }
            ready.1?.finish(.success(()))
        case .failed(let error), .waiting(let error):
            listenerFailed(id: id, error: error)
        case .cancelled:
            // Our own `stop()` clears `listener` first, so only an unexpected cancellation gets here.
            listenerFailed(id: id, error: CancellationError())
        default:
            break
        }
    }

    private func listenerFailed(id: UInt64, error: Error) {
        let message = String(describing: error)
        let ended: (NWListener?, StartWaiter?, [HTTPConnection])? = lock.synchronized {
            guard isCurrent(id) else { return nil }
            let l = listener
            let w = startWaiter
            listener = nil
            startWaiter = nil
            _isRunning = false
            _boundPort = 0
            setState(.failed(message))
            let open = Array(connections.values)
            connections = [:]
            return (l, w, open)
        }
        guard let ended else { return }
        let open = ended.2
        ended.0?.cancel()
        ended.1?.finish(.failure(error))
        if !open.isEmpty {
            queue.async { for c in open { c.close() } }
            connectionsChanged()
        }
    }

    private func accept(_ nw: NWConnection, from id: UInt64) {
        let c = HTTPConnection(connection: nw, server: self, queue: queue)
        let admitted: Bool = lock.synchronized {
            guard isCurrent(id), _isRunning, connections.count < maxConnections else { return false }
            connections[ObjectIdentifier(c)] = c
            return true
        }
        guard admitted else { nw.cancel(); return }
        c.start()
        connectionsChanged()
    }

    func connectionClosed(_ c: HTTPConnection) {
        let removed = lock.synchronized { connections.removeValue(forKey: ObjectIdentifier(c)) != nil }
        if removed { connectionsChanged() }
    }

    /// Trailing-edge throttle: one notification per interval, carrying the latest count. No timer while idle.
    private func connectionsChanged() {
        let schedule: Bool = lock.synchronized {
            guard _onConnectionsChange != nil, !connectionsNotifyPending else { return false }
            connectionsNotifyPending = true
            return true
        }
        guard schedule else { return }
        queue.asyncAfter(deadline: .now() + Self.connectionsNotifyInterval) { [weak self] in
            guard let self else { return }
            let (count, callback) = self.lock.synchronized { () -> (Int, (@Sendable (Int) -> Void)?) in
                self.connectionsNotifyPending = false
                return (self.connections.count, self._onConnectionsChange)
            }
            callback?(count)
        }
    }
    #else
    /// Not available on this platform: the listener needs `Network.framework`.
    public func start() async throws { throw HTTPServerError.unsupportedPlatform }
    public func stop() {}
    #endif
}

#if canImport(Network)
/// One-shot result for `start()`; `finish` may run before or after `wait` and only the first result counts.
private final class StartWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    func wait() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let ready: Result<Void, Error>? = lock.synchronized {
                if let result { return result }
                continuation = c
                return nil
            }
            if let ready { c.resume(with: ready) }
        }
    }

    func finish(_ r: Result<Void, Error>) {
        let c: CheckedContinuation<Void, Error>?? = lock.synchronized {
            guard result == nil else { return .none }
            result = r
            defer { continuation = nil }
            return .some(continuation)
        }
        if case .some(let pending?) = c { pending.resume(with: r) }
    }
}

/// One TCP connection. All mutable state is confined to `queue` (Network callbacks are delivered there and
/// request tasks hop back to it).
final class HTTPConnection: @unchecked Sendable {
    /// After an error response the write side is closed and up to this much input is drained (for at most
    /// `drainTime`) so the client reads the response instead of a reset.
    static let drainBytes = 64 * 1024
    static let drainTime: TimeInterval = 1

    private let connection: NWConnection
    private weak var server: HTTPServer?
    private let queue: DispatchQueue
    private let timeoutInterval: TimeInterval
    private var parser: HTTPRequestParser
    private var inFlight: Task<Void, Never>?
    private var writing = false
    private var timeout: DispatchWorkItem?
    private var closed = false
    /// Global body budget held for the current request.
    private var reserved = 0
    private var continueSent = false
    private var draining = false
    private var drained = 0

    init(connection: NWConnection, server: HTTPServer, queue: DispatchQueue) {
        self.connection = connection
        self.server = server
        self.queue = queue
        self.timeoutInterval = server.readTimeout
        self.parser = HTTPRequestParser(maxBodyBytes: server.maxBodyBytes)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        armTimeout()
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if self.draining {
                self.drained += data?.count ?? 0
                if isComplete || error != nil || self.drained > Self.drainBytes { self.close(); return }
                self.receive()
                return
            }
            if let data, !data.isEmpty {
                self.parser.append(data)
                // Buffering bounds. While a request is being handled or its response written, input that
                // arrives (pipelined requests) may use at most `maxHeaderBytes`; beyond that the connection is
                // closed, which cancels the request. Otherwise a request is buffered up to its head plus its
                // body, and the body is charged to the global budget once the head is parsed.
                let busy = self.inFlight != nil || self.writing
                let limit = busy ? HTTPRequestParser.maxHeaderBytes : self.parser.maxBodyBytes + HTTPRequestParser.maxHeaderBytes
                if self.parser.bufferedByteCount > limit {
                    self.close()
                    return
                }
                self.processBuffer()
            }
            // EOF or error: the client is gone; cancel whatever it was waiting for.
            if isComplete || error != nil { self.close(); return }
            if !self.closed { self.receive() }
        }
    }

    private func processBuffer() {
        guard !closed, !draining, inFlight == nil, !writing, let server else { return }
        switch parser.next() {
        case .needMore:
            if let length = parser.pendingContentLength, length > 0, reserved == 0 {
                guard server.reserveBody(length) else {
                    rejectAndDrain(.error(503, "Server busy", headers: ["Retry-After": "1"]))
                    return
                }
                reserved = length
            }
            // 100 Continue only to HTTP/1.1 clients whose Host/Origin pass; a rejected one learns it now.
            if parser.pendingExpectsContinue, !continueSent, let head = parser.pendingHead {
                if let reason = server.rejectionReason(head) {
                    rejectAndDrain(.error(403, reason))
                    return
                }
                if head.version == "HTTP/1.1" {
                    continueSent = true
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
            }
        case .failure(let status, let message):
            rejectAndDrain(.error(status, message))
        case .request(let request):
            if reserved == 0, !request.body.isEmpty {
                guard server.reserveBody(request.body.count) else {
                    rejectAndDrain(.error(503, "Server busy", headers: ["Retry-After": "1"]))
                    return
                }
                reserved = request.body.count
            }
            timeout?.cancel()
            let keepAlive = request.keepAlive
            inFlight = Task {
                let response = await server.route(request)
                self.queue.async { self.finish(response, keepAlive: keepAlive) }
            }
        }
    }

    private func releaseReservation() {
        if reserved > 0 { server?.releaseBody(reserved) }
        reserved = 0
        continueSent = false
    }

    private func finish(_ response: HTTPResponse, keepAlive: Bool) {
        inFlight = nil
        releaseReservation()
        guard !closed else { return }
        writing = true
        armTimeout()  // write deadline
        connection.send(content: response.serialized(keepAlive: keepAlive), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.writing = false
            if error != nil || !keepAlive { self.close(); return }
            self.armTimeout()  // read deadline for the next request
            self.processBuffer()
        })
    }

    /// Sends an error response, half-closes, then drains briefly before cancelling.
    private func rejectAndDrain(_ response: HTTPResponse) {
        releaseReservation()
        draining = true
        writing = true
        armTimeout()  // write deadline
        connection.send(content: response.serialized(keepAlive: false), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.writing = false
            if error != nil { self.close(); return }
            self.armTimeout(after: Self.drainTime)
        })
    }

    private func armTimeout(after interval: TimeInterval? = nil) {
        guard !closed else { return }
        timeout?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.close() }
        timeout = item
        queue.asyncAfter(deadline: .now() + (interval ?? timeoutInterval), execute: item)
    }

    /// Idempotent; must run on `queue`.
    func close() {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        timeout = nil
        inFlight?.cancel()
        inFlight = nil
        releaseReservation()
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.connectionClosed(self)
    }
}
#endif
