import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import LIFMCP
@testable import OdakBridgeCore

/// A transport that records each POST and answers it with the real `MCPServer` (headers included), or with
/// a scripted response or error.
final class RecordingTransport: BridgeTransport, @unchecked Sendable {
    let endpoint = "http://127.0.0.1:7421/mcp"
    let port = 7421
    private let lock = NSLock()
    private var _active = 0
    private var _maxActive = 0
    private var _cancelledPosts = 0
    /// What the probe finds when the server is not up (nothing, or another server).
    var downResult: ProbeResult = .unreachable
    /// Each POST first waits this long (cancellable).
    var delay: Duration?
    private var _posts: [(body: Data, headers: [String: String])] = []
    private var _probes = 0
    private let server: MCPServer?
    var up: Bool
    /// When set, probes from this count on answer (a server that comes up a few polls after a launch).
    private var _upFromProbe: Int?
    var scripted: Result<BridgeHTTPResponse, Error>?

    init(server: MCPServer? = MCPServer(host: FakeHost(), version: "1.0"), up: Bool = true) {
        self.server = server
        self.up = up
    }

    var posts: [(body: Data, headers: [String: String])] { lock.synchronized { _posts } }
    var probes: Int { lock.synchronized { _probes } }
    var isUp: Bool {
        get { lock.synchronized { up } }
        set { lock.synchronized { up = newValue } }
    }

    var maxActive: Int { lock.synchronized { _maxActive } }
    var cancelledPosts: Int { lock.synchronized { _cancelledPosts } }

    func post(_ body: Data, headers: [String: String]) async throws -> BridgeHTTPResponse {
        lock.synchronized {
            _posts.append((body, headers))
            _active += 1
            _maxActive = max(_maxActive, _active)
        }
        defer { lock.synchronized { _active -= 1 } }
        if let delay = lock.synchronized({ delay }) {
            do {
                try await Task.sleep(for: delay)
            } catch {
                lock.synchronized { _cancelledPosts += 1 }
                throw error
            }
        }
        if let scripted = lock.synchronized({ scripted }) { return try scripted.get() }
        let r = await server!.handle(body: body, headers: headers)
        return BridgeHTTPResponse(status: r.status, contentType: r.header("Content-Type"), body: r.body ?? Data())
    }

    /// Makes the probe after `count` more probes (and every one after it) answer.
    func comeUp(afterProbes count: Int) {
        lock.synchronized { _upFromProbe = _probes + count }
    }

    func probe() async -> ProbeResult {
        lock.synchronized {
            _probes += 1
            if let from = _upFromProbe, _probes >= from { up = true }
            return up ? .odak : downResult
        }
    }
}

final class CountingLauncher: BridgeLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var _launches = 0
    let onLaunch: @Sendable () -> Void
    let failure: BridgeError?

    init(failure: BridgeError? = nil, onLaunch: @escaping @Sendable () -> Void = {}) {
        self.failure = failure
        self.onLaunch = onLaunch
    }

    var launches: Int { lock.synchronized { _launches } }

    func launch() async throws {
        lock.synchronized { _launches += 1 }
        if let failure { throw failure }
        onLaunch()
    }
}

/// The `odak-mcp` stdio bridge: header rules, pass-through, notifications, errors and launch policy
/// (portable), and the built executable against a real listener (macOS).
final class StdioBridgeTests: XCTestCase {
    private func line(_ method: String, id: JSONValue? = 1, params: JSONValue? = nil) -> Data {
        Wire.message(method, id: id, params: params)
    }

    private func json(_ data: Data?) throws -> JSONValue {
        try JSONValue(parsing: try XCTUnwrap(data))
    }

    // MARK: Headers

