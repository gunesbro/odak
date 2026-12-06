import Foundation

/// A transport-level answer from `MCPServer`: status, headers and an optional body (`nil` for `202 Accepted`).
public struct MCPHTTPResponse: Equatable, Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data?

    public init(status: Int, headers: [String: String] = [:], body: Data? = nil) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// MCP protocol layer: era detection, version negotiation, header validation and method dispatch.
/// Transport-agnostic and stateless; it never mints session ids.
///
/// Two eras are served side by side:
/// - modern `2026-07-28`: no handshake; every request carries `params._meta` with the protocol version and the
///   `MCP-Protocol-Version` / `Mcp-Method` / `Mcp-Name` headers, which must agree with the body;
/// - legacy `2025-11-25` / `2025-06-18` / `2025-03-26`: `initialize` handshake, then plain requests with an
///   optional `MCP-Protocol-Version` header (absent ⇒ `2025-03-26`).
public final class MCPServer: Sendable {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    public static let supportedVersions = modernVersions + legacyVersions
    /// Answered to an `initialize` asking for a version we do not speak.
    public static let latestLegacyVersion = "2025-11-25"
    /// Assumed for legacy requests without an `MCP-Protocol-Version` header (allowed by the 2025 specs).
    public static let defaultLegacyVersion = "2025-03-26"

    public static let defaultInstructions =
        "Odak is a macOS viewer for Leica .lif confocal microscopy files; its tools open files, pick series, set "
        + "channel colours and contrast, the Z plane and projection, and export images. After changing anything, "
        + "call get_state (values) or get_snapshot (the rendered image) to see the effect."

    static let metaVersionKey = "io.modelcontextprotocol/protocolVersion"
    static let serverInfoKey = "io.modelcontextprotocol/serverInfo"
    /// Methods whose `Mcp-Name` header must equal a body field (2026-07-28).
    static let namedMethods: [String: String] = ["tools/call": "name", "resources/read": "uri", "prompts/get": "name"]

    public let serverName: String
    public let version: String
    public let instructions: String
    private let host: any LIFMCPHost

    public init(host: any LIFMCPHost, serverName: String = "Odak", version: String,
                instructions: String = MCPServer.defaultInstructions) {
        self.host = host
        self.serverName = serverName
        self.version = version
        self.instructions = instructions
    }

    /// Handles one POSTed JSON-RPC message. Header names are matched case-insensitively.
    public func handle(body: Data, headers: [String: String]) async -> MCPHTTPResponse {
        var h: [String: String] = [:]
        for (k, v) in headers { h[k.lowercased()] = v }

        let message: JSONRPCMessage
        do {
            guard let m = try Self.parse(body) else { return Self.accepted }  // a client response: nothing to do
            message = m
        } catch let f as Failure {
            return f.response(id: nil)
        } catch {
            return Failure(status: 400, code: JSONRPCErrorCode.parseError, message: "Parse error").response(id: nil)
        }
        // Notifications (any era, any headers) are accepted and need no answer.
        guard let id = message.id else { return Self.accepted }

        do {
            let era = try Self.era(of: message, headers: h)
            if case .modern = era { try Self.validateModernHeaders(message, headers: h) }
            var result = try await dispatch(message, era: era)
            if case .modern = era { result = stampModern(result) }
            return Self.json(200, JSONRPC.response(id: id, result: result))
        } catch let f as Failure {
            return f.response(id: id)
        } catch let e as MCPError {
            return Self.json(200, JSONRPC.errorResponse(id: id, code: e.code, message: e.message, data: e.data))
        } catch {
            return Self.json(200, JSONRPC.errorResponse(id: id, code: JSONRPCErrorCode.internalError,
                                                       message: Self.describe(error)))
        }
    }

    /// Convenience for transports without headers (legacy semantics): the response body, or `nil` for a
    /// notification.
    public func handle(_ requestBody: Data) async -> Data? {
        let r = await handle(body: requestBody, headers: [:])
        return r.status == 202 ? nil : r.body
    }

    // MARK: - Parsing

    struct Failure: Error {
        let status: Int
        let code: Int
        let message: String
        var data: JSONValue? = nil

        func response(id: JSONValue?) -> MCPHTTPResponse {
            MCPServer.json(status, JSONRPC.errorResponse(id: id, code: code, message: message, data: data))
        }
    }

    static let accepted = MCPHTTPResponse(status: 202)

