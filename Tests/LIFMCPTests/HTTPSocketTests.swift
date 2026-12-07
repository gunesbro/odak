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
    private func rawExchange(port: UInt16, payload: Data, waitSeconds: Int = 5) async -> (response: Data, closedByServer: Bool, elapsed: TimeInterval) {
        await offPool {
            let c = RawClient(port: port, recvTimeoutSeconds: waitSeconds)
            defer { c.close() }
            if !payload.isEmpty { c.send(payload) }
            let start = Date()
            let r = c.read(until: { _ in false })
            return (r.data, r.closed, Date().timeIntervalSince(start))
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
    // MARK: - Fix round 1: lifecycle, hooks, hardening

    func testStopBeforeReadyMakesStartThrowCancellation() async throws {
        let http = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"))
        http.onStateChange = { [weak http] state in
            if state == .starting { http?.stop() }
        }
        let outcome = Outcome()
        let task = Task {
            do { try await http.start(); outcome.set("started") } catch is CancellationError { outcome.set("cancelled") } catch { outcome.set("other: \(error)") }
        }
        let finished = await waitUntil(timeout: 2) { outcome.value != nil }
        XCTAssertTrue(finished, "start() must not hang when stop() runs before .ready")
        XCTAssertEqual(outcome.value, "cancelled")
        XCTAssertFalse(http.isRunning)
        XCTAssertEqual(http.state, .stopped)
        if !finished { task.cancel() }
    }

    func testRestartIgnoresLateCallbacksOfTheOldListener() async throws {
        let host = FakeHost()
        let http = HTTPServer(port: 0, server: MCPServer(host: host, version: "1.0"))
        try await http.start()
        http.stop()
        try await http.start()
        defer { http.stop() }
        // Give the first listener's late .cancelled callback time to arrive.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(http.isRunning)
        XCTAssertEqual(http.state, .running(port: http.boundPort))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "http://127.0.0.1:\(http.boundPort)/mcp")!
        let (r, _) = try await fetch(session, request(url, body: Wire.message("ping")))
        XCTAssertEqual(r.statusCode, 200)
    }

    func testStateChangeHook() async throws {
        let states = Recorder<ServerState>()
        let http = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"))
        http.onStateChange = { states.append($0) }
        XCTAssertEqual(http.state, .stopped)
        try await http.start()
        let port = http.boundPort
        http.stop()
        http.flushStateDeliveries()  // deliveries are asynchronous
        XCTAssertEqual(states.values, [.starting, .running(port: port), .stopped])

        // A busy port reports .failed.
        try await http.start()
        defer { http.stop() }
        let busyStates = Recorder<ServerState>()
        let other = HTTPServer(port: http.boundPort, server: MCPServer(host: FakeHost(), version: "1.0"))
        other.onStateChange = { busyStates.append($0) }
        do { try await other.start(); other.stop(); XCTFail("port is busy") } catch {}
        other.flushStateDeliveries()
        XCTAssertEqual(busyStates.values.first, .starting)
        guard case .failed(let message)? = busyStates.values.last else { return XCTFail("expected .failed, got \(busyStates.values)") }
        XCTAssertFalse(message.isEmpty)
        if case .failed = other.state {} else { XCTFail("state should stay .failed") }
    }

    func testConnectionCountAndThrottledHook() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        let counts = Recorder<Int>()
        http.onConnectionsChange = { counts.append($0) }
        let port = http.boundPort
        let clients = await offPool { (0..<3).map { _ in RawClient(port: port) } }
        let three = await waitUntil(timeout: 3) { http.activeConnectionCount == 3 && counts.values.last == 3 }
        XCTAssertTrue(three, "count \(http.activeConnectionCount), hook \(counts.values)")
        let firstBurst = counts.values.count
        XCTAssertLessThanOrEqual(firstBurst, 2, "three connects inside 250 ms are coalesced")
        await offPool { for c in clients { c.close() } }
        let zero = await waitUntil(timeout: 3) { http.activeConnectionCount == 0 && counts.values.last == 0 }
        XCTAssertTrue(zero, "count \(http.activeConnectionCount), hook \(counts.values)")
    }

    func testConnectionCapClosesTheSeventeenth() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        XCTAssertEqual(http.maxConnections, 16)
        let port = http.boundPort
        let clients = await offPool { (0..<16).map { _ in RawClient(port: port) } }
        let full = await waitUntil(timeout: 3) { http.activeConnectionCount == 16 }
        XCTAssertTrue(full)
        // The 17th is cancelled at once (FIN or reset); without the cap the read would wait for the 3 s timeout.
        let extra = await rawExchange(port: port, payload: Data(), waitSeconds: 3)
        XCTAssertTrue(extra.response.isEmpty)
        XCTAssertLessThan(extra.elapsed, 2, "the 17th connection is closed by the server")
        XCTAssertEqual(http.activeConnectionCount, 16)
        await offPool { for c in clients { c.close() } }
    }

    func testExpectContinue() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        let port = http.boundPort
        let body = Wire.message("ping", id: 7)
        let result = await offPool { () -> (interim: String, final: String) in
            let c = RawClient(port: port)
            defer { c.close() }
            c.send(Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-continue\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8))
            let interim = c.read(until: { String(decoding: $0, as: UTF8.self).contains("\r\n\r\n") })
            c.send(body)
            let rest = c.read(until: { _ in false })
            return (String(decoding: interim.data, as: UTF8.self), String(decoding: rest.data, as: UTF8.self))
        }
        XCTAssertTrue(result.interim.hasPrefix("HTTP/1.1 100 Continue\r\n\r\n"), result.interim)
        let all = result.interim + result.final
        XCTAssertTrue(all.contains("HTTP/1.1 200 OK"), all)
        XCTAssertTrue(all.contains(#""id":7"#), all)

        // Over the cap: 413 straight away, no 100.
        let tooBig = await rawExchange(port: port, payload: Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-continue\r\nContent-Length: \(9 * 1024 * 1024)\r\n\r\n".utf8))
        let text = String(decoding: tooBig.response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 413"), text)
        XCTAssertFalse(text.contains("100 Continue"))
    }

    func testErrorResponseSurvivesUnreadBody() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        var payload = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(http.boundPort)\r\nContent-Length: \(9 * 1024 * 1024)\r\n\r\n".utf8)
        payload.append(Data(repeating: 0x61, count: 48 * 1024))
        let r = await rawExchange(port: http.boundPort, payload: payload)
        XCTAssertEqual(RawResponse(r.response).status, 413)
        XCTAssertTrue(r.closedByServer, "half-close + drain ends in an orderly close, not a reset")
        XCTAssertLessThan(r.elapsed, 3)
    }

    func testWriteTimeoutClosesAClientThatNeverReads() async throws {
        let http = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"), readTimeout: 0.5)
        try await http.start()
        defer { http.stop() }
        let port = http.boundPort
        let body = Wire.message("tools/call", params: ["name": "big", "arguments": ["bytes": .int(64 * 1024 * 1024)]])
        let client = await offPool { () -> RawClient in
            let c = RawClient(port: port, receiveBuffer: 4096)
            c.send(Wire.raw(host: "127.0.0.1:\(port)", body: body))
            return c
        }
        defer { client.close() }
        let connected = await waitUntil(timeout: 2) { http.activeConnectionCount == 1 }
        XCTAssertTrue(connected)
        // The response (64 MiB) cannot fit the socket buffers; the client never reads it.
        let dropped = await waitUntil(timeout: 10) { http.activeConnectionCount == 0 }
        XCTAssertTrue(dropped, "a stalled write must not pin the connection")
    }

    // MARK: - Fix round 2

    func testStateCallbacksArriveInChangeOrderUnderContention() async throws {
        let http = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"))
        http.stateChangeLog = []
        let delivered = Recorder<ServerState>()
        http.onStateChange = { delivered.append($0) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<15 {
                        try? await http.start()
                        try? await Task.sleep(nanoseconds: 1_000_000)
                        http.stop()
                    }
                }
            }
            for _ in 0..<2 {
                group.addTask {
                    for _ in 0..<20 {
                        http.stop()
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                }
            }
        }
        http.stop()
        http.flushStateDeliveries()
        let log = try XCTUnwrap(http.stateChangeLog)
        XCTAssertGreaterThan(log.count, 4)
        XCTAssertTrue(log.contains { if case .running = $0 { return true }; return false },
                      "contention must also interleave .running: \(log)")
        XCTAssertEqual(delivered.values.count, log.count)
        XCTAssertEqual(delivered.values, log, "callbacks arrive in the order of the changes")
        XCTAssertEqual(delivered.values.last, http.state)
        XCTAssertEqual(http.state, .stopped)
    }

    /// Deterministic: the first delivery stalls 300 ms while two complete start/stop cycles happen;
    /// everything queued behind it must still arrive, in change order.
    func testStateDeliveriesQueueBehindASlowCallback() async throws {
        let http = HTTPServer(port: 0, server: MCPServer(host: FakeHost(), version: "1.0"))
        http.stateChangeLog = []
        let delivered = Recorder<ServerState>()
        let firstCall = Outcome()
        http.onStateChange = { state in
            if firstCall.value == nil {
                firstCall.set("slow")
                Thread.sleep(forTimeInterval: 0.3)
            }
            delivered.append(state)
        }
        try await http.start()
        let port1 = http.boundPort
        http.stop()
        try await http.start()
        let port2 = http.boundPort
        http.stop()
        let queuedBehind = delivered.values.count
        http.flushStateDeliveries()
        let expected: [ServerState] = [.starting, .running(port: port1), .stopped,
                                       .starting, .running(port: port2), .stopped]
        XCTAssertEqual(http.stateChangeLog, expected)
        XCTAssertEqual(delivered.values, expected)
        XCTAssertLessThan(queuedBehind, expected.count, "deliveries were still queued behind the slow callback")
    }

    func testPipelinedInputWhileBusyIsCappedAtMaxHeaderBytes() async throws {
        let (http, host, _) = try await startServer()
        defer { http.stop() }
        var payload = Wire.raw(host: "127.0.0.1:\(http.boundPort)", body: Wire.message("tools/call", params: ["name": "sleep"]))
        payload.append(Data(repeating: 0x61, count: 4 * HTTPRequestParser.maxHeaderBytes))
        let r = await rawExchange(port: http.boundPort, payload: payload)
        XCTAssertTrue(r.response.isEmpty, String(decoding: r.response, as: UTF8.self))
        XCTAssertLessThan(r.elapsed, 3)
        let cancelled = await waitUntil(timeout: 2) { host.sleepCancelledAt != nil }
        XCTAssertTrue(cancelled, "closing the connection cancels the in-flight request")
        XCTAssertEqual(http.activeConnectionCount, 0)
    }

    func testContinueRequiresValidHostAndHTTP11() async throws {
        let (http, _, _) = try await startServer()
        defer { http.stop() }
        let port = http.boundPort
        let body = Wire.message("ping", id: 3)

        let bad = await rawExchange(port: port, payload: Data(
            "POST /mcp HTTP/1.1\r\nHost: evil.com:\(port)\r\nExpect: 100-continue\r\nContent-Length: \(body.count)\r\n\r\n".utf8))
        let badText = String(decoding: bad.response, as: UTF8.self)
        XCTAssertTrue(badText.hasPrefix("HTTP/1.1 403"), badText)
        XCTAssertFalse(badText.contains("100 Continue"))

        let old = await offPool { () -> (first: Data, rest: String) in
            let c = RawClient(port: port, recvTimeoutSeconds: 1)
            defer { c.close() }
            c.send(Data("POST /mcp HTTP/1.0\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-continue\r\nContent-Length: \(body.count)\r\n\r\n".utf8))
            let first = c.read(until: { _ in true })  // times out after 1 s if nothing is sent
            c.send(body)
            let rest = c.read(until: { _ in false })
            return (first.data, String(decoding: rest.data, as: UTF8.self))
        }
        XCTAssertTrue(old.first.isEmpty, "no 100 Continue for HTTP/1.0: \(String(decoding: old.first, as: UTF8.self))")
        XCTAssertTrue(old.rest.hasPrefix("HTTP/1.1 200 OK"), old.rest)
        XCTAssertTrue(old.rest.contains(#""id":3"#))
    }
}

/// Runs blocking work on a global queue, off the cooperative pool.
func offPool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: body()) } }
}

/// A blocking BSD-socket client for wire-level tests.
final class RawClient: @unchecked Sendable {
    private let fd: Int32

    init(port: UInt16, recvTimeoutSeconds: Int = 5, receiveBuffer: Int32? = nil) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if var size = receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var tv = timeval(tv_sec: recvTimeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    func send(_ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if n <= 0 { return }
                offset += n
            }
        }
    }

    /// Reads until `done(accumulated)` holds, the peer closes (`closed`), or the receive timeout passes.
    func read(until done: (Data) -> Bool) -> (data: Data, closed: Bool) {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 {
                out.append(contentsOf: buf[0..<n])
                if done(out) { return (out, false) }
                continue
            }
            return (out, n == 0)
        }
    }

    func close() { Darwin.close(fd) }
}

/// Thread-safe append-only log for callbacks.
final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.synchronized { items.append(item) } }
    var values: [T] { lock.synchronized { items } }
}

final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String?
    func set(_ v: String) { lock.synchronized { _value = v } }
    var value: String? { lock.synchronized { _value } }
}
#endif