    func testHeadersForModernMessages() {
        let message = try! JSONValue(parsing: line("tools/call", params: Wire.modernParams(["name": "echo"])))
        let h = BridgeHeaders.headers(for: message, negotiatedVersion: "2025-06-18")
        XCTAssertEqual(h["MCP-Protocol-Version"], "2026-07-28", "the _meta version wins over a legacy negotiation")
        XCTAssertEqual(h["Mcp-Method"], "tools/call")
        XCTAssertEqual(h["Mcp-Name"], "echo")
        XCTAssertEqual(h["Accept"], "application/json, text/event-stream")
        XCTAssertEqual(h["Content-Type"], "application/json")

        let read = try! JSONValue(parsing: line("resources/read", params: Wire.modernParams(["uri": "lif://doc/1/metadata"])))
        XCTAssertEqual(BridgeHeaders.headers(for: read, negotiatedVersion: nil)["Mcp-Name"], "lif://doc/1/metadata")
        let prompt = try! JSONValue(parsing: line("prompts/get", params: Wire.modernParams(["name": "p"])))
        XCTAssertEqual(BridgeHeaders.headers(for: prompt, negotiatedVersion: nil)["Mcp-Name"], "p")
        let discover = try! JSONValue(parsing: line("server/discover", params: Wire.modernParams()))
        let dh = BridgeHeaders.headers(for: discover, negotiatedVersion: nil)
        XCTAssertEqual(dh["Mcp-Method"], "server/discover")
        XCTAssertEqual(dh["MCP-Protocol-Version"], "2026-07-28")
        XCTAssertNil(dh["Mcp-Name"])
    }

    func testHeadersForLegacyAndVersionlessMessages() {
        let initialize = try! JSONValue(parsing: line("initialize", params: ["protocolVersion": "2025-06-18"]))
        let ih = BridgeHeaders.headers(for: initialize, negotiatedVersion: "2025-06-18")
        XCTAssertNil(ih["MCP-Protocol-Version"], "initialize carries no version header")
        XCTAssertEqual(ih["Mcp-Method"], "initialize")

        let list = try! JSONValue(parsing: line("tools/list"))
        XCTAssertEqual(BridgeHeaders.headers(for: list, negotiatedVersion: "2025-06-18")["MCP-Protocol-Version"], "2025-06-18")
        XCTAssertNil(BridgeHeaders.headers(for: list, negotiatedVersion: nil)["MCP-Protocol-Version"],
                     "no version before a negotiation (the server assumes 2025-03-26)")
        let call = try! JSONValue(parsing: line("tools/call", params: ["name": "echo"]))
        XCTAssertEqual(BridgeHeaders.headers(for: call, negotiatedVersion: nil)["Mcp-Name"], "echo")
    }

    func testBase64SentinelForNonASCIINames() throws {
        XCTAssertEqual(BridgeHeaders.encodeName("get_state"), "get_state")
        let encoded = BridgeHeaders.encodeName("görüntü_al")
        XCTAssertTrue(encoded.hasPrefix("=?base64?") && encoded.hasSuffix("?="))
        XCTAssertEqual(MCPServer.decodeMcpName(encoded), "görüntü_al", "the server decodes it back")
        XCTAssertEqual(MCPServer.decodeMcpName(BridgeHeaders.encodeName(" padded")), " padded")
        XCTAssertEqual(MCPServer.decodeMcpName(BridgeHeaders.encodeName("line\nbreak")), "line\nbreak")
        XCTAssertEqual(MCPServer.decodeMcpName(BridgeHeaders.encodeName("=?base64?abc?=")), "=?base64?abc?=")
        let message = try JSONValue(parsing: line("tools/call", params: Wire.modernParams(["name": "naïve"])))
        XCTAssertEqual(BridgeHeaders.headers(for: message, negotiatedVersion: nil)["Mcp-Name"],
                       "=?base64?" + Data("naïve".utf8).base64EncodedString() + "?=")
    }

    // MARK: Forwarding (real MCPServer behind the transport)

