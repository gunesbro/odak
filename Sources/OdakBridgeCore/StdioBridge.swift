import Foundation
import LIFMCP

/// One HTTP response from Odak's MCP endpoint.
public struct BridgeHTTPResponse: Equatable, Sendable {
    public var status: Int
    public var contentType: String?
    public var body: Data

    public init(status: Int, contentType: String? = "application/json", body: Data = Data()) {
        self.status = status
        self.contentType = contentType
        self.body = body
    }
}

/// What answers at the endpoint.
public enum ProbeResult: Equatable, Sendable {
    /// Odak (its `GET /mcp` answers 405 with a JSON-RPC error body).
    case odak
    /// Some other HTTP server holds the port.
    case notOdak(status: Int)
    /// Nothing answers.
    case unreachable
}

/// How the bridge reaches Odak: one POST per message, and a probe that tells what answers.
public protocol BridgeTransport: Sendable {
    /// "http://127.0.0.1:<port>/mcp".
    var endpoint: String { get }
    var port: Int { get }
    /// POSTs one JSON-RPC message. Throws only for transport failures (refused, reset, timed out, cancelled);
    /// every HTTP status, 4xx and 5xx included, is a response. Cancelling the calling task cancels the request
    /// (the server sees the connection drop, its cancellation signal).
    func post(_ body: Data, headers: [String: String]) async throws -> BridgeHTTPResponse
    /// `GET /mcp`: Odak answers 405 with a JSON-RPC body.
    func probe() async -> ProbeResult
}

/// Starts Odak when its endpoint does not answer.
public protocol BridgeLauncher: Sendable {
    func launch() async throws
}

/// A failure the bridge reports as a JSON-RPC error; `message` is for people.
public struct BridgeError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }

    public static func notOdak(port: Int) -> BridgeError {
        BridgeError("Something else is using port \(port); it is not Odak. Change the port in Odak ▸ Settings ▸ "
            + "Agents and pass --port.")
    }
}

/// A counting semaphore for tasks (no thread blocks while waiting).
actor AsyncSemaphore {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int) { available = count }

    func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// The stdio side of `odak-mcp`: turns each line read from stdin into at most one line for stdout.