    static func json(_ status: Int, _ value: JSONValue) -> MCPHTTPResponse {
        MCPHTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: value.serialized())
    }

    /// Parses a single JSON-RPC request or notification; `nil` for a JSON-RPC response sent by the client.
    static func parse(_ body: Data) throws -> JSONRPCMessage? {
        let value: JSONValue
        do { value = try JSONValue(parsing: body) } catch {
            throw Failure(status: 400, code: JSONRPCErrorCode.parseError, message: "Parse error")
        }
        if case .array = value {
            throw Failure(status: 400, code: JSONRPCErrorCode.invalidRequest, message: "Batch requests are not supported")
        }
        guard case .object(let o) = value else {
            throw Failure(status: 400, code: JSONRPCErrorCode.invalidRequest, message: "Invalid Request: not an object")
        }
        guard o["jsonrpc"] == "2.0" else {
            throw Failure(status: 400, code: JSONRPCErrorCode.invalidRequest, message: "Invalid Request: jsonrpc must be \"2.0\"")
        }
        let id = o["id"]
        if let id {
            switch id {
            case .string, .int, .double: break
            default: throw Failure(status: 400, code: JSONRPCErrorCode.invalidRequest, message: "Invalid Request: id must be a string or number")
            }
        }
        guard let methodValue = o["method"] else {
            if id != nil, o["result"] != nil || o["error"] != nil { return nil }
            throw Failure(status: 400, code: JSONRPCErrorCode.invalidRequest, message: "Invalid Request: missing method")
        }
        guard let method = methodValue.stringValue else {
            throw Failure(status: 400, code: JSONRPCErrorCode.invalidRequest, message: "Invalid Request: method must be a string")
        }
        return JSONRPCMessage(id: id, method: method, params: o["params"])
    }

    // MARK: - Era and headers

    enum Era: Equatable {
        case modern(String)
        case legacy(String)
    }

    static func unsupportedVersion(_ v: String) -> Failure {
        Failure(status: 400, code: JSONRPCErrorCode.unsupportedProtocolVersion, message: "Unsupported protocol version",
                data: ["supported": .array(supportedVersions.map(JSONValue.string)), "requested": .string(v)])
    }

    static func headerMismatch(_ detail: String) -> Failure {
        Failure(status: 400, code: JSONRPCErrorCode.headerMismatch, message: "HeaderMismatch: \(detail)")
    }

    /// Decides which era a request belongs to.
    /// - `params._meta` protocolVersion present ⇒ that version; the `MCP-Protocol-Version` header must equal it.
    /// - `initialize` without `_meta` ⇒ legacy handshake (the version is negotiated in the result).
    /// - otherwise the `MCP-Protocol-Version` header decides; absent ⇒ legacy `2025-03-26`.
    static func era(of m: JSONRPCMessage, headers h: [String: String]) throws -> Era {
        let headerVersion = h["mcp-protocol-version"]
        if let metaVersionValue = m.params?["_meta"]?[metaVersionKey] {
            guard let metaVersion = metaVersionValue.stringValue else {
                throw Failure(status: 400, code: JSONRPCErrorCode.invalidParams, message: "Invalid params: _meta protocolVersion must be a string")
            }
            guard let headerVersion else { throw headerMismatch("MCP-Protocol-Version header is required") }
            guard headerVersion == metaVersion else {
                throw headerMismatch("MCP-Protocol-Version header \"\(headerVersion)\" does not match _meta protocolVersion \"\(metaVersion)\"")
            }
            if modernVersions.contains(metaVersion) { return .modern(metaVersion) }
            if legacyVersions.contains(metaVersion) { return .legacy(metaVersion) }
            throw unsupportedVersion(metaVersion)
        }
        if m.method == "initialize" { return .legacy(latestLegacyVersion) }
        guard let headerVersion else { return .legacy(defaultLegacyVersion) }
        if legacyVersions.contains(headerVersion) { return .legacy(headerVersion) }
        // A modern version header without `_meta`: served as modern (headers still validated).
        if modernVersions.contains(headerVersion) { return .modern(headerVersion) }
        throw unsupportedVersion(headerVersion)
    }

    /// 2026-07-28: `Mcp-Method` must equal `method`; for named methods `Mcp-Name` (optionally
    /// `=?base64?…?=`-encoded) must equal `params.name` / `params.uri`.
    static func validateModernHeaders(_ m: JSONRPCMessage, headers h: [String: String]) throws {
        guard let headerMethod = h["mcp-method"] else { throw headerMismatch("Mcp-Method header is required") }
        guard headerMethod == m.method else {
            throw headerMismatch("Mcp-Method header \"\(headerMethod)\" does not match method \"\(m.method)\"")
        }
        guard let field = namedMethods[m.method], let bodyName = m.params?[field]?.stringValue else { return }
        guard let raw = h["mcp-name"] else { throw headerMismatch("Mcp-Name header is required for \(m.method)") }
        guard let headerName = decodeMcpName(raw) else { throw headerMismatch("Mcp-Name header has invalid Base64") }
        guard headerName == bodyName else {
            throw headerMismatch("Mcp-Name header does not match params.\(field)")
        }
    }

    /// Decodes the `=?base64?<b64>?=` sentinel form; other values are returned unchanged.
    static func decodeMcpName(_ raw: String) -> String? {
        let prefix = "=?base64?", suffix = "?="
        guard raw.hasPrefix(prefix), raw.hasSuffix(suffix), raw.count >= prefix.count + suffix.count else { return raw }
        var b64 = String(raw.dropFirst(prefix.count).dropLast(suffix.count))
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Dispatch

    private var serverInfo: JSONValue { ["name": .string(serverName), "version": .string(version)] }
    private var capabilities: JSONValue { ["tools": [:], "resources": [:]] }

    private func stampModern(_ result: JSONValue) -> JSONValue {
        guard case .object(var o) = result else { return result }
        o["resultType"] = "complete"
        var meta = o["_meta"]?.objectValue ?? [:]
        meta[Self.serverInfoKey] = serverInfo
        o["_meta"] = .object(meta)
        return .object(o)
    }

    private func dispatch(_ m: JSONRPCMessage, era: Era) async throws -> JSONValue {
        let params: [String: JSONValue]
        switch m.params {
        case nil, .null?: params = [:]
        case .object(let o)?: params = o
        default: throw MCPError.invalidParams("params must be an object")
        }
        let isModern: Bool
        if case .modern = era { isModern = true } else { isModern = false }

        switch m.method {
        case "initialize" where !isModern:
            return initialize(params)
        case "server/discover":
            return stampModern([
                "supportedVersions": .array(Self.supportedVersions.map(JSONValue.string)),
                "capabilities": capabilities,
                "instructions": .string(instructions),
                "ttlMs": 300_000,
                "cacheScope": "server",
            ])
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": .array(host.tools.map(\.json))]
        case "tools/call":
            return try await callTool(params)
        case "resources/list":
            let list = await host.listResources()
            let resources: [JSONValue] = list.map { r -> JSONValue in
                ["uri": .string(r.uri), "name": .string(r.name), "mimeType": .string(r.mimeType)]
            }
            return ["resources": .array(resources)]
        case "resources/templates/list":
            return ["resourceTemplates": []]
        case "resources/read":
            return try await readResource(params)
        default:
            throw Failure(status: isModern ? 404 : 200, code: JSONRPCErrorCode.methodNotFound,
                          message: "Method not found: \(m.method)")
        }
    }

    private func initialize(_ params: [String: JSONValue]) -> JSONValue {
        let requested = params["protocolVersion"]?.stringValue ?? ""
        let negotiated = Self.legacyVersions.contains(requested) ? requested : Self.latestLegacyVersion
        return [
            "protocolVersion": .string(negotiated),
            "capabilities": capabilities,
            "serverInfo": serverInfo,
            "instructions": .string(instructions),
        ]
    }

    private func callTool(_ params: [String: JSONValue]) async throws -> JSONValue {
        guard let name = params["name"]?.stringValue else { throw MCPError.invalidParams("params.name is required") }
        let arguments = params["arguments"] ?? [:]
        guard arguments.objectValue != nil else { throw MCPError.invalidParams("params.arguments must be an object") }
        guard host.tools.contains(where: { $0.name == name }) else { throw MCPError.unknownTool(name) }
        do {
            return try await host.call(tool: name, arguments: arguments).json
        } catch let e as MCPError {
            throw e
        } catch {
            // Tool failures are results the model can read, not protocol errors.
            return ToolResult(content: [.text(Self.describe(error))], isError: true).json
        }
    }

    private func readResource(_ params: [String: JSONValue]) async throws -> JSONValue {
        guard let uri = params["uri"]?.stringValue else { throw MCPError.invalidParams("params.uri is required") }
        let text = try await host.readResource(uri: uri)
        let mimeType = await host.listResources().first(where: { $0.uri == uri })?.mimeType ?? "text/plain"
        return ["contents": [["uri": .string(uri), "mimeType": .string(mimeType), "text": .string(text)]]]
    }

    /// A readable message for an arbitrary error.
    static func describe(_ error: Error) -> String {
        if let d = (error as? LocalizedError)?.errorDescription { return d }
        let localized = error.localizedDescription
        let detail = String(describing: error)
        return localized.contains(detail) ? localized : "\(localized) (\(detail))"
    }
}