    func testModernAndLegacyRoundTripsThroughTheServer() async throws {
        let transport = RecordingTransport()
        let bridge = StdioBridge(transport: transport, launcher: nil)

        let discover = try json(await bridge.handle(line: line("server/discover", id: 1, params: Wire.modernParams())))
        XCTAssertEqual(discover["id"], 1)
        XCTAssertTrue(discover["result"]?["supportedVersions"]?.arrayValue?.contains("2026-07-28") ?? false)

        // A modern call with a non-ASCII tool name: the sentinel header matches, so the server gets as far as
        // the tool lookup (unknown tool, -32602) instead of a header mismatch (-32020).
        let odd = try json(await bridge.handle(line: line("tools/call", id: 2,
                                                          params: Wire.modernParams(["name": "naïve", "arguments": [:]]))))
        XCTAssertEqual(odd["error"]?["code"], .int(JSONRPCErrorCode.invalidParams))

        let initialize = try json(await bridge.handle(line: line("initialize", id: 3, params: ["protocolVersion": "2025-06-18"])))
        XCTAssertEqual(initialize["result"]?["protocolVersion"], "2025-06-18")
        let negotiated = await bridge.negotiatedVersion
        XCTAssertEqual(negotiated, "2025-06-18")
        let none1 = await bridge.handle(line: line("notifications/initialized", id: nil))
        XCTAssertNil(none1)
        let list = try json(await bridge.handle(line: line("tools/list", id: "t")))
        XCTAssertEqual(list["id"], "t")
        XCTAssertTrue(list["result"]?["tools"]?.arrayValue?.contains { $0["name"] == "echo" } ?? false)
        let echo = try json(await bridge.handle(line: line("tools/call", id: 4, params: ["name": "echo", "arguments": ["text": "hi"]])))
        XCTAssertEqual(echo["result"]?["content"]?[0]?["text"], "hi")

        let posts = transport.posts
        XCTAssertEqual(posts.count, 6, "the notification is forwarded too")
        XCTAssertEqual(posts.last?.headers["MCP-Protocol-Version"], "2025-06-18")
        XCTAssertEqual(transport.probes, 1, "probed once, before the first message")
    }

