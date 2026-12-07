import Foundation
import XCTest
@testable import LIFMCP

final class MCPServerTests: XCTestCase {
    private func makeServer() -> (MCPServer, FakeHost) {
        let host = FakeHost()
        return (MCPServer(host: host, version: "1.2.3"), host)
    }

    // MARK: - Legacy era

    func testInitializeReturnsCapabilities() async throws {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("initialize", params: [
            "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"],
        ]), headers: ["Content-Type": "application/json"])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.header("Content-Type"), "application/json")
        XCTAssertNil(r.header("Mcp-Session-Id"), "stateless: no session id is minted")
        let result = try XCTUnwrap(r.json?["result"])
        XCTAssertEqual(r.json?["id"], 1)
        XCTAssertEqual(result["protocolVersion"], "2025-06-18")
        XCTAssertEqual(result["capabilities"], ["tools": [:], "resources": [:]])
        XCTAssertEqual(result["serverInfo"], ["name": "Odak", "version": "1.2.3"])
        let instructions = try XCTUnwrap(result["instructions"]?.stringValue)
        XCTAssertTrue(instructions.contains("get_state") && instructions.contains("get_snapshot"))
        XCTAssertNil(result["resultType"], "legacy results carry no resultType")
    }

    func testInitializeEchoesEachLegacyVersionAndFallsBackToLatest() async {
        let (server, _) = makeServer()
        for (asked, expected) in [("2025-11-25", "2025-11-25"), ("2025-03-26", "2025-03-26"),
                                  ("2024-11-05", "2025-11-25"), ("2026-07-28", "2025-11-25")] {
            let r = await server.handle(body: Wire.message("initialize", params: ["protocolVersion": .string(asked)]), headers: [:])
            XCTAssertEqual(r.json?["result"]?["protocolVersion"]?.stringValue, expected, asked)
        }
    }

    func testInitializedNotificationIs202() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("notifications/initialized", id: nil), headers: [:])
        XCTAssertEqual(r.status, 202)
        XCTAssertNil(r.body)
        let convenience = await server.handle(Wire.message("notifications/initialized", id: nil))
        XCTAssertNil(convenience)
    }

    func testLegacyToolsListWithVersionHeader() async throws {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/list"), headers: ["MCP-Protocol-Version": "2025-06-18"])
        XCTAssertEqual(r.status, 200)
        let tools = try XCTUnwrap(r.json?["result"]?["tools"]?.arrayValue)
        XCTAssertTrue(tools.contains { $0["name"] == "echo" })
        let echo = try XCTUnwrap(tools.first { $0["name"] == "echo" })
        XCTAssertEqual(echo["inputSchema"]?["type"], "object")
        XCTAssertNotNil(echo["description"]?.stringValue)
        XCTAssertNil(r.json?["result"]?["resultType"])
    }

    func testNoVersionHeaderIsServedAs20250326() async throws {
        let m = try XCTUnwrap(try MCPServer.parse(Wire.message("tools/list")))
        XCTAssertEqual(try MCPServer.era(of: m, headers: [:]), .legacy("2025-03-26"))
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/list"), headers: [:])
        XCTAssertEqual(r.status, 200)
        XCTAssertNotNil(r.json?["result"]?["tools"])
    }

    func testPing() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("ping", id: "p1"), headers: [:])
        XCTAssertEqual(r.json, ["jsonrpc": "2.0", "id": "p1", "result": [:]])
    }

    func testToolsCallEcho() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", params: ["name": "echo", "arguments": ["text": "hi"]]), headers: [:])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["result"], ["content": [["type": "text", "text": "hi"]], "isError": false])
    }

    func testImageContentIsBase64PNG() async throws {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", params: ["name": "image"]), headers: [:])
        let block = try XCTUnwrap(r.json?["result"]?["content"]?[0])
        XCTAssertEqual(block["type"], "image")
        XCTAssertEqual(block["mimeType"], "image/png")
        let data = try XCTUnwrap(block["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        XCTAssertEqual(data, FakeHost.png1x1)
        XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    func testUnknownToolIsJSONRPCError() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", params: ["name": "nope"]), headers: [:])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["error"]?["code"], -32602, "MCP: unknown tool is Invalid params")
        XCTAssertEqual(r.json?["error"]?["message"], "Unknown tool: nope")
        XCTAssertNil(r.json?["result"])
        // Same in the modern era, still HTTP 200 (the method exists).
        let modern = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "nope"])),
                                         headers: Wire.modernHeaders(method: "tools/call", name: "nope"))
        XCTAssertEqual(modern.status, 200)
        XCTAssertEqual(modern.json?["error"]?["code"], -32602)
    }

    /// A host that would happily run any tool name: the server must still refuse names it did not list.
    private final class PermissiveHost: LIFMCPHost, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.synchronized { _calls } }
        let tools = [ToolSpec(name: "echo", description: "", inputSchema: ["type": "object"])]
        func call(tool: String, arguments: JSONValue) async throws -> ToolResult {
            lock.synchronized { _calls.append(tool) }
            return ToolResult(content: [.text("accepted \(tool)")])
        }
        func listResources() async -> [(uri: String, name: String, mimeType: String)] { [] }
        func readResource(uri: String) async throws -> String { "" }
    }

    func testServerRejectsUnlistedToolsBeforeCallingTheHost() async {
        let host = PermissiveHost()
        let server = MCPServer(host: host, version: "1")
        let r = await server.handle(body: Wire.message("tools/call", params: ["name": "ghost"]), headers: [:])
        XCTAssertEqual(r.json?["error"]?["code"], -32602)
        XCTAssertEqual(r.json?["error"]?["message"], "Unknown tool: ghost")
        XCTAssertEqual(host.calls, [], "the host is never asked to run an unlisted tool")
        let ok = await server.handle(body: Wire.message("tools/call", params: ["name": "echo"]), headers: [:])
        XCTAssertEqual(ok.json?["result"]?["content"]?[0]?["text"], "accepted echo")
        XCTAssertEqual(host.calls, ["echo"])
    }

    func testHostMCPErrorBecomesJSONRPCError() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", id: 9, params: ["name": "mcpfail"]), headers: [:])
        XCTAssertEqual(r.json?["id"], 9)
        XCTAssertEqual(r.json?["error"]?["code"], -32000)
        XCTAssertEqual(r.json?["error"]?["message"], "app says no")
    }

    func testHostCallsThrowBecomeIsErrorResult() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", params: ["name": "fail"]), headers: [:])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["result"], ["content": [["type": "text", "text": "disk on fire"]], "isError": true])
    }

    func testToolsCallInvalidParams() async {
        let (server, _) = makeServer()
        for params: JSONValue in [[:], ["name": 3], ["name": "echo", "arguments": [1]]] {
            let r = await server.handle(body: Wire.message("tools/call", params: params), headers: [:])
            XCTAssertEqual(r.json?["error"]?["code"], -32602, "\(params)")
        }
        let notObject = await server.handle(body: Wire.message("tools/list", params: [1, 2]), headers: [:])
        XCTAssertEqual(notObject.json?["error"]?["code"], -32602)
    }

    func testResourcesListAndRead() async throws {
        let (server, _) = makeServer()
        let list = await server.handle(body: Wire.message("resources/list"), headers: [:])
        XCTAssertEqual(list.json?["result"]?["resources"],
                       [["uri": .string(FakeHost.resourceURI), "name": "Series 0 metadata", "mimeType": "application/json"]])
        let read = await server.handle(body: Wire.message("resources/read", params: ["uri": .string(FakeHost.resourceURI)]), headers: [:])
        XCTAssertEqual(read.json?["result"]?["contents"],
                       [["uri": .string(FakeHost.resourceURI), "mimeType": "application/json", "text": "{\"name\":\"s0\"}"]])
        let missing = await server.handle(body: Wire.message("resources/read", params: ["uri": "lif://x"]), headers: [:])
        XCTAssertEqual(missing.json?["error"]?["code"], -32002)
        let templates = await server.handle(body: Wire.message("resources/templates/list"), headers: [:])
        XCTAssertEqual(templates.json?["result"], ["resourceTemplates": []])
    }

    func testLegacyUnknownMethodIsMethodNotFoundWith200() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("prompts/list"), headers: ["MCP-Protocol-Version": "2025-06-18"])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["error"]?["code"], -32601)
    }

    func testMalformedMessages() async {
        let (server, _) = makeServer()
        let cases: [(String, Int)] = [
            ("{not json", -32700),
            (#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#, -32600),
            (#""ping""#, -32600),
            (#"{"jsonrpc":"1.0","id":1,"method":"ping"}"#, -32600),
            (#"{"jsonrpc":"2.0","id":1}"#, -32600),
            (#"{"jsonrpc":"2.0","id":1,"method":7}"#, -32600),
            (#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#, -32600),
            (#"{"jsonrpc":"2.0","id":[1],"method":"ping"}"#, -32600),
        ]
        for (body, code) in cases {
            let r = await server.handle(body: Data(body.utf8), headers: [:])
            XCTAssertEqual(r.status, 400, body)
            XCTAssertEqual(r.json?["error"]?["code"]?.intValue, code, body)
        }
    }

    func testClientResponseIsAccepted() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Data(#"{"jsonrpc":"2.0","id":5,"result":{}}"#.utf8), headers: [:])
        XCTAssertEqual(r.status, 202)
    }

    // MARK: - Modern era (2026-07-28)

    func testServerDiscover() async throws {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("server/discover", params: Wire.modernParams()),
                                    headers: Wire.modernHeaders(method: "server/discover"))
        XCTAssertEqual(r.status, 200)
        let result = try XCTUnwrap(r.json?["result"])
        XCTAssertEqual(result["resultType"], "complete")
        XCTAssertEqual(result["supportedVersions"], ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26"])
        XCTAssertEqual(result["capabilities"], ["tools": [:], "resources": [:]])
        XCTAssertEqual(result["_meta"]?["io.modelcontextprotocol/serverInfo"], ["name": "Odak", "version": "1.2.3"])
        XCTAssertEqual(result["ttlMs"], 300_000)
        XCTAssertEqual(result["cacheScope"], "server")
        XCTAssertTrue(result["instructions"]?.stringValue?.contains("get_state") == true)
    }

    func testServerDiscoverWithoutParamsOrMeta() async throws {
        let (server, _) = makeServer()
        // Only the version and method headers; no params at all.
        let modern = await server.handle(body: Wire.message("server/discover"), headers: Wire.modernHeaders(method: "server/discover"))
        XCTAssertEqual(modern.status, 200)
        XCTAssertEqual(modern.json?["result"]?["resultType"], "complete")
        // No headers at all (a client probing before it knows the era).
        let bare = await server.handle(body: Wire.message("server/discover"), headers: [:])
        XCTAssertEqual(bare.status, 200)
        XCTAssertTrue(bare.json?["result"]?["supportedVersions"]?.arrayValue?.contains("2026-07-28") == true)
    }

    func testModernToolsCallWithMatchingHeaders() async {
        let (server, _) = makeServer()
        let r = await server.handle(
            body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo", "arguments": ["text": "yo"]])),
            headers: Wire.modernHeaders(method: "tools/call", name: "echo"))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["result"]?["content"], [["type": "text", "text": "yo"]])
        XCTAssertEqual(r.json?["result"]?["isError"], false)
        XCTAssertEqual(r.json?["result"]?["resultType"], "complete")
        XCTAssertEqual(r.json?["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"], "Odak")
    }

    func testModernToolsListAndPing() async {
        let (server, _) = makeServer()
        let list = await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()),
                                       headers: Wire.modernHeaders(method: "tools/list"))
        XCTAssertEqual(list.status, 200)
        XCTAssertEqual(list.json?["result"]?["tools"]?.arrayValue?.count, 7)
        let ping = await server.handle(body: Wire.message("ping", params: Wire.modernParams()), headers: Wire.modernHeaders(method: "ping"))
        XCTAssertEqual(ping.json?["result"]?["resultType"], "complete")
    }

    private func assertHeaderMismatch(_ r: MCPHTTPResponse, id: JSONValue = 1, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.status, 400, file: file, line: line)
        XCTAssertEqual(r.json?["error"]?["code"], -32020, file: file, line: line)
        XCTAssertEqual(r.json?["id"], id, file: file, line: line)
    }

    func testMismatchedMcpNameIsHeaderMismatch() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"])),
                                    headers: Wire.modernHeaders(method: "tools/call", name: "image"))
        assertHeaderMismatch(r)
        let missing = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"])),
                                          headers: Wire.modernHeaders(method: "tools/call"))
        assertHeaderMismatch(missing)
    }

    func testMissingProtocolVersionHeaderOnModernRequest() async {
        let (server, _) = makeServer()
        var headers = Wire.modernHeaders(method: "tools/list")
        headers["MCP-Protocol-Version"] = nil
        let r = await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()), headers: headers)
        assertHeaderMismatch(r)
    }

    func testProtocolVersionHeaderMustEqualMeta() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()),
                                    headers: Wire.modernHeaders(method: "tools/list", version: "2025-06-18"))
        assertHeaderMismatch(r)
    }

    func testMcpMethodHeaderMissingOrMismatched() async {
        let (server, _) = makeServer()
        var headers = Wire.modernHeaders(method: "tools/list")
        headers["Mcp-Method"] = nil
        assertHeaderMismatch(await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()), headers: headers))
        assertHeaderMismatch(await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()),
                                                 headers: Wire.modernHeaders(method: "resources/list")))
        // Values are case-sensitive.
        assertHeaderMismatch(await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()),
                                                 headers: Wire.modernHeaders(method: "Tools/List")))
    }

    func testHeaderNamesAreCaseInsensitive() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"])),
                                    headers: ["mcp-protocol-version": "2026-07-28", "MCP-METHOD": "tools/call", "mCp-NaMe": "echo"])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["result"]?["isError"], false)
    }

    func testUnsupportedVersionIs400WithSupportedList() async throws {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("tools/list", params: Wire.modernParams(version: "1900-01-01")),
                                    headers: Wire.modernHeaders(method: "tools/list", version: "1900-01-01"))
        XCTAssertEqual(r.status, 400)
        let error = try XCTUnwrap(r.json?["error"])
        XCTAssertEqual(error["code"], -32022)
        XCTAssertEqual(error["message"], "Unsupported protocol version")
        XCTAssertEqual(error["data"]?["supported"], ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26"])
        XCTAssertEqual(error["data"]?["requested"], "1900-01-01")
        XCTAssertEqual(r.json?["id"], 1)

        // Same for a header-only (no _meta) request naming an unknown version.
        let headerOnly = await server.handle(body: Wire.message("tools/list"), headers: ["MCP-Protocol-Version": "1900-01-01"])
        XCTAssertEqual(headerOnly.status, 400)
        XCTAssertEqual(headerOnly.json?["error"]?["code"], -32022)
    }

    func testModernUnknownMethodIs404() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("prompts/list", params: Wire.modernParams()),
                                    headers: Wire.modernHeaders(method: "prompts/list"))
        XCTAssertEqual(r.status, 404)
        XCTAssertEqual(r.json?["error"]?["code"], -32601)
        XCTAssertEqual(r.json?["error"]?["message"]?.stringValue?.hasPrefix("Method not found"), true)
        // There is no initialize handshake in 2026-07-28.
        let initialize = await server.handle(body: Wire.message("initialize", params: Wire.modernParams()),
                                             headers: Wire.modernHeaders(method: "initialize"))
        XCTAssertEqual(initialize.status, 404)
    }

    func testBase64McpNameIsDecoded() async {
        let (server, _) = makeServer()
        let encoded = "=?base64?\(Data("echo".utf8).base64EncodedString())?="
        let r = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo", "arguments": ["text": "b"]])),
                                    headers: Wire.modernHeaders(method: "tools/call", name: encoded))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["result"]?["content"]?[0]?["text"], "b")

        let uri = FakeHost.resourceURI
        let unpadded = Data(uri.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let read = await server.handle(body: Wire.message("resources/read", params: Wire.modernParams(["uri": .string(uri)])),
                                       headers: Wire.modernHeaders(method: "resources/read", name: "=?base64?\(unpadded)?="))
        XCTAssertEqual(read.status, 200)
        XCTAssertEqual(read.json?["result"]?["contents"]?[0]?["uri"], .string(uri))

        let wrong = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"])),
                                        headers: Wire.modernHeaders(method: "tools/call", name: "=?base64?\(Data("image".utf8).base64EncodedString())?="))
        assertHeaderMismatch(wrong)
        let garbage = await server.handle(body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"])),
                                          headers: Wire.modernHeaders(method: "tools/call", name: "=?base64?***?="))
        assertHeaderMismatch(garbage)
    }

    func testSessionIdOnModernRequestIsIgnored() async {
        let (server, _) = makeServer()
        var headers = Wire.modernHeaders(method: "tools/list")
        headers["Mcp-Session-Id"] = "abc123"
        headers["Last-Event-ID"] = "7"
        let r = await server.handle(body: Wire.message("tools/list", params: Wire.modernParams()), headers: headers)
        XCTAssertEqual(r.status, 200)
        XCTAssertNil(r.header("Mcp-Session-Id"))
        XCTAssertEqual(Set(r.headers.keys.map { $0.lowercased() }), ["content-type"])
    }

    func testModernNotificationIs202() async {
        let (server, _) = makeServer()
        let r = await server.handle(body: Wire.message("notifications/cancelled", id: nil, params: Wire.modernParams()), headers: [:])
        XCTAssertEqual(r.status, 202)
        XCTAssertNil(r.body)
    }

    // MARK: - Cancellation

    func testCancellingTheRequestTaskCancelsTheHostCall() async throws {
        let (server, host) = makeServer()
        let body = Wire.message("tools/call", params: ["name": "sleep"])
        let task = Task { await server.handle(body: body, headers: [:]) }
        let started = await waitUntil(timeout: 5) { host.sleepStartedAt != nil }
        XCTAssertTrue(started)
        let cancelledAt = Date()
        task.cancel()
        let seen = await waitUntil(timeout: 2) { host.sleepCancelledAt != nil }
        XCTAssertTrue(seen)
        XCTAssertTrue(host.sleepSawCancellationError)
        XCTAssertLessThan(try XCTUnwrap(host.sleepCancelledAt).timeIntervalSince(cancelledAt), 1.0)
        _ = await task.value
    }
}
