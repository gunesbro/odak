import Foundation
import XCTest
@testable import LIFMCP

/// Parser and routing through `respond(toRawRequest:)`: no sockets, runs on Linux and macOS.
final class HTTPServerTests: XCTestCase {
    private func makeServer(maxBodyBytes: Int = HTTPServer.defaultMaxBodyBytes) -> (HTTPServer, FakeHost) {
        let host = FakeHost()
        let http = HTTPServer(port: 7421, server: MCPServer(host: host, version: "1.0"), maxBodyBytes: maxBodyBytes)
        return (http, host)
    }

    private func send(_ http: HTTPServer, _ raw: Data) async -> RawResponse {
        RawResponse(await http.respond(toRawRequest: raw))
    }

    private let initialize = Wire.message("initialize", params: ["protocolVersion": "2025-06-18"])

    func testPostRoundTrip() async {
        let (http, _) = makeServer()
        let r = await send(http, Wire.raw(headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
                                          body: initialize))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.headers["content-type"], "application/json")
        XCTAssertEqual(r.headers["content-length"], String(r.body.count))
        XCTAssertNil(r.headers["mcp-session-id"])
        XCTAssertEqual(r.json?["result"]?["serverInfo"]?["name"], "Odak")
    }

    func testQueryStringIsIgnored() async {
        let (http, _) = makeServer()
        let r = await send(http, Wire.raw(path: "/mcp?x=1", body: Wire.message("ping")))
        XCTAssertEqual(r.status, 200)
    }

    func testGetAndDeleteAre405() async {
        let (http, _) = makeServer()
        for method in ["GET", "DELETE", "PUT"] {
            let r = await send(http, Wire.raw(method, headers: ["Accept": "text/event-stream", "Mcp-Session-Id": "x"]))
            XCTAssertEqual(r.status, 405, method)
            XCTAssertEqual(r.headers["allow"], "POST", method)
        }
    }

    func testOtherPathIs404() async {
        let (http, _) = makeServer()
        let r = await send(http, Wire.raw(path: "/", body: initialize))
        XCTAssertEqual(r.status, 404)
        let sse = await send(http, Wire.raw(path: "/sse", body: initialize))
        XCTAssertEqual(sse.status, 404)
    }

    func testBadHostHeaderRejected() async {
        let (http, _) = makeServer()
        for host in ["evil.com", "evil.com:7421", "127.0.0.1:7422", "localhost:80", "127.0.0.1.evil.com:7421", "[::1]:7421"] {
            let r = await send(http, Wire.raw(host: host, body: initialize))
            XCTAssertEqual(r.status, 403, host)
            XCTAssertNotNil(r.json?["error"], host)
        }
        let missing = await send(http, Wire.raw(host: nil, body: initialize))
        XCTAssertEqual(missing.status, 403)
        // Allowed forms.
        for host in ["127.0.0.1:7421", "localhost:7421", "LOCALHOST:7421", "127.0.0.1"] {
            let r = await send(http, Wire.raw(host: host, body: initialize))
            XCTAssertEqual(r.status, 200, host)
        }
    }

    func testBadOriginRejected() async {
        let (http, _) = makeServer()
        for origin in ["http://evil.com", "http://evil.com:7421", "https://127.0.0.1:7421", "http://localhost:3000",
                       "http://localhost", "null", "file://"] {
            let r = await send(http, Wire.raw(headers: ["Origin": origin], body: initialize))
            XCTAssertEqual(r.status, 403, origin)
        }
        for origin in ["http://127.0.0.1:7421", "http://localhost:7421"] {
            let r = await send(http, Wire.raw(headers: ["Origin": origin], body: initialize))
            XCTAssertEqual(r.status, 200, origin)
        }
    }

    func testSecurityChecksComeBeforeRouting() async {
        let (http, _) = makeServer()
        let r = await send(http, Wire.raw("GET", path: "/nowhere", host: "evil.com"))
        XCTAssertEqual(r.status, 403)
    }

    func testNotificationIs202() async {
        let (http, _) = makeServer()
        let r = await send(http, Wire.raw(body: Wire.message("notifications/initialized", id: nil)))
        XCTAssertEqual(r.status, 202)
        XCTAssertTrue(r.body.isEmpty)
        XCTAssertEqual(r.headers["content-length"], "0")
    }

    func testModernRequestOverHTTPAndSessionIdNotEchoed() async {
        let (http, _) = makeServer()
        var headers = Wire.modernHeaders(method: "tools/call", name: "echo")
        headers["Mcp-Session-Id"] = "s-1"
        let r = await send(http, Wire.raw(headers: headers,
                                          body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo", "arguments": ["text": "z"]]))))
        XCTAssertEqual(r.status, 200)
        XCTAssertNil(r.headers["mcp-session-id"])
        XCTAssertEqual(r.json?["result"]?["content"]?[0]?["text"], "z")
    }

    func testModernErrorsKeepTheirHTTPStatus() async {
        let (http, _) = makeServer()
        let mismatch = await send(http, Wire.raw(headers: Wire.modernHeaders(method: "tools/call", name: "image"),
                                                 body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"]))))
        XCTAssertEqual(mismatch.status, 400)
        XCTAssertEqual(mismatch.json?["error"]?["code"], -32020)
        let unknown = await send(http, Wire.raw(headers: Wire.modernHeaders(method: "nope/nope"),
                                                body: Wire.message("nope/nope", params: Wire.modernParams())))
        XCTAssertEqual(unknown.status, 404)
        XCTAssertEqual(unknown.json?["error"]?["code"], -32601)
    }

    func testBodyTooLargeIs413() async {
        let (http, _) = makeServer()
        // Only the head is sent: the limit is enforced from Content-Length before reading the body.
        let raw = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nContent-Length: \(8 * 1024 * 1024 + 1)\r\n\r\n".utf8)
        let r = await send(http, raw)
        XCTAssertEqual(r.status, 413)
        XCTAssertEqual(r.headers["connection"], "close")

        let (small, _) = makeServer(maxBodyBytes: 16)
        let tooBig = await send(small, Wire.raw(body: initialize))
        XCTAssertEqual(tooBig.status, 413)
    }

    func testMalformedRequests() async {
        let (http, _) = makeServer()
        let cases: [(String, Int)] = [
            ("POST /mcp\r\nHost: 127.0.0.1:7421\r\n\r\n", 400),
            ("post /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\n\r\n", 400),
            ("POST /mcp HTTP/2.0\r\nHost: 127.0.0.1:7421\r\n\r\n", 505),
            ("POST /mcp HTTP/1.1\r\nHost 127.0.0.1:7421\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\n folded\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nContent-Length: -1\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 501),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nX-A: a\rb\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nX-A: a\nX-B: b\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\nHost: 127.0.0.1:7421\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nContent-Length: 0\r\nX: \r\r\n\r\n", 400),
            ("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nContent-Length: 10\r\n\r\nshort", 400),
        ]
        for (raw, status) in cases {
            let r = await send(http, Data(raw.utf8))
            XCTAssertEqual(r.status, status, raw)
        }
        // Empty POST body → JSON-RPC parse error.
        let empty = await send(http, Wire.raw(body: Data()))
        XCTAssertEqual(empty.status, 400)
        XCTAssertEqual(empty.json?["error"]?["code"], -32700)
    }

    func testParserIsIncrementalAndHandlesPipelining() {
        let one = Wire.raw(body: Wire.message("ping", id: 1))
        let two = Wire.raw(headers: ["Connection": "close"], body: Wire.message("ping", id: 2))
        var all = one
        all.append(two)
        var parser = HTTPRequestParser(maxBodyBytes: 1024)
        var requests: [HTTPRequest] = []
        for byte in all {
            parser.append(Data([byte]))
            while case .request(let r) = parser.next() { requests.append(r) }
        }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.body, Wire.message("ping", id: 1))
        XCTAssertEqual(requests.first?.keepAlive, true)
        XCTAssertEqual(requests.last?.body, Wire.message("ping", id: 2))
        XCTAssertEqual(requests.last?.keepAlive, false)
        XCTAssertEqual(requests.last?.headers["host"], "127.0.0.1:7421")
        XCTAssertEqual(parser.bufferedByteCount, 0)
    }

    func testTransferEncodingIs501() async {
        let (http, _) = makeServer()
        let r = await send(http, Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        XCTAssertEqual(r.status, 501)
        let raw = await http.respond(toRawRequest: Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7421\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        XCTAssertTrue(String(decoding: raw, as: UTF8.self).hasPrefix("HTTP/1.1 501 Not Implemented\r\n"))
    }

    func testParserExposesPendingHead() {
        var parser = HTTPRequestParser(maxBodyBytes: 1024)
        parser.append(Data("POST /mcp HTTP/1.1\r\nHost: h\r\nExpect: 100-Continue\r\nContent-Length: 5\r\n\r\nab".utf8))
        guard case .needMore = parser.next() else { return XCTFail("body incomplete") }
        XCTAssertEqual(parser.pendingContentLength, 5)
        XCTAssertTrue(parser.pendingExpectsContinue)
        parser.append(Data("cde".utf8))
        guard case .request(let r) = parser.next() else { return XCTFail("expected request") }
        XCTAssertEqual(r.body, Data("abcde".utf8))
        XCTAssertNil(parser.pendingContentLength)
        XCTAssertFalse(parser.pendingExpectsContinue)
    }

    func testGlobalBodyBudgetIs503() async {
        let host = FakeHost()
        let block = Wire.raw(body: Wire.message("tools/call", params: ["name": "block"]))
        let http = HTTPServer(port: 7421, server: MCPServer(host: host, version: "1.0"), maxBufferedBytes: 160)
        let held = Task { await http.respond(toRawRequest: block) }
        let blocked = await waitUntil(timeout: 5) { host.blocked == 1 }
        XCTAssertTrue(blocked)
        let echo = Wire.raw(body: Wire.message("tools/call", params: ["name": "echo", "arguments": ["text": "0123456789012345678901234567890123456789"]]))
        let busy = await send(http, echo)
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(busy.json?["error"]?["message"], "Server busy")
        await host.gate.open()
        let heldResponse = await held.value
        XCTAssertEqual(RawResponse(heldResponse).status, 200)
        let after = await send(http, echo)
        XCTAssertEqual(after.status, 200, "budget is released")
    }

    func testOversizedHeaderSectionIs431() {
        var parser = HTTPRequestParser(maxBodyBytes: 1024)
        parser.append(Data(("POST /mcp HTTP/1.1\r\nX: " + String(repeating: "a", count: 70_000)).utf8))
        guard case .failure(let status, _) = parser.next() else { return XCTFail("expected failure") }
        XCTAssertEqual(status, 431)
    }

    func testHostPortSplitting() {
        XCTAssertEqual(HTTPServer.splitHostPort("127.0.0.1:80")?.host, "127.0.0.1")
        XCTAssertEqual(HTTPServer.splitHostPort("127.0.0.1:80")?.port, 80)
        XCTAssertEqual(HTTPServer.splitHostPort("[::1]:9")?.host, "::1")
        XCTAssertNil(HTTPServer.splitHostPort("localhost:"))
        XCTAssertNil(HTTPServer.splitHostPort("localhost:99999"))
        XCTAssertNil(HTTPServer.splitHostPort("a/b"))
        XCTAssertNil(HTTPServer.splitHostPort(""))
    }

    // MARK: - Concurrency cap

    func testNinthConcurrentRequestIs503() async {
        let (http, host) = makeServer()
        let block = Wire.raw(body: Wire.message("tools/call", params: ["name": "block"]))
        let tasks = (0..<8).map { _ in Task { await http.respond(toRawRequest: block) } }
        let allBlocked = await waitUntil(timeout: 5) { host.blocked == 8 }
        XCTAssertTrue(allBlocked)

        let busy = await send(http, Wire.raw(body: Wire.message("ping")))
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(busy.headers["retry-after"], "1")
        XCTAssertEqual(busy.json?["error"]?["code"], -32000)
        XCTAssertEqual(busy.json?["error"]?["message"], "Server busy")

        await host.gate.open()
        for t in tasks {
            let r = RawResponse(await t.value)
            XCTAssertEqual(r.status, 200)
            XCTAssertEqual(r.json?["result"]?["content"]?[0]?["text"], "unblocked")
        }
        let after = await send(http, Wire.raw(body: Wire.message("ping")))
        XCTAssertEqual(after.status, 200, "slots are released")
    }

    func testCancelledRequestReleasesItsSlotAndCancelsTheHost() async {
        let (http, host) = makeServer()
        let raw = Wire.raw(body: Wire.message("tools/call", params: ["name": "sleep"]))
        let task = Task { await http.respond(toRawRequest: raw) }
        let started = await waitUntil(timeout: 5) { host.sleepStartedAt != nil }
        XCTAssertTrue(started)
        task.cancel()
        _ = await task.value
        XCTAssertTrue(host.sleepSawCancellationError)
        for _ in 0..<8 {
            let r = await send(http, Wire.raw(body: Wire.message("ping")))
            XCTAssertEqual(r.status, 200)
        }
    }
}
