import Foundation
import XCTest
@testable import LIFMCP

struct FakeFailure: LocalizedError {
    var errorDescription: String? { "disk on fire" }
}

/// A one-shot gate: `wait()` suspends (without blocking a thread) until `open()`.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for w in waiters { w.resume() }
        waiters = []
    }
}

/// Test host: `echo`, `image` (1×1 PNG), `fail` (plain error), `mcpfail` (MCPError), `sleep` (10 s, records
/// cancellation) and `block` (waits on `gate`).
final class FakeHost: LIFMCPHost, @unchecked Sendable {
    static let png1x1 = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
    static let resourceURI = "lif://doc/0/metadata"

    let gate = Gate()
    private let lock = NSLock()
    private var _blocked = 0
    private var _sleepStartedAt: Date?
    private var _sleepCancelledAt: Date?
    private var _sleepSawCancellationError = false

    var blocked: Int { lock.synchronized { _blocked } }
    var sleepStartedAt: Date? { lock.synchronized { _sleepStartedAt } }
    var sleepCancelledAt: Date? { lock.synchronized { _sleepCancelledAt } }
    var sleepSawCancellationError: Bool { lock.synchronized { _sleepSawCancellationError } }

    let tools: [ToolSpec] = [
        ToolSpec(name: "echo", description: "Echoes `text`.",
                 inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]]),
        ToolSpec(name: "image", description: "A 1×1 PNG.", inputSchema: ["type": "object"]),
        ToolSpec(name: "fail", description: "Throws a plain error.", inputSchema: ["type": "object"]),
        ToolSpec(name: "mcpfail", description: "Throws MCPError.", inputSchema: ["type": "object"]),
        ToolSpec(name: "sleep", description: "Sleeps 10 s.", inputSchema: ["type": "object"]),
        ToolSpec(name: "block", description: "Waits for the gate.", inputSchema: ["type": "object"]),
        ToolSpec(name: "big", description: "Returns `bytes` characters of text.", inputSchema: ["type": "object"]),
    ]

    func call(tool: String, arguments: JSONValue) async throws -> ToolResult {
        switch tool {
        case "echo":
            return ToolResult(content: [.text(arguments["text"]?.stringValue ?? "")])
        case "image":
            return ToolResult(content: [.image(pngData: Self.png1x1)])
        case "fail":
            throw FakeFailure()
        case "mcpfail":
            throw MCPError(code: -32000, message: "app says no")
        case "sleep":
            lock.synchronized { _sleepStartedAt = Date() }
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                lock.synchronized {
                    _sleepCancelledAt = Date()
                    _sleepSawCancellationError = error is CancellationError
                }
                throw error
            }
            return ToolResult(content: [.text("slept")])
        case "block":
            lock.synchronized { _blocked += 1 }
            await gate.wait()
            lock.synchronized { _blocked -= 1 }
            return ToolResult(content: [.text("unblocked")])
        case "big":
            return ToolResult(content: [.text(String(repeating: "x", count: arguments["bytes"]?.intValue ?? 0))])
        default:
            throw MCPError.unknownTool(tool)
        }
    }

    func listResources() async -> [(uri: String, name: String, mimeType: String)] {
        [(uri: Self.resourceURI, name: "Series 0 metadata", mimeType: "application/json")]
    }

    func readResource(uri: String) async throws -> String {
        guard uri == Self.resourceURI else { throw MCPError.resourceNotFound(uri) }
        return "{\"name\":\"s0\"}"
    }
}

// MARK: - Builders

enum Wire {
    static let modern = "2026-07-28"

    static func message(_ method: String, id: JSONValue? = 1, params: JSONValue? = nil) -> Data {
        var o: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if let id { o["id"] = id }
        if let params { o["params"] = params }
        return JSONValue.object(o).serialized()
    }

    /// Params with the 2026-07-28 `_meta` block.
    static func modernParams(_ fields: [String: JSONValue] = [:], version: String = modern) -> JSONValue {
        var o = fields
        o["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": .string(version),
            "io.modelcontextprotocol/clientInfo": ["name": "test", "version": "1"],
            "io.modelcontextprotocol/clientCapabilities": [:],
        ]
        return .object(o)
    }

    static func modernHeaders(method: String, name: String? = nil, version: String = modern) -> [String: String] {
        var h = ["MCP-Protocol-Version": version, "Mcp-Method": method, "Content-Type": "application/json"]
        if let name { h["Mcp-Name"] = name }
        return h
    }

    /// A raw HTTP/1.1 request.
    static func raw(_ method: String = "POST", path: String = "/mcp", headers: [String: String] = [:],
                    host: String? = "127.0.0.1:7421", body: Data = Data()) -> Data {
        var head = "\(method) \(path) HTTP/1.1\r\n"
        if let host { head += "Host: \(host)\r\n" }
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        if method == "POST" || !body.isEmpty { head += "Content-Length: \(body.count)\r\n" }
        head += "\r\n"
        var d = Data(head.utf8)
        d.append(body)
        return d
    }
}

struct RawResponse {
    let status: Int
    /// Lower-cased names.
    let headers: [String: String]
    let body: Data

    init(_ data: Data) {
        let bytes = [UInt8](data)
        var split = bytes.count
        for i in 0..<max(0, bytes.count - 3) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            split = i
            break
        }
        let head = String(decoding: bytes[0..<split], as: UTF8.self).components(separatedBy: "\r\n")
        let statusParts = head.first?.split(separator: " ") ?? []
        status = statusParts.count > 1 ? Int(statusParts[1]) ?? -1 : -1
        var h: [String: String] = [:]
        for line in head.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            h[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        headers = h
        body = split + 4 <= bytes.count ? Data(bytes[(split + 4)...]) : Data()
    }

    var json: JSONValue? { try? JSONValue(parsing: body) }
}

extension MCPHTTPResponse {
    var json: JSONValue? { body.flatMap { try? JSONValue(parsing: $0) } }
    /// Header lookup ignoring case.
    func header(_ name: String) -> String? {
        headers.first(where: { $0.key.lowercased() == name.lowercased() })?.value
    }
}

/// Polls `condition` every 10 ms; returns whether it became true before `timeout`.
func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}
