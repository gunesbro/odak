import Foundation

/// A tool the host exposes through `tools/list`.
public struct ToolSpec: Equatable, Sendable {
    public let name: String
    public let description: String
    /// JSON Schema of the `arguments` object.
    public let inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// One content block of a tool result.
public enum ToolContent: Equatable, Sendable {
    case text(String)
    /// Serialised as `{ "type": "image", "data": <base64>, "mimeType": "image/png" }`.
    case image(pngData: Data)
}

/// The result of `tools/call`. Tool failures the model should see and react to are results with
/// `isError: true`, not protocol errors.
public struct ToolResult: Equatable, Sendable {
    public var content: [ToolContent]
    public var isError: Bool

    public init(content: [ToolContent], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }
}

/// An error the host throws to answer with a JSON-RPC error instead of a result.
/// Codes: -32602 invalid params (also "Unknown tool: <name>", per MCP 2026-07-28), -32002 resource not found,
/// -32000 app error.
public struct MCPError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static func invalidParams(_ message: String) -> MCPError { MCPError(code: JSONRPCErrorCode.invalidParams, message: message) }
    public static func unknownTool(_ name: String) -> MCPError { MCPError(code: JSONRPCErrorCode.invalidParams, message: "Unknown tool: \(name)") }
    public static func resourceNotFound(_ uri: String) -> MCPError { MCPError(code: JSONRPCErrorCode.resourceNotFound, message: "Resource not found: \(uri)") }
    public static func app(_ message: String) -> MCPError { MCPError(code: JSONRPCErrorCode.serverError, message: message) }

    public var description: String { "MCPError(\(code)): \(message)" }
}

/// What the MCP server needs from the app. Calls arrive concurrently from the cooperative pool; an
/// implementation hops to its own actor (e.g. `MainActor`) as needed. `call` runs inside the request's task,
/// which is cancelled when the client drops the connection: long work should check for cancellation.
public protocol LIFMCPHost: AnyObject, Sendable {
    var tools: [ToolSpec] { get }
    func call(tool: String, arguments: JSONValue) async throws -> ToolResult
    func listResources() async -> [(uri: String, name: String, mimeType: String)]
    func readResource(uri: String) async throws -> String
}

// MARK: - Wire encoding

extension ToolSpec {
    var json: JSONValue {
        .object(["name": .string(name), "description": .string(description), "inputSchema": inputSchema])
    }
}

extension ToolContent {
    var json: JSONValue {
        switch self {
        case .text(let s): return .object(["type": "text", "text": .string(s)])
        case .image(let png):
            return .object(["type": "image", "data": .string(png.base64EncodedString()), "mimeType": "image/png"])
        }
    }
}

extension ToolResult {
    var json: JSONValue {
        .object(["content": .array(content.map(\.json)), "isError": .bool(isError)])
    }
}