///
/// - `submit(line:)` is called once per line, in input order; it registers the request at once and returns a
///   task that yields the reply. Requests then run concurrently, at most `maxInFlight` POSTs at a time.
/// - Requests are forwarded as POSTs with the transport headers (`BridgeHeaders`); the response body is
///   passed through unchanged (HTTP 4xx/5xx bodies that carry a JSON-RPC error included; a server error
///   without an id gets the request's id).
/// - Notifications are forwarded and produce no output. `notifications/cancelled` cancels the request it
///   names: its HTTP request is cancelled (the server sees the dropped connection, its cancellation signal)
///   and no reply is written for it.
/// - JSON-RPC responses from the client produce nothing (Odak sends no server-to-client requests).
/// - Lines that are not UTF-8 or not JSON get -32700; a line over `maxLineBytes` gets -32600 "Request too
///   large" (`tooLargeLine(prefix:)`).
/// - A transport failure becomes a JSON-RPC error (-32000) for that id; a server on the port that is not
///   Odak is named as such.
/// - Before the first forwarded message the bridge makes sure Odak answers, launching it if allowed and
///   polling up to `readyTimeout`. After a transport failure it checks again on the next message.
public actor StdioBridge {
    public nonisolated let transport: any BridgeTransport
    let launcher: (any BridgeLauncher)?
    let readyTimeout: Duration
    let pollInterval: Duration
    let log: @Sendable (String) -> Void
    private let slots: AsyncSemaphore

    /// The server's body cap: a longer line would only travel to Odak to be refused with 413.
    public static let maxLineBytes = HTTPServer.defaultMaxBodyBytes
    public static let defaultMaxInFlight = 8

    /// The legacy protocol version `initialize` negotiated, sent as `MCP-Protocol-Version` on later legacy
    /// messages.
    public private(set) var negotiatedVersion: String?
    private var readiness: Task<Void, Error>?
    /// Requests in flight by JSON-RPC id (for `notifications/cancelled`).
    private var running: [JSONValue: Task<Data?, Never>] = [:]

    public static let transportErrorCode = JSONRPCErrorCode.serverError

    public init(transport: any BridgeTransport, launcher: (any BridgeLauncher)?,
                readyTimeout: Duration = .seconds(10), pollInterval: Duration = .milliseconds(200),
                maxInFlight: Int = StdioBridge.defaultMaxInFlight,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.transport = transport
        self.launcher = launcher
        self.readyTimeout = readyTimeout
        self.pollInterval = pollInterval
        self.slots = AsyncSemaphore(max(1, maxInFlight))
        self.log = log
    }

    /// The reply line for one input line (without the newline), or nil when nothing is written.
    public func handle(line: Data) async -> Data? {
        await submit(line: line).value
    }

    /// Registers one input line (call in input order) and returns the task that produces its reply line.
    public func submit(line: Data) -> Task<Data?, Never> {
        let body = Self.trimmed(line)
        guard !body.isEmpty else { return Self.done(nil) }
        guard String(data: body, encoding: .utf8) != nil else {
            log("odak-mcp: input line is not UTF-8 (\(body.count) bytes)")
            return Self.done(Self.errorLine(id: nil, code: JSONRPCErrorCode.parseError, message: "Parse error: not UTF-8"))
        }
        let message: JSONValue
        do {
            message = try JSONValue(parsing: body)
        } catch {
            log("odak-mcp: unparsable input line (\(body.count) bytes): \(error)")
            return Self.done(Self.errorLine(id: nil, code: JSONRPCErrorCode.parseError, message: "Parse error"))
        }
        guard case .object(let object) = message else {
            return Self.done(Self.errorLine(id: nil, code: JSONRPCErrorCode.invalidRequest,
                                            message: "Invalid Request: send one JSON-RPC object per line (batches are not supported)"))
        }
        guard let method = object["method"]?.stringValue else {
            return Self.done(nil)   // a JSON-RPC response from the client; Odak never sends it requests
        }
        let id = object["id"]
        if method == "notifications/cancelled" {
            if let target = object["params"]?["requestId"], let task = running.removeValue(forKey: target) {
                log("odak-mcp: cancelling request \(String(decoding: target.serialized(), as: UTF8.self))")
                task.cancel()
            }
            return Self.done(nil)
        }
        let task = Task { await self.forward(body: body, message: message, id: id, method: method) }
        if let id { running[id] = task }
        return task
    }

    /// The -32600 reply for a line longer than `maxLineBytes`, with its id when the start of the line shows it.
    public static func tooLargeLine(prefix: Data) -> Data {
        errorLine(id: requestID(inPrefix: prefix), code: JSONRPCErrorCode.invalidRequest,
                  message: "Request too large (the limit is \(maxLineBytes / (1024 * 1024)) MiB per line)")
    }

    private func forward(body: Data, message: JSONValue, id: JSONValue?, method: String) async -> Data? {
        defer { if let id { finished(id) } }
        let isNotification = id == nil
        do {
            try await ensureServer()
        } catch {
            log("odak-mcp: \(error)")
            return isNotification || Task.isCancelled ? nil
                : Self.errorLine(id: id, code: Self.transportErrorCode, message: "\(error)",
                                 data: ["endpoint": .string(transport.endpoint)])
        }

        await slots.acquire()
        let outcome: Result<BridgeHTTPResponse, Error>
        if Task.isCancelled {
            outcome = .failure(CancellationError())
        } else {
            let headers = BridgeHeaders.headers(for: message, negotiatedVersion: negotiatedVersion)
            do {
                outcome = .success(try await transport.post(body, headers: headers))
            } catch {
                outcome = .failure(error)
            }
        }
        await slots.release()
        if Task.isCancelled { return nil }   // cancelled by the client: no reply

        let response: BridgeHTTPResponse
        switch outcome {
        case .success(let r):
            response = r
        case .failure(let error):
            readiness = nil   // Odak may have quit: check (and launch) again next time
            let text = "Odak is not reachable at \(transport.endpoint): \(Self.describe(error))"
            log("odak-mcp: \(method): \(text)")
            return isNotification ? nil : Self.errorLine(id: id, code: Self.transportErrorCode, message: text,
                                                         data: ["endpoint": .string(transport.endpoint)])
        }
        if isNotification {
            if response.status >= 400 { log("odak-mcp: \(method) notification got HTTP \(response.status)") }
            return nil
        }
        guard let reply = Self.jsonRPCReply(in: response, id: id) else {
            readiness = nil
            let text = BridgeError.notOdak(port: transport.port).message
            log("odak-mcp: \(method): HTTP \(response.status) without JSON-RPC: \(text)")
            return Self.errorLine(id: id, code: Self.transportErrorCode, message: text,
                                  data: ["status": .int(response.status), "endpoint": .string(transport.endpoint)])
        }
        if method == "initialize", let version = reply.value["result"]?["protocolVersion"]?.stringValue {
            negotiatedVersion = version
        }
        return reply.line
    }

    private func finished(_ id: JSONValue) {
        running[id] = nil
    }

    /// Ids of requests still in flight (tests).
    var runningIDs: [JSONValue] { Array(running.keys) }

    private static func done(_ line: Data?) -> Task<Data?, Never> {
        Task { line }
    }

    // MARK: Readiness

    /// Probes once; launches Odak and polls when allowed. Concurrent callers share one attempt.
    func ensureServer() async throws {
        if let readiness {
            try await readiness.value
            return
        }
        let attempt = Task { try await self.waitForServer() }
        readiness = attempt
        do {
            try await attempt.value
        } catch {
            readiness = nil
            throw error
        }
    }

    private func waitForServer() async throws {
        switch await transport.probe() {
        case .odak: return
        case .notOdak: throw BridgeError.notOdak(port: transport.port)
        case .unreachable: break
        }
        guard let launcher else {
            throw BridgeError("Odak is not running (nothing answers at \(transport.endpoint)). Start Odak and check "
                + "that Settings ▸ Agents allows AI agents, on the same port.")
        }
        log("odak-mcp: nothing answers at \(transport.endpoint); starting Odak")
        try await launcher.launch()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: readyTimeout)
        while clock.now < deadline {
            try await Task.sleep(for: pollInterval)
            switch await transport.probe() {
            case .odak: return
            case .notOdak: throw BridgeError.notOdak(port: transport.port)
            case .unreachable: continue
            }
        }
        throw BridgeError("Odak did not answer at \(transport.endpoint) within \(Self.seconds(readyTimeout)) s of being "
            + "started. Check that Settings ▸ Agents allows AI agents, on the same port.")
    }

    // MARK: Helpers

    /// The JSON-RPC message in an HTTP response, with the line to write: the body unchanged when it is
    /// already one line, else re-serialized compactly. Accepts `text/event-stream` (the last `data:` event
    /// that holds a response).
    static func jsonRPCReply(in response: BridgeHTTPResponse, id: JSONValue? = nil) -> (value: JSONValue, line: Data)? {
        var candidates: [Data] = []
        if response.contentType?.lowercased().contains("text/event-stream") == true {
            candidates = sseEvents(response.body).reversed()
        } else {
            candidates = [trimmed(response.body)]
        }
        for data in candidates where !data.isEmpty {
            guard let value = try? JSONValue(parsing: data), var object = value.objectValue,
                  object["result"] != nil || object["error"] != nil else { continue }
            // A transport-level error from the server (503 busy, 403) has no id: give it the request's.
            if let id, object["id"] == nil || object["id"] == .null {
                object["id"] = id
                let fixed = JSONValue.object(object)
                return (fixed, fixed.serialized())
            }
            let oneLine = !data.contains(0x0A) && !data.contains(0x0D)
            return (value, oneLine ? data : value.serialized())
        }
        return nil
    }

    /// The data of each server-sent event (`data:` lines joined by newlines).
    static func sseEvents(_ body: Data) -> [Data] {
        var events: [Data] = []
        var current: [String] = []
        let text = String(decoding: body, as: UTF8.self)
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.hasSuffix("\r") ? raw.dropLast() : raw[...]
            if line.isEmpty {
                if !current.isEmpty { events.append(Data(current.joined(separator: "\n").utf8)) }
                current = []
            } else if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                current.append(String(value))
            }
        }
        if !current.isEmpty { events.append(Data(current.joined(separator: "\n").utf8)) }
        return events
    }

    /// A JSON-RPC error response line.
    public static func errorLine(id: JSONValue?, code: Int, message: String, data: JSONValue? = nil) -> Data {
        var error: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        if let data { error["data"] = data }
        return JSONValue.object(["jsonrpc": "2.0", "id": id ?? .null, "error": .object(error)]).serialized()
    }

    /// Best effort: the `"id"` of a JSON-RPC message from the start of its text (a number or a string).
    static func requestID(inPrefix prefix: Data) -> JSONValue? {
        let text = String(decoding: prefix, as: UTF8.self)
        guard let key = text.range(of: "\"id\"") else { return nil }
        var rest = text[key.upperBound...].drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        guard rest.first == ":" else { return nil }
        rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        if rest.first == "\"" {
            let body = rest.dropFirst()
            guard let end = body.firstIndex(of: "\""), !body[..<end].contains("\\") else { return nil }
            return .string(String(body[..<end]))
        }
        let number = rest.prefix { $0 == "-" || $0.isNumber }
        if let value = Int(number) { return .int(value) }
        return nil
    }

    static func trimmed(_ data: Data) -> Data {
        let space: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        guard let start = data.firstIndex(where: { !space.contains($0) }),
              let end = data.lastIndex(where: { !space.contains($0) }) else { return Data() }
        return Data(data[start...end])
    }

    static func describe(_ error: Error) -> String {
        if let bridge = error as? BridgeError { return bridge.message }
        let ns = error as NSError
        return ns.localizedDescription
    }

    static func seconds(_ d: Duration) -> String {
        let (s, attos) = d.components
        let value = Double(s) + Double(attos) / 1e18
        return value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}
