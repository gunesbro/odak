import Foundation
import Darwin
import XCTest
import LIFMCP
@testable import OdakCore

/// A host with one tool, so the controller can run without a viewer.
private final class StubHost: LIFMCPHost, @unchecked Sendable {
    let tools = [ToolSpec(name: "echo", description: "Echoes.", inputSchema: ["type": "object"])]
    func call(tool: String, arguments: JSONValue) async throws -> ToolResult { ToolResult(content: [.text("ok")]) }
    func listResources() async -> [(uri: String, name: String, mimeType: String)] { [] }
    func readResource(uri: String) async throws -> String { throw MCPError.resourceNotFound(uri) }
}

/// `MCPController`: lifecycle on real loopback ports, the busy-port sentence, state and connection hooks, and
/// the client snippets.
final class MCPControllerTests: XCTestCase {
    /// A fresh defaults domain per controller (left to the test run's temporary domains).
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "odak-12-\(UUID().uuidString)")!
    }

    @MainActor
    private func controller(port: Int, defaults: UserDefaults? = nil) -> MCPController {
        let defaults = defaults ?? freshDefaults()
        defaults.set(port, forKey: MCPController.portKey)
        return MCPController(defaults: defaults, version: "test", hostFactory: { StubHost() })
    }

    /// A port nothing listens on: the kernel picks one for a socket that is bound, never listens, and is
    /// closed again (no TIME_WAIT is left behind).
    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        defer { close(fd) }
        var address = loopback(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                Darwin.bind(fd, pointer, length) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// True once nothing is bound to the port (a test bind succeeds).
    static func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = loopback(port: port)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    static func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    @MainActor
    private func waitFor(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    /// POSTs a legacy ping and returns the HTTP status.
    private static func ping(_ port: Int) async throws -> Int {
        var request = URLRequest(url: URL(string: MCPController.endpoint(port: port))!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 5
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    @MainActor
    func testControllerStartsOnAFreePortStopsAndRestarts() async throws {
        let port = try Self.freePort()
        let controller = self.controller(port: port)
        XCTAssertEqual(controller.status, .disabled)
        controller.start()
        XCTAssertEqual(controller.status, .starting, "start() returns at once")
        await controller.waitUntilSettled()
        XCTAssertEqual(controller.status, .running(port: port))
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(controller.endpoint, "http://127.0.0.1:\(port)/mcp")
        let status = try await Self.ping(port)
        XCTAssertEqual(status, 200)

        controller.stop()
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertEqual(controller.clientCount, 0)
        var refused = false
        do { _ = try await Self.ping(port) } catch { refused = true }
        XCTAssertTrue(refused, "nothing listens after stop()")

        // A port change restarts on the new port.
        controller.start()
        await controller.waitUntilSettled()
        let other = try Self.freePort()
        controller.port = other
        XCTAssertEqual(controller.status, .starting)
        await controller.waitUntilSettled()
        XCTAssertEqual(controller.status, .running(port: other))
        let otherStatus = try await Self.ping(other)
        XCTAssertEqual(otherStatus, 200)

        controller.restart()
        await controller.waitUntilSettled()
        XCTAssertEqual(controller.status, .running(port: other))

        // Turning it off stops it; on again starts it.
        controller.enabled = false
        XCTAssertEqual(controller.status, .disabled)
        controller.applySettings()
        XCTAssertEqual(controller.status, .disabled, "stays off while disabled")
        controller.enabled = true
        await controller.waitUntilSettled()
        XCTAssertEqual(controller.status, .running(port: other))
        controller.stop()

        // Late callbacks of the stopped server never come back as status.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertEqual(controller.clientCount, 0)
    }

    @MainActor
    func testBusyPortFailsWithTheSentence() async throws {
        let occupant = HTTPServer(port: 0, server: MCPServer(host: StubHost(), version: "other"))
        try await occupant.start()
        defer { occupant.stop() }
        let port = Int(occupant.boundPort)
        let controller = self.controller(port: port)
        controller.start()
        await controller.waitUntilSettled()
        let sentence = "Port \(port) is in use by another app. Choose another port in Settings ▸ Agents."
        XCTAssertEqual(controller.status, .failed(sentence))
        XCTAssertEqual(controller.lastError, sentence)
        XCTAssertEqual(controller.lastFailure, .portInUse(port: port))
        // The listener's own `.failed` delivery arrives later and keeps the sentence.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(controller.status, .failed(sentence))

        // Applying the settings again (e.g. after the user changed the port) retries.
        occupant.stop()
        let released = await waitFor { Self.isFree(port) }
        XCTAssertTrue(released)
        controller.applySettings()
        await controller.waitUntilSettled()
        XCTAssertEqual(controller.status, .running(port: port))
        XCTAssertNil(controller.lastError)
        controller.stop()
    }

    @MainActor
    func testStatusFollowsServerStateChanges() async throws {
        let port = try Self.freePort()
        let controller = self.controller(port: port)
        controller.start()
        await controller.waitUntilSettled()
        let gen = controller.generation
        // A listener that fails later (here: simulated delivery) turns the status to failed, with the sentence.
        controller.serverStateChanged(.failed("POSIXErrorCode(rawValue: 48): Address already in use"), generation: gen)
        XCTAssertEqual(controller.status,
                       .failed("Port \(port) is in use by another app. Choose another port in Settings ▸ Agents."))
        // An unexpected stop is a failure too; deliveries from an older generation are ignored.
        controller.start()
        await controller.waitUntilSettled()
        XCTAssertEqual(controller.status, .running(port: port))
        controller.serverStateChanged(.failed("boom"), generation: gen)
        XCTAssertEqual(controller.status, .running(port: port), "stale generation ignored")
        controller.serverStateChanged(.starting, generation: controller.generation)
        XCTAssertEqual(controller.status, .running(port: port), "a late .starting does not flicker")
        controller.serverStateChanged(.stopped, generation: controller.generation)
        XCTAssertEqual(controller.status,
                       .failed("The MCP server stopped unexpectedly. Turn it off and on again in Settings ▸ Agents."))
        XCTAssertEqual(controller.lastFailure, .stoppedUnexpectedly)
        controller.stop()

        // The real deliveries: a start goes .starting → .running, and the status settles on running.
        controller.start()
        let running = await waitFor { controller.status == .running(port: port) }
        XCTAssertTrue(running)
        controller.stop()
    }

    @MainActor
    func testClientCountFollowsConnections() async throws {
        let port = try Self.freePort()
        let controller = self.controller(port: port)
        controller.start()
        await controller.waitUntilSettled()
        let sockets = (0..<2).map { _ in Self.connect(port: port) }
        XCTAssertTrue(sockets.allSatisfy { $0 >= 0 })
        let two = await waitFor { controller.clientCount == 2 }
        XCTAssertTrue(two, "count is \(controller.clientCount)")
        for fd in sockets { close(fd) }
        let zero = await waitFor { controller.clientCount == 0 }
        XCTAssertTrue(zero, "count is \(controller.clientCount)")
        controller.stop()
    }

    @MainActor
    func testSnippetsUseTheLoopbackAddressAndPort() {
        let bridge = "/Applications/Odak.app/Contents/MacOS/odak-mcp"
        for client in MCPController.ClientKind.allCases {
            let text = MCPController.configSnippet(for: client, port: 7500, bridgePath: bridge)
            XCTAssertTrue(text.contains("127.0.0.1") || client == .claudeDesktop, "\(client): \(text)")
            XCTAssertTrue(text.contains("7500"), "\(client): \(text)")
            XCTAssertFalse(text.contains("localhost"), "\(client): \(text)")
        }
        XCTAssertEqual(MCPController.configSnippet(for: .claudeCode, port: 7500, bridgePath: bridge),
                       "claude mcp add --transport http odak http://127.0.0.1:7500/mcp")
        XCTAssertEqual(MCPController.configSnippet(for: .cursor, port: 7500, bridgePath: bridge),
                       #"{"mcpServers":{"odak":{"url":"http://127.0.0.1:7500/mcp"}}}"#)
        XCTAssertEqual(MCPController.configSnippet(for: .codex, port: 7500, bridgePath: bridge),
                       "[mcp_servers.odak]\nurl = \"http://127.0.0.1:7500/mcp\"")
        XCTAssertEqual(MCPController.configSnippet(for: .generic, port: 7500, bridgePath: bridge),
                       "http://127.0.0.1:7500/mcp")

        // Claude Desktop: valid JSON launching the bridge with the port.
        let desktop = MCPController.configSnippet(for: .claudeDesktop, port: 7500, bridgePath: "/Apps/Odak \"β\".app/odak-mcp")
        let object = try? JSONSerialization.jsonObject(with: Data(desktop.utf8)) as? [String: Any]
        let odak = (object?["mcpServers"] as? [String: Any])?["odak"] as? [String: Any]
        XCTAssertEqual(odak?["command"] as? String, "/Apps/Odak \"β\".app/odak-mcp")
        XCTAssertEqual(odak?["args"] as? [String], ["--port", "7500"])

        // The instance snippet uses the stored port and the bridge next to the running executable.
        let controller = self.controller(port: 7600)
        XCTAssertTrue(controller.configSnippet(for: .claudeCode).hasSuffix("http://127.0.0.1:7600/mcp"))
        XCTAssertTrue(MCPController.bridgePath.hasSuffix("/odak-mcp"))
    }

    @MainActor
    func testPortValidationAndDefaults() {
        XCTAssertEqual(MCPController.validatedPort(80), 7421)
        XCTAssertEqual(MCPController.validatedPort(70000), 7421)
        XCTAssertEqual(MCPController.validatedPort(8123), 8123)
        let defaults = freshDefaults()
        let fresh = MCPController(defaults: defaults, version: "test", hostFactory: { StubHost() })
        XCTAssertTrue(fresh.enabled, "on by default")
        XCTAssertEqual(fresh.port, 7421)
        defaults.set(80, forKey: MCPController.portKey)
        XCTAssertEqual(fresh.port, 7421, "an invalid stored port reads as the default")
        fresh.port = 99   // ignored
        XCTAssertEqual(defaults.integer(forKey: MCPController.portKey), 80)
        XCTAssertEqual(fresh.endpointURL.absoluteString, "http://127.0.0.1:7421/mcp")
    }

    /// A blocking IPv4 loopback connection; the file descriptor, or -1.
    static func connect(port: Int) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var address = loopback(port: port)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            close(fd)
            return -1
        }
        return fd
    }
}
