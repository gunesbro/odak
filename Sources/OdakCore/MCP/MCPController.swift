import Foundation
import Network
import LIFMCP

/// Owns the embedded MCP server (`MCPServer` + `HTTPServer`) for the app: starts it at launch when
/// Settings ▸ Agents allows it, stops it on quit or when turned off, restarts it on a port change, and
/// publishes its status and the number of connected clients for the Settings pane and the sidebar dot.
///
/// The server binds 127.0.0.1 over IPv4 only, so every URL handed to clients is `http://127.0.0.1:<port>/mcp`,
/// never `localhost` (which may resolve to `::1` first).
///
/// `HTTPServer` reports state changes and connection counts on its own queues; they are moved to the main
/// actor in order (`DispatchQueue.main`), and callbacks from a server that was stopped or replaced are
/// ignored (each start has a generation number).
@MainActor
public final class MCPController: ObservableObject {
    public static let shared = MCPController()

    public enum Status: Equatable, Sendable {
        /// Not running: turned off in Settings, stopped, or not started yet.
        case disabled
        case starting
        case running(port: Int)
        /// The server could not start or stopped unexpectedly; the sentence is for people (English).
        case failed(String)
    }

    /// Why the last start failed, for a localized message in the UI.
    public enum Failure: Equatable, Sendable {
        case portInUse(port: Int)
        /// The listener failed or closed after it was running.
        case stoppedUnexpectedly
        case other(String)
    }

    /// The clients `configSnippet(for:)` has a snippet for.
    public enum ClientKind: String, CaseIterable, Sendable {
        case claudeCode, claudeDesktop, cursor, codex, generic

