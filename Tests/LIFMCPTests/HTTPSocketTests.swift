#if canImport(Network)
import Darwin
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
    // MARK: - Raw sockets (what URLSession cannot express)

    /// Connects to 127.0.0.1:`port`, sends `payload`, reads until the server closes or `waitSeconds` pass.
    /// Runs on a global queue so the blocking socket calls stay off the cooperative pool.
    private func rawExchange(port: UInt16, payload: Data, waitSeconds: Int = 5) async -> (response: Data, closedByServer: Bool, elapsed: TimeInterval) {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                var tv = timeval(tv_sec: waitSeconds, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                if !payload.isEmpty {
                    payload.withUnsafeBytes { _ = send(fd, $0.baseAddress, $0.count, 0) }
                }
                let start = Date()
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                var closed = false
                while true {
                    let n = recv(fd, &buf, buf.count, 0)
                    if n > 0 { out.append(contentsOf: buf[0..<n]); continue }
                    closed = n == 0
                    break
                }
                close(fd)
                cont.resume(returning: (out, closed, Date().timeIntervalSince(start)))
            }
        }
    }

    func testIdleAndPartialConnectionsCloseAfterReadTimeout() async throws {
        let http = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"), readTimeout: 0.3)
        try await http.start()
        defer { http.stop() }

        let idle = await rawExchange(port: http.boundPort, payload: Data())
        XCTAssertTrue(idle.closedByServer)
        XCTAssertTrue(idle.response.isEmpty)
        XCTAssertLessThan(idle.elapsed, 2)

        let partial = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(http.boundPort)\r\nContent-Length: 100\r\n\r\nabc".utf8)
        let slow = await rawExchange(port: http.boundPort, payload: partial)
        XCTAssertTrue(slow.closedByServer)
        XCTAssertTrue(slow.response.isEmpty)
        XCTAssertLessThan(slow.elapsed, 2)
    }

    func testOversizedBodyIs413OverSocket() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        let head = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(http.boundPort)\r\nContent-Length: \(9 * 1024 * 1024)\r\n\r\n".utf8)
        let r = await rawExchange(port: http.boundPort, payload: head)
        XCTAssertEqual(RawResponse(r.response).status, 413)
        XCTAssertTrue(r.closedByServer)
    }

    func testRawKeepAliveServesTwoRequestsThenCloses() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        let hostHeader = "127.0.0.1:\(http.boundPort)"
        var payload = Wire.raw(host: hostHeader, body: Wire.message("ping", id: 1))
        payload.append(Wire.raw(headers: ["Connection": "close"], host: hostHeader, body: Wire.message("ping", id: 2)))
        let r = await rawExchange(port: http.boundPort, payload: payload)
        XCTAssertTrue(r.closedByServer)
        let text = String(decoding: r.response, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "HTTP/1.1 200 OK").count - 1, 2)
        XCTAssertTrue(text.contains(#""id":1"#) && text.contains(#""id":2"#))
    }

    func testListensOnLoopbackOnly() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        let lsof = URL(fileURLWithPath: "/usr/sbin/lsof")
        guard FileManager.default.isExecutableFile(atPath: lsof.path) else { throw XCTSkip("lsof not available") }
        let p = Process()
        p.executableURL = lsof
        p.arguments = ["-nP", "-a", "-p", String(ProcessInfo.processInfo.processIdentifier), "-iTCP:\(http.boundPort)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertTrue(output.contains("127.0.0.1:\(http.boundPort)"), output)
        XCTAssertFalse(output.contains("*:\(http.boundPort)"), output)
    }
}
#endif
