#if canImport(Network)
import Foundation
import XCTest
@testable import LIFMCP

/// Real loopback round trips (Network.framework listener, URLSession client). macOS only.
final class HTTPSocketTests: XCTestCase {
    private func startServer() async throws -> (HTTPServer, FakeHost, URL) {
        let host = FakeHost()
        let http = HTTPServer(port: 0, server: MCPServer(host: host, version: "1.0"))
        try await http.start()
        XCTAssertTrue(http.isRunning)
        XCTAssertNotEqual(http.boundPort, 0)
        return (http, host, URL(string: "http://127.0.0.1:\(http.boundPort)/mcp")!)
    }

    private func request(_ url: URL, method: String = "POST", body: Data? = nil, headers: [String: String] = [:]) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.httpBody = body
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.timeoutInterval = 10
        return r
    }

    private func fetch(_ session: URLSession, _ request: URLRequest) async throws -> (HTTPURLResponse, JSONValue?) {
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http, data.isEmpty ? nil : try? JSONValue(parsing: data))
    }

    func testHTTPPostRoundTrip() async throws {
        let (http, _, url) = try await startServer()
        defer { http.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let (response, json) = try await fetch(session, request(url, body: Wire.message("initialize", params: ["protocolVersion": "2025-06-18"])))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(response.value(forHTTPHeaderField: "Mcp-Session-Id"))
        XCTAssertEqual(json?["result"]?["serverInfo"]?["name"], "Odak")
        XCTAssertEqual(json?["result"]?["protocolVersion"], "2025-06-18")

        // Keep-alive: further requests (likely on the same connection) keep working.
        for i in 0..<5 {
            let (r, j) = try await fetch(session, request(url, body: Wire.message("tools/call", id: .int(i), params: ["name": "echo", "arguments": ["text": .string("n\(i)")]])))
            XCTAssertEqual(r.statusCode, 200)
            XCTAssertEqual(j?["result"]?["content"]?[0]?["text"], .string("n\(i)"))
        }
    }

    func testModernRequestOverSocket() async throws {
        let (http, _, url) = try await startServer()
        defer { http.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        var headers = Wire.modernHeaders(method: "tools/call", name: "image")
        headers["Mcp-Session-Id"] = "ignored"
        let (r, json) = try await fetch(session, request(url, body: Wire.message("tools/call", params: Wire.modernParams(["name": "image"])), headers: headers))
        XCTAssertEqual(r.statusCode, 200)
        XCTAssertNil(r.value(forHTTPHeaderField: "Mcp-Session-Id"))
        XCTAssertEqual(json?["result"]?["content"]?[0]?["mimeType"], "image/png")
        XCTAssertEqual(json?["result"]?["resultType"], "complete")

        let (bad, badJSON) = try await fetch(session, request(url, body: Wire.message("tools/call", params: Wire.modernParams(["name": "echo"])),
                                                              headers: Wire.modernHeaders(method: "tools/call", name: "image")))
        XCTAssertEqual(bad.statusCode, 400)
        XCTAssertEqual(badJSON?["error"]?["code"], -32020)
    }

    func testGetDeleteAndNotificationOverSocket() async throws {
        let (http, _, url) = try await startServer()
        defer { http.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        for method in ["GET", "DELETE"] {
            let (r, _) = try await fetch(session, request(url, method: method))
            XCTAssertEqual(r.statusCode, 405, method)
        }
        let (n, body) = try await fetch(session, request(url, body: Wire.message("notifications/initialized", id: nil)))
        XCTAssertEqual(n.statusCode, 202)
        XCTAssertNil(body)
        let (o, _) = try await fetch(session, request(url, body: Wire.message("ping"), headers: ["Origin": "http://evil.com"]))
        XCTAssertEqual(o.statusCode, 403)
    }

    func testLargeBodyRoundTrip() async throws {
        let (http, _, url) = try await startServer()
        defer { http.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let text = String(repeating: "x", count: 2 * 1024 * 1024)
        let (r, json) = try await fetch(session, request(url, body: Wire.message("tools/call", params: ["name": "echo", "arguments": ["text": .string(text)]])))
        XCTAssertEqual(r.statusCode, 200)
        XCTAssertEqual(json?["result"]?["content"]?[0]?["text"]?.stringValue?.count, text.count)
    }

    func testStopAndPortInUse() async throws {
        let (http, _, _) = try await startServer()
        let other = HTTPServer(port: http.boundPort, server: MCPServer(host: FakeHost(), version: "1.0"))
        do {
            try await other.start()
            other.stop()
            XCTFail("binding a busy port must fail")
        } catch {
            XCTAssertFalse(other.isRunning)
        }
        do {
            try await http.start()
            XCTFail("second start must fail")
        } catch {
            XCTAssertEqual(error as? HTTPServerError, .alreadyRunning)
        }
        http.stop()
        XCTAssertFalse(http.isRunning)
        XCTAssertEqual(http.boundPort, 0)
    }

    func testClientCancellationCancelsTheHostCall() async throws {
        let (http, host, url) = try await startServer()
        defer { http.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let req = request(url, body: Wire.message("tools/call", params: ["name": "sleep"]))
        let task = Task { try await session.data(for: req) }
        let started = await waitUntil(timeout: 5) { host.sleepStartedAt != nil }
        XCTAssertTrue(started)
        let cancelledAt = Date()
        task.cancel()
        let seen = await waitUntil(timeout: 3) { host.sleepCancelledAt != nil }
        XCTAssertTrue(seen, "dropping the connection must cancel the tool call")
        XCTAssertTrue(host.sleepSawCancellationError)
        if let at = host.sleepCancelledAt { XCTAssertLessThan(at.timeIntervalSince(cancelledAt), 1.0) }
        _ = try? await task.value

        // The slot was released: the server still answers.
        let (r, _) = try await fetch(session, request(url, body: Wire.message("ping")))
        XCTAssertEqual(r.statusCode, 200)
    }

    func testConcurrencyCapOverSocket() async throws {
        let (http, host, url) = try await startServer()
        defer { http.stop() }
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 16
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let blockReq = request(url, body: Wire.message("tools/call", params: ["name": "block"]))
        let tasks = (0..<8).map { _ in Task { try await session.data(for: blockReq) } }
        let allBlocked = await waitUntil(timeout: 5) { host.blocked == 8 }
        XCTAssertTrue(allBlocked)
        let (busy, json) = try await fetch(session, request(url, body: Wire.message("ping")))
        XCTAssertEqual(busy.statusCode, 503)
        XCTAssertEqual(json?["error"]?["code"], -32000)
        await host.gate.open()
        for t in tasks {
            let (_, response) = try await t.value
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }
    }
}
#endif
