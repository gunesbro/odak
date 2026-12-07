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

/// How the bridge reaches Odak: one POST per message, and a probe that tells whether anything answers.
public protocol BridgeTransport: Sendable {
    /// "http://127.0.0.1:<port>/mcp".
    var endpoint: String { get }
    /// POSTs one JSON-RPC message. Throws only for transport failures (refused, reset, timed out); every HTTP
    /// status, 4xx and 5xx included, is a response.
    func post(_ body: Data, headers: [String: String]) async throws -> BridgeHTTPResponse
    /// True when the endpoint answers with any HTTP response (`GET /mcp` gets 405 from a running Odak).
    func probe() async -> Bool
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
}

/// The stdio side of `odak-mcp`: turns one line read from stdin into at most one line for stdout.
///
/// - Requests are forwarded as POSTs with the transport headers (`BridgeHeaders`); the response body is
///   passed through unchanged (HTTP 4xx/5xx bodies that carry a JSON-RPC error included).
/// - Notifications are forwarded and produce no output; legacy `notifications/cancelled` is a no-op (the
///   server is stateless over HTTP; the HTTP request itself stays in flight).
/// - JSON-RPC responses from the client produce nothing (Odak sends no server-to-client requests).
/// - A transport failure becomes a JSON-RPC error (-32000) for that id.
/// - Before the first forwarded message the bridge makes sure Odak answers, launching it if allowed and
///   polling up to `readyTimeout`. After a transport failure it checks again on the next message.
///
/// `handle(line:)` may run many times concurrently (the actor is re-entered at each await), so several
/// requests are in flight at once and each reply is ready when its own response arrives.
public actor StdioBridge {
    public nonisolated let transport: any BridgeTransport
    let launcher: (any BridgeLauncher)?
    let readyTimeout: Duration
    let pollInterval: Duration
    let log: @Sendable (String) -> Void

    /// The legacy protocol version `initialize` negotiated, sent as `MCP-Protocol-Version` on later legacy
    /// messages.
    public private(set) var negotiatedVersion: String?
    private var readiness: Task<Void, Error>?

    public static let transportErrorCode = JSONRPCErrorCode.serverError

    public init(transport: any BridgeTransport, launcher: (any BridgeLauncher)?,
                readyTimeout: Duration = .seconds(10), pollInterval: Duration = .milliseconds(200),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.transport = transport
        self.launcher = launcher
        self.readyTimeout = readyTimeout
        self.pollInterval = pollInterval
        self.log = log
    }

    /// The reply line for one input line (without the newline), or nil when nothing is written.
    public func handle(line: Data) async -> Data? {
        let body = Self.trimmed(line)
        guard !body.isEmpty else { return nil }
        let message: JSONValue
        do {
            message = try JSONValue(parsing: body)
        } catch {
            log("odak-mcp: unparsable input line (\(body.count) bytes): \(error)")
            return Self.errorLine(id: nil, code: JSONRPCErrorCode.parseError, message: "Parse error")
        }
        guard case .object(let object) = message else {
            return Self.errorLine(id: nil, code: JSONRPCErrorCode.invalidRequest,
                                  message: "Invalid Request: send one JSON-RPC object per line (batches are not supported)")
        }
        guard let method = object["method"]?.stringValue else {
            return nil   // a JSON-RPC response from the client; Odak never sends it requests
        }
        let id = object["id"]
        let isNotification = id == nil
        if method == "notifications/cancelled" { return nil }

        do {
            try await ensureServer()
        } catch {
            log("odak-mcp: \(error)")
            return isNotification ? nil : Self.errorLine(id: id, code: Self.transportErrorCode, message: "\(error)",
                                                         data: ["endpoint": .string(transport.endpoint)])
        }

        let headers = BridgeHeaders.headers(for: message, negotiatedVersion: negotiatedVersion)
        let response: BridgeHTTPResponse
        do {
            response = try await transport.post(body, headers: headers)
        } catch {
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
        guard let reply = Self.jsonRPCReply(in: response) else {
            let preview = String(decoding: response.body.prefix(200), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let text = "Odak answered HTTP \(response.status) without a JSON-RPC response"
                + (preview.isEmpty ? "." : ": \(preview)")
            log("odak-mcp: \(method): \(text)")
            return Self.errorLine(id: id, code: Self.transportErrorCode, message: text,
                                  data: ["status": .int(response.status)])
        }
        if method == "initialize", let version = reply.value["result"]?["protocolVersion"]?.stringValue {
            negotiatedVersion = version
        }
        return reply.line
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
        if await transport.probe() { return }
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
            if await transport.probe() { return }
        }
        throw BridgeError("Odak did not answer at \(transport.endpoint) within \(Self.seconds(readyTimeout)) s of being "
            + "started. Check that Settings ▸ Agents allows AI agents, on the same port.")
    }

    // MARK: Helpers

    /// The JSON-RPC message in an HTTP response, with the line to write: the body unchanged when it is
    /// already one line, else re-serialized compactly. Accepts `text/event-stream` (the last `data:` event
    /// that holds a response).
    static func jsonRPCReply(in response: BridgeHTTPResponse) -> (value: JSONValue, line: Data)? {
        var candidates: [Data] = []
        if response.contentType?.lowercased().contains("text/event-stream") == true {
            candidates = sseEvents(response.body).reversed()
        } else {
            candidates = [trimmed(response.body)]
        }
        for data in candidates where !data.isEmpty {
            guard let value = try? JSONValue(parsing: data), let object = value.objectValue,
                  object["result"] != nil || object["error"] != nil else { continue }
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