    func testNotificationsProduceNoOutput() async throws {
        let transport = RecordingTransport()
        let bridge = StdioBridge(transport: transport, launcher: nil)
        let none2 = await bridge.handle(line: line("notifications/initialized", id: nil))
        XCTAssertNil(none2)
        let none3 = await bridge.handle(line: line("notifications/progress", id: nil, params: ["progress": 1]))
        XCTAssertNil(none3)
        XCTAssertEqual(transport.posts.count, 2)
        // Legacy cancellation is a no-op: not even forwarded.
        let none4 = await bridge.handle(line: line("notifications/cancelled", id: nil, params: ["requestId": 3]))
        XCTAssertNil(none4)
        XCTAssertEqual(transport.posts.count, 2)
        // A client's response to a server request, and blank lines: nothing.
        let none5 = await bridge.handle(line: Data(#"{"jsonrpc":"2.0","id":9,"result":{}}"#.utf8))
        XCTAssertNil(none5)
        let none6 = await bridge.handle(line: Data("   \r".utf8))
        XCTAssertNil(none6)
        // Even a notification the server rejects writes nothing.
        transport.scripted = .success(BridgeHTTPResponse(status: 400, body: Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"x"}}"#.utf8)))
        let none7 = await bridge.handle(line: line("notifications/initialized", id: nil))
        XCTAssertNil(none7)
        // And a transport failure on a notification writes nothing either.
        transport.scripted = .failure(URLError(.cannotConnectToHost))
        let none8 = await bridge.handle(line: line("notifications/initialized", id: nil))
        XCTAssertNil(none8)
    }

    func testTransportErrorBecomesJSONRPCErrorWithTheId() async throws {
        let transport = RecordingTransport()
        transport.scripted = .failure(URLError(.networkConnectionLost))
        let bridge = StdioBridge(transport: transport, launcher: nil)
        for id: JSONValue in [7, "abc", 2.5] {
            let reply = try json(await bridge.handle(line: line("tools/list", id: id)))
            XCTAssertEqual(reply["jsonrpc"], "2.0")
            XCTAssertEqual(reply["id"], id)
            XCTAssertEqual(reply["error"]?["code"], .int(-32000))
            XCTAssertTrue(reply["error"]?["message"]?.stringValue?.contains("http://127.0.0.1:7421/mcp") ?? false)
        }
        XCTAssertEqual(transport.probes, 3, "after a transport failure the next message checks the server again")
    }

    func testHTTPErrorBodiesPassThroughUnchanged() async throws {
        let transport = RecordingTransport()
        let bridge = StdioBridge(transport: transport, launcher: nil)
        // Real 400/-32020 from the server: a modern call whose _meta version is unsupported.
        let reply = try json(await bridge.handle(line: line("tools/list", id: 5, params: Wire.modernParams(version: "1900-01-01"))))
        XCTAssertEqual(reply["error"]?["code"], .int(JSONRPCErrorCode.unsupportedProtocolVersion))
        XCTAssertEqual(reply["id"], 5)

        // A scripted 503 with a JSON-RPC body goes out byte for byte; one without becomes an error for the id.
        let body = Data(#"{"error":{"code":-32000,"message":"Server busy"},"id":6,"jsonrpc":"2.0"}"#.utf8)
        transport.scripted = .success(BridgeHTTPResponse(status: 503, body: body))
        let passed = await bridge.handle(line: line("tools/list", id: 6))
        XCTAssertEqual(passed, body)
        transport.scripted = .success(BridgeHTTPResponse(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8)))
        let wrapped = try json(await bridge.handle(line: line("tools/list", id: 8)))
        XCTAssertEqual(wrapped["id"], 8)
        XCTAssertEqual(wrapped["error"]?["code"], .int(-32000))
        XCTAssertEqual(wrapped["error"]?["data"]?["status"], 403)
        XCTAssertEqual(wrapped["error"]?["message"]?.stringValue,
                       "Something else is using port 7421; it is not Odak. Change the port in Odak ▸ Settings ▸ Agents and pass --port.")
        // Odak's own transport errors (503 busy) carry no id: the reply gets the request's id.
        transport.scripted = .success(BridgeHTTPResponse(status: 503, body: Data(#"{"error":{"code":-32000,"message":"Server busy"},"id":null,"jsonrpc":"2.0"}"#.utf8)))
        let busy = try json(await bridge.handle(line: line("tools/list", id: "busy")))
        XCTAssertEqual(busy["id"], "busy")
        XCTAssertEqual(busy["error"]?["message"], "Server busy")
        // Pretty-printed bodies are re-serialized onto one line; SSE bodies are unwrapped.
        transport.scripted = .success(BridgeHTTPResponse(status: 200, body: Data("{\n \"jsonrpc\": \"2.0\",\n \"id\": 9,\n \"result\": {}\n}\n".utf8)))
        let prettyReply = await bridge.handle(line: line("ping", id: 9))
        let pretty = try XCTUnwrap(prettyReply)
        XCTAssertFalse(pretty.contains(0x0A))
        XCTAssertEqual(try json(pretty)["id"], 9)
        transport.scripted = .success(BridgeHTTPResponse(status: 200, contentType: "text/event-stream",
                                                         body: Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"ok\":true}}\n\n".utf8)))
        let sse = try json(await bridge.handle(line: line("ping", id: 10)))
        XCTAssertEqual(sse["result"]?["ok"], true)
    }

    func testBadInputLines() async throws {
        let bridge = StdioBridge(transport: RecordingTransport(), launcher: nil)
        let parse = try json(await bridge.handle(line: Data("{nope".utf8)))
        XCTAssertEqual(parse["error"]?["code"], .int(JSONRPCErrorCode.parseError))
        XCTAssertEqual(parse["id"], .null)
        let batch = try json(await bridge.handle(line: Data("[]".utf8)))
        XCTAssertEqual(batch["error"]?["code"], .int(JSONRPCErrorCode.invalidRequest))
    }

    // MARK: Launch policy

    func testNoLaunchReportsAClearError() async throws {
        let transport = RecordingTransport(up: false)
        let bridge = StdioBridge(transport: transport, launcher: nil)
        let reply = try json(await bridge.handle(line: line("initialize", id: 1, params: ["protocolVersion": "2025-06-18"])))
        XCTAssertEqual(reply["id"], 1)
        XCTAssertTrue(reply["error"]?["message"]?.stringValue?.hasPrefix("Odak is not running") ?? false)
        XCTAssertEqual(transport.posts.count, 0)
    }

    func testLaunchesOnceAndPollsUntilUp() async throws {
        let transport = RecordingTransport(up: false)
        let launcher = CountingLauncher(onLaunch: { transport.comeUp(afterProbes: 3) })
        let bridge = StdioBridge(transport: transport, launcher: launcher, readyTimeout: .seconds(5),
                                 pollInterval: .milliseconds(20))
        // Three requests at once share one launch.
        let (l1, l2, l3) = (line("ping", id: 1), line("ping", id: 2), line("ping", id: 3))
        async let a = bridge.handle(line: l1)
        async let b = bridge.handle(line: l2)
        async let c = bridge.handle(line: l3)
        let replies = try [await a, await b, await c].map { try json($0) }
        XCTAssertEqual(replies.compactMap { $0["id"]?.intValue }.sorted(), [1, 2, 3])
        XCTAssertTrue(replies.allSatisfy { $0["result"] != nil })
        XCTAssertEqual(launcher.launches, 1)
        XCTAssertEqual(transport.probes, 4, "one probe, the launch, then polls until the third answers")
    }

    func testLaunchTimeoutAndLaunchFailureAreErrors() async throws {
        let launcher = CountingLauncher()
        let slow = StdioBridge(transport: RecordingTransport(up: false), launcher: launcher,
                               readyTimeout: .milliseconds(100), pollInterval: .milliseconds(20))
        let timedOut = try json(await slow.handle(line: line("ping", id: 1)))
        XCTAssertTrue(timedOut["error"]?["message"]?.stringValue?.hasPrefix("Odak did not answer") ?? false)

        let failing = StdioBridge(transport: RecordingTransport(up: false),
                                  launcher: CountingLauncher(failure: BridgeError("no app")), readyTimeout: .milliseconds(100))
        let failed = try json(await failing.handle(line: line("ping", id: "x")))
        XCTAssertEqual(failed["id"], "x")
        XCTAssertEqual(failed["error"]?["message"], "no app")
    }

    func testOptionsAndEnclosingApp() throws {
        XCTAssertEqual(try BridgeOptions.parse([]), BridgeOptions(port: 7421, launch: true))
        XCTAssertEqual(try BridgeOptions.parse(["--port", "7500", "--no-launch"]), BridgeOptions(port: 7500, launch: false))
        XCTAssertEqual(try BridgeOptions.parse(["--port=8000"]).port, 8000)
        XCTAssertThrowsError(try BridgeOptions.parse(["--port"]))
        XCTAssertThrowsError(try BridgeOptions.parse(["--port", "0"]))
        XCTAssertThrowsError(try BridgeOptions.parse(["--port", "80"]), "the app accepts 1024–65535 only")
        XCTAssertThrowsError(try BridgeOptions.parse(["--port", "65536"]))
        XCTAssertEqual(try BridgeOptions.parse(["--port", "1024"]).port, 1024)
        XCTAssertThrowsError(try BridgeOptions.parse(["--bogus"]))
        XCTAssertEqual(AppLauncher.enclosingApp(of: URL(fileURLWithPath: "/Applications/Odak.app/Contents/MacOS/odak-mcp"))?.path,
                       "/Applications/Odak.app")
        XCTAssertNil(AppLauncher.enclosingApp(of: URL(fileURLWithPath: "/tmp/.build/debug/odak-mcp")))
        XCTAssertEqual(AppLauncher.bundleIdentifier, "app.odak.Odak")
    }

    func testCancellationCancelsTheRequestAndWritesNoReply() async throws {
        let transport = RecordingTransport()
        transport.delay = .seconds(30)
        let bridge = StdioBridge(transport: transport, launcher: nil)
        let request = await bridge.submit(line: line("tools/call", id: 5, params: ["name": "echo", "arguments": [:]]))
        let started = await waitUntil(timeout: 5) { transport.posts.count == 1 }
        XCTAssertTrue(started)
        let running = await bridge.runningIDs
        XCTAssertEqual(running, [5])
        let cancel = await bridge.submit(line: line("notifications/cancelled", id: nil, params: ["requestId": 5, "reason": "user"]))
        let cancelReply = await cancel.value
        XCTAssertNil(cancelReply)
        let clock = ContinuousClock()
        let begin = clock.now
        let reply = await request.value
        XCTAssertNil(reply, "no reply for a cancelled request")
        XCTAssertLessThan(clock.now - begin, .seconds(5), "the HTTP request was cancelled, not waited out")
        XCTAssertEqual(transport.cancelledPosts, 1)
        XCTAssertEqual(transport.posts.count, 1, "the cancellation itself is not forwarded")
        let after = await bridge.runningIDs
        XCTAssertTrue(after.isEmpty)
        // An unknown id is ignored, and the next request still works.
        transport.delay = nil
        let unknown = await bridge.handle(line: line("notifications/cancelled", id: nil, params: ["requestId": 99]))
        XCTAssertNil(unknown)
        let echo = try json(await bridge.handle(line: line("tools/call", id: 6, params: ["name": "echo", "arguments": ["text": "ok"]])))
        XCTAssertEqual(echo["result"]?["content"]?[0]?["text"], "ok")
    }

    func testAtMostEightRequestsInFlight() async throws {
        let transport = RecordingTransport()
        transport.delay = .milliseconds(100)
        let bridge = StdioBridge(transport: transport, launcher: nil)
        var tasks: [Task<Data?, Never>] = []
        for i in 0..<20 { tasks.append(await bridge.submit(line: line("ping", id: .int(i)))) }
        var ids: [Int] = []
        for task in tasks {
            let reply = try json(await task.value)
            ids.append(try XCTUnwrap(reply["id"]?.intValue))
        }
        XCTAssertEqual(ids.sorted(), Array(0..<20))
        XCTAssertEqual(transport.maxActive, 8)
    }

    func testInvalidUTF8AndTooLargeLines() async throws {
        let bridge = StdioBridge(transport: RecordingTransport(), launcher: nil)
        let invalid = try json(await bridge.handle(line: Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0xFF, 0x7D])))
        XCTAssertEqual(invalid["error"]?["code"], .int(JSONRPCErrorCode.parseError))
        XCTAssertEqual(invalid["id"], .null)

        let big = try JSONValue(parsing: StdioBridge.tooLargeLine(prefix: Data(#"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"x":"aaaa"#.utf8)))
        XCTAssertEqual(big["error"]?["code"], .int(JSONRPCErrorCode.invalidRequest))
        XCTAssertEqual(big["error"]?["message"]?.stringValue, "Request too large (the limit is 8 MiB per line)")
        XCTAssertEqual(StdioBridge.maxLineBytes, HTTPServer.defaultMaxBodyBytes, "the bridge refuses what the server would")
        XCTAssertEqual(big["id"], 42)
        XCTAssertEqual(StdioBridge.requestID(inPrefix: Data(#"{ "id" : "a-1", "method":"x""#.utf8)), "a-1")
        XCTAssertNil(StdioBridge.requestID(inPrefix: Data(#"{"jsonrpc":"2.0","method":"x","params":{"#.utf8)))
        let anonymous = try JSONValue(parsing: StdioBridge.tooLargeLine(prefix: Data("{\"params\":".utf8)))
        XCTAssertEqual(anonymous["id"], .null)
    }

    func testLineReaderLimitsLineLength() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let reader = LineReader(fd: fds[0], maxLine: 64)
        let writer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        var input = Data("short\n".utf8)
        input.append(Data(("{\"id\":7," + String(repeating: "x", count: 200)).utf8))
        input.append(Data("\nafter\n".utf8))
        input.append(Data(String(repeating: "y", count: 64).utf8))   // exactly the limit, no newline at EOF
        writer.write(input)
        try writer.close()
        XCTAssertEqual(reader.next(), .line(Data("short".utf8)))
        guard case .tooLong(let prefix) = reader.next() else { return XCTFail("expected tooLong") }
        XCTAssertEqual(StdioBridge.requestID(inPrefix: prefix), 7)
        XCTAssertEqual(reader.next(), .line(Data("after".utf8)))
        XCTAssertEqual(reader.next(), .line(Data(String(repeating: "y", count: 64).utf8)))
        XCTAssertNil(reader.next())
        close(fds[0])
    }

    func testAnotherServerOnThePortIsNamed() async throws {
        let transport = RecordingTransport(up: false)
        transport.downResult = .notOdak(status: 404)
        let launcher = CountingLauncher()
        let bridge = StdioBridge(transport: transport, launcher: launcher)
        let reply = try json(await bridge.handle(line: line("tools/list", id: 3)))
        XCTAssertEqual(reply["id"], 3)
        XCTAssertEqual(reply["error"]?["message"]?.stringValue,
                       "Something else is using port 7421; it is not Odak. Change the port in Odak ▸ Settings ▸ Agents and pass --port.")
        XCTAssertEqual(launcher.launches, 0, "nothing is launched over another server")
        XCTAssertEqual(HTTPBridgeTransport.classify(status: 405, body: Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"Method not allowed"}}"#.utf8)), .odak)
        XCTAssertEqual(HTTPBridgeTransport.classify(status: 404, body: Data("Not Found".utf8)), .notOdak(status: 404))
        XCTAssertEqual(HTTPBridgeTransport.classify(status: 405, body: Data("<html>".utf8)), .notOdak(status: 405))
    }

    func testLineWriterSerializesWholeLines() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let writer = LineWriter(fd: fds[1])
        let reader = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let lines = (0..<50).map { i in Data(String(repeating: Character(UnicodeScalar(UInt8(65 + i % 26))), count: 300).utf8) }
        DispatchQueue.concurrentPerform(iterations: lines.count) { _ = writer.write(lines[$0]) }
        // A writer whose reader is gone reports it (EPIPE; SIGPIPE is ignored as in odak-mcp).
        var gone: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&gone), 0)
        close(gone[0])
        signal(SIGPIPE, SIG_IGN)
        XCTAssertFalse(LineWriter(fd: gone[1]).write(Data("x".utf8)))
        close(gone[1])
        close(fds[1])
        let all = reader.readDataToEndOfFile()
        let read = all.split(separator: 0x0A).map { Data($0) }
        XCTAssertEqual(Set(read), Set(lines), "every line arrives whole")
    }
}

#if canImport(Network)
/// The built `odak-mcp` executable against a real `HTTPServer` (macOS).
final class StdioBridgeProcessTests: XCTestCase {
    /// `.build/<config>/odak-mcp`, next to the test bundle.
    private func bridgeExecutable() throws -> URL {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let url = products.appendingPathComponent("odak-mcp")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            XCTFail("odak-mcp is not built at \(url.path); run `swift build --build-tests` first")
            throw XCTSkip("odak-mcp missing")
        }
        return url
    }

    /// Collects stdout lines of a process.
    final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var _lines: [Data] = []
        var lines: [Data] { lock.synchronized { _lines } }

        func append(_ data: Data) {
            lock.synchronized {
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    _lines.append(Data(buffer[buffer.startIndex..<newline]))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
            }
        }
    }

    private struct Running {
        let process: Process
        let stdin: FileHandle
        let output: LineCollector

        func send(_ line: Data) {
            var data = line
            data.append(0x0A)
            stdin.write(data)
        }

        /// The first output line whose id is `id`.
        func reply(id: JSONValue, timeout: TimeInterval = 10) async throws -> JSONValue {
            var found: JSONValue?
            _ = await waitUntil(timeout: timeout) {
                found = output.lines.lazy.compactMap { try? JSONValue(parsing: $0) }.first { $0["id"] == id }
                return found != nil
            }
            return try XCTUnwrap(found, "no reply with id \(id)")
        }
    }

    private func launch(port: UInt16) throws -> Running {
        let process = Process()
        process.executableURL = try bridgeExecutable()
        process.arguments = ["--port", String(port), "--no-launch"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let collector = LineCollector()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { collector.append(data) }
        }
        try process.run()
        return Running(process: process, stdin: input.fileHandleForWriting, output: collector)
    }

    func testBuiltBridgeForwardsModernAndLegacyMessages() async throws {
        let host = FakeHost()
        let http = HTTPServer(port: 0, server: MCPServer(host: host, version: "1.0"))
        try await http.start()
        defer { http.stop() }
        let bridge = try launch(port: http.boundPort)
        defer { if bridge.process.isRunning { bridge.process.terminate() } }

        // 2026-07-28: server/discover with only _meta.
        bridge.send(Wire.message("server/discover", id: 1, params: Wire.modernParams()))
        let discover = try await bridge.reply(id: 1)
        XCTAssertTrue(discover["result"]?["supportedVersions"]?.arrayValue?.contains("2026-07-28") ?? false,
                      "\(discover)")
        XCTAssertEqual(discover["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"], "Odak")

        // Legacy: initialize, initialized (no line), tools/list.
        bridge.send(Wire.message("initialize", id: 2, params: ["protocolVersion": "2025-06-18", "capabilities": [:],
                                                               "clientInfo": ["name": "test", "version": "1"]]))
        let initialize = try await bridge.reply(id: 2)
        XCTAssertEqual(initialize["result"]?["serverInfo"]?["name"], "Odak")
        XCTAssertEqual(initialize["result"]?["protocolVersion"], "2025-06-18")
        bridge.send(Wire.message("notifications/initialized", id: nil))
        bridge.send(Wire.message("tools/list", id: 3))
        let list = try await bridge.reply(id: 3)
        XCTAssertTrue(list["result"]?["tools"]?.arrayValue?.contains { $0["name"] == "echo" } ?? false)

        // Modern tools/call with a non-ASCII name crosses as a Base64 sentinel (unknown tool, not -32020).
        bridge.send(Wire.message("tools/call", id: 4, params: Wire.modernParams(["name": "ölç", "arguments": [:]])))
        let odd = try await bridge.reply(id: 4)
        XCTAssertEqual(odd["error"]?["code"], .int(JSONRPCErrorCode.invalidParams), "\(odd)")

        XCTAssertEqual(bridge.output.lines.count, 4, "one line per request, none for the notification")

        // EOF on stdin: exit 0.
        try bridge.stdin.close()
        let exited = await waitUntil(timeout: 10) { !bridge.process.isRunning }
        XCTAssertTrue(exited)
        XCTAssertEqual(bridge.process.terminationStatus, 0)
    }

    func testBuiltBridgeRunsRequestsConcurrently() async throws {
        let host = FakeHost()
        let http = HTTPServer(port: 0, server: MCPServer(host: host, version: "1.0"))
        try await http.start()
        defer { http.stop() }
        let bridge = try launch(port: http.boundPort)
        defer { if bridge.process.isRunning { bridge.process.terminate() } }

        // `block` waits on the gate; `echo`, sent after it, must come back first.
        bridge.send(Wire.message("tools/call", id: 10, params: ["name": "block", "arguments": [:]]))
        let blocked = await waitUntil(timeout: 10) { host.blocked == 1 }
        XCTAssertTrue(blocked, "the first request reached the host")
        bridge.send(Wire.message("tools/call", id: 11, params: ["name": "echo", "arguments": ["text": "fast"]]))
        let echo = try await bridge.reply(id: 11)
        XCTAssertEqual(echo["result"]?["content"]?[0]?["text"], "fast")
        XCTAssertEqual(bridge.output.lines.count, 1, "the blocked request is still in flight")

        await host.gate.open()
        let unblocked = try await bridge.reply(id: 10)
        XCTAssertNotNil(unblocked["result"])
        XCTAssertEqual(bridge.output.lines.compactMap { try? JSONValue(parsing: $0)["id"] }, [11, 10])
        try bridge.stdin.close()
        _ = await waitUntil(timeout: 10) { !bridge.process.isRunning }
        XCTAssertEqual(bridge.process.terminationStatus, 0)
    }

    func testBuiltBridgeCancelsARequestOnTheServer() async throws {
        let host = FakeHost()
        let http = HTTPServer(port: 0, server: MCPServer(host: host, version: "1.0"))
        try await http.start()
        defer { http.stop() }
        let bridge = try launch(port: http.boundPort)
        defer { if bridge.process.isRunning { bridge.process.terminate() } }

        bridge.send(Wire.message("tools/call", id: 20, params: ["name": "sleep", "arguments": [:]]))
        let started = await waitUntil(timeout: 10) { host.sleepStartedAt != nil }
        XCTAssertTrue(started)
        bridge.send(Wire.message("notifications/cancelled", id: nil, params: ["requestId": 20]))
        let cancelled = await waitUntil(timeout: 5) { host.sleepCancelledAt != nil }
        XCTAssertTrue(cancelled, "the dropped connection cancelled the tool call on the server")
        bridge.send(Wire.message("tools/call", id: 21, params: ["name": "echo", "arguments": ["text": "next"]]))
        let next = try await bridge.reply(id: 21)
        XCTAssertEqual(next["result"]?["content"]?[0]?["text"], "next")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(bridge.output.lines.compactMap { try? JSONValue(parsing: $0)["id"] }, [21],
                       "no reply for the cancelled request")
        try bridge.stdin.close()
        _ = await waitUntil(timeout: 10) { !bridge.process.isRunning }
        XCTAssertEqual(bridge.process.terminationStatus, 0)
    }

    func testBuiltBridgeWithNoServerAnswersWithAnError() async throws {
        // A port nothing listens on: start and stop a server to find one.
        let probe = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"))
        try await probe.start()
        let port = probe.boundPort
        probe.stop()
        let bridge = try launch(port: port)
        defer { if bridge.process.isRunning { bridge.process.terminate() } }
        bridge.send(Wire.message("tools/list", id: 42))
        let reply = try await bridge.reply(id: 42)
        XCTAssertEqual(reply["error"]?["code"], .int(-32000))
        XCTAssertTrue(reply["error"]?["message"]?.stringValue?.contains("127.0.0.1:\(port)") ?? false, "\(reply)")
        try bridge.stdin.close()
        _ = await waitUntil(timeout: 10) { !bridge.process.isRunning }
        XCTAssertEqual(bridge.process.terminationStatus, 0)
    }
}
#endif