        /// The name shown above the snippet (product names, not translated).
        public var displayName: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .claudeDesktop: return "Claude Desktop"
            case .cursor: return "Cursor"
            case .codex: return "Codex"
            case .generic: return "Other clients"
            }
        }
    }

    // MARK: Settings keys

    public nonisolated static let enabledKey = "mcp.enabled"
    public nonisolated static let portKey = "mcp.port"
    public nonisolated static let defaultPort = 7421

    /// Valid listening ports (unprivileged).
    public nonisolated static func isValidPort(_ port: Int) -> Bool { (1024...65535).contains(port) }
    /// The stored port if valid, else the default. The server reads the port only through this.
    public nonisolated static func validatedPort(_ stored: Int) -> Int { isValidPort(stored) ? stored : defaultPort }
    /// "http://127.0.0.1:7421/mcp".
    public nonisolated static func endpoint(port: Int) -> String { "http://127.0.0.1:\(port)/mcp" }

    // MARK: Published state

    @Published public private(set) var status: Status = .disabled
    /// Open connections to the server (agents keep one open while they work).
    @Published public private(set) var clientCount = 0
    /// The English sentence of the last failure, nil once a start succeeds.
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastFailure: Failure?

    /// Builds the tool host for each start. The app sets the full host (UI bridge, export settings) at launch.
    public var hostFactory: @MainActor () -> any LIFMCPHost
    public let defaults: UserDefaults
    private let version: String

    private var http: HTTPServer?
    private var startTask: Task<Void, Never>?
    /// The port the current server was asked to bind.
    private var requestedPort: Int?
    /// Incremented on every start and stop; callbacks of older servers are dropped.
    private(set) var generation: UInt64 = 0

    public init(defaults: UserDefaults = .standard,
                version: String = MCPController.appVersion,
                hostFactory: (@MainActor () -> any LIFMCPHost)? = nil) {
        self.defaults = defaults
        self.version = version
        self.hostFactory = hostFactory ?? { ViewerMCPHost(viewer: .shared) }
    }

    public nonisolated static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    // MARK: Settings

    /// Settings ▸ Agents ▸ "Allow AI agents…" (default on). Setting it starts or stops the server.
    public var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            applySettings()
        }
    }

    /// The validated port (default 7421). Setting a valid port restarts a running server on it.
    public var port: Int {
        get { Self.validatedPort(defaults.object(forKey: Self.portKey) as? Int ?? Self.defaultPort) }
        set {
            guard Self.isValidPort(newValue) else { return }
            defaults.set(newValue, forKey: Self.portKey)
            applySettings()
        }
    }

    public var endpoint: String { Self.endpoint(port: port) }
    public var endpointURL: URL { URL(string: endpoint)! }

    /// Brings the server in line with the stored settings: off when disabled; started when enabled and not
    /// running; restarted when it runs (or is starting, or failed) on another port. Called at launch and
    /// whenever Settings changes the switch or the port.
    public func applySettings() {
        guard enabled else {
            stop()
            return
        }
        switch status {
        case .running, .starting:
            if requestedPort != port { restart() }
        case .disabled, .failed:
            restart()
        }
    }

    // MARK: Lifecycle

    /// Starts the server on the stored port if it is not running or starting. Returns at once; the listener
    /// becomes ready off the main actor and `status` follows.
    public func start() {
        guard http == nil else { return }
        let port = self.port
        generation += 1
        let gen = generation
        let server = HTTPServer(port: UInt16(port), server: MCPServer(host: hostFactory(), version: version))
        server.onStateChange = { [weak self] state in
            // A serial queue delivers states in order; `DispatchQueue.main` keeps that order.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { () -> Void in self?.serverStateChanged(state, generation: gen) }
            }
        }
        server.onConnectionsChange = { [weak self] count in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { () -> Void in self?.connectionsChanged(count, generation: gen) }
            }
        }
        http = server
        requestedPort = port
        status = .starting
        clientCount = 0
        startTask = Task { [weak self] in
            // A port released a moment ago (restart, port change back) may still be closing: a busy port is
            // retried briefly before it counts as taken by another app.
            var retries = Self.busyPortRetries
            while true {
                do {
                    try await server.start()
                    self?.started(generation: gen, port: Int(server.boundPort))
                    return
                } catch is CancellationError {
                    return   // stop() or restart() came first
                } catch {
                    let failure = Self.failure(message: String(describing: error), error: error, port: port)
                    if case .portInUse = failure, retries > 0, self?.generation == gen {
                        retries -= 1
                        try? await Task.sleep(nanoseconds: Self.busyPortRetryDelay)
                        guard self?.generation == gen else { return }
                        continue
                    }
                    self?.failed(generation: gen, failure: failure)
                    return
                }
            }
        }
    }

    static let busyPortRetries = 3
    static let busyPortRetryDelay: UInt64 = 100_000_000

    /// Stops the server and closes every connection (in-flight tool calls are cancelled).
    public func stop() {
        generation += 1
        let server = http
        http = nil
        requestedPort = nil
        startTask?.cancel()
        startTask = nil
        server?.stop()
        status = .disabled
        clientCount = 0
    }

    public func restart() {
        stop()
        start()
    }

    /// Waits until the current start attempt has finished (ready, failed or cancelled). For tests.
    public func waitUntilSettled() async {
        await startTask?.value
    }

    // MARK: Server callbacks

    private func started(generation gen: UInt64, port: Int) {
        guard gen == generation, status == .starting else { return }
        status = .running(port: port)
        lastError = nil
        lastFailure = nil
    }

    private func failed(generation gen: UInt64, failure: Failure) {
        guard gen == generation else { return }
        http?.stop()
        http = nil
        status = .failed(Self.sentence(for: failure))
        lastFailure = failure
        lastError = Self.sentence(for: failure)
        clientCount = 0
    }

    /// Follows `HTTPServer.onStateChange` for the current server. While starting, the outcome comes from
    /// `start()` itself (which retries a briefly busy port), so deliveries only confirm `.running`; once
    /// running, a listener that fails, or a `.stopped` we did not ask for, turns the status to failed.
    func serverStateChanged(_ state: ServerState, generation gen: UInt64) {
        guard gen == generation else { return }
        switch state {
        case .starting:
            break
        case .running(let port):
            started(generation: gen, port: Int(port))
        case .failed(let message):
            guard case .running = status else { return }
            failed(generation: gen, failure: Self.failure(message: message, error: nil, port: requestedPort ?? port))
        case .stopped:
            guard case .running = status else { return }
            failed(generation: gen, failure: .stoppedUnexpectedly)
        }
    }

    func connectionsChanged(_ count: Int, generation gen: UInt64) {
        guard gen == generation, http != nil else { return }
        clientCount = count
    }

    // MARK: Failure text

    nonisolated static func failure(message: String, error: Error?, port: Int) -> Failure {
        if let nw = error as? NWError, case .posix(let code) = nw, code == .EADDRINUSE { return .portInUse(port: port) }
        if let posix = error as? POSIXError, posix.code == .EADDRINUSE { return .portInUse(port: port) }
        if message.contains("Address already in use") || message.contains("EADDRINUSE") { return .portInUse(port: port) }
        return .other(message)
    }

    /// The English sentence for `status` and `lastError`.
    public nonisolated static func sentence(for failure: Failure) -> String {
        switch failure {
        case .portInUse(let port):
            return "Port \(port) is in use by another app. Choose another port in Settings ▸ Agents."
        case .stoppedUnexpectedly:
            return "The MCP server stopped unexpectedly. Turn it off and on again in Settings ▸ Agents."
        case .other(let message):
            return "The MCP server couldn’t start: \(message)"
        }
    }

    // MARK: Client configuration

    /// The `odak-mcp` stdio bridge: `Contents/MacOS/odak-mcp` inside the app bundle, or next to the `Odak`
    /// executable in a development build (`.build/debug`).
    public nonisolated static var bridgePath: String {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            return bundle.appendingPathComponent("Contents/MacOS/odak-mcp").path
        }
        let executable = Bundle.main.executableURL ?? bundle.appendingPathComponent("Odak")
        return executable.deletingLastPathComponent().appendingPathComponent("odak-mcp").path
    }

    public func configSnippet(for client: ClientKind) -> String {
        Self.configSnippet(for: client, port: port, bridgePath: Self.bridgePath)
    }

    /// Ready-to-paste configuration for each client.
    /// - Claude Code: its CLI command (Streamable HTTP).
    /// - Claude Desktop: `claude_desktop_config.json`, launching the stdio bridge (it starts Odak when needed).
    /// - Cursor: `~/.cursor/mcp.json` with the URL.
    /// - Codex: `~/.codex/config.toml`; Codex speaks Streamable HTTP through `url`.
    /// - Generic: the endpoint URL.
    public nonisolated static func configSnippet(for client: ClientKind, port: Int, bridgePath: String) -> String {
        let url = endpoint(port: port)
        switch client {
        case .claudeCode:
            return "claude mcp add --transport http odak \(url)"
        case .claudeDesktop:
            return """
            {
              "mcpServers": {
                "odak": {
                  "command": "\(jsonEscaped(bridgePath))",
                  "args": ["--port", "\(port)"]
                }
              }
            }
            """
        case .cursor:
            return #"{"mcpServers":{"odak":{"url":"\#(url)"}}}"#
        case .codex:
            return """
            [mcp_servers.odak]
            url = "\(url)"
            """
        case .generic:
            return url
        }
    }

    nonisolated static func jsonEscaped(_ s: String) -> String {
        var out = ""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}
