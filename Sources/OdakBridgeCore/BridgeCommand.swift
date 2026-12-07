import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `odak-mcp [--port N] [--no-launch]`.
public struct BridgeOptions: Equatable, Sendable {
    public var port = 7421
    public var launch = true
    public var help = false

    public init(port: Int = 7421, launch: Bool = true, help: Bool = false) {
        self.port = port
        self.launch = launch
        self.help = help
    }

    public static let usage = """
        usage: odak-mcp [--port N] [--no-launch]

        Connects an MCP client that speaks stdio (newline-delimited JSON-RPC) to Odak's MCP server at
        http://127.0.0.1:<port>/mcp. Starts Odak when nothing answers, unless --no-launch is given.

          --port N      the port set in Odak ▸ Settings ▸ Agents (default 7421)
          --no-launch   never start Odak; report an error instead
        """

    public static func parse(_ arguments: [String]) throws -> BridgeOptions {
        var options = BridgeOptions()
        var i = 0
        while i < arguments.count {
            let argument = arguments[i]
            switch argument {
            case "--port", "-p":
                i += 1
                guard i < arguments.count else { throw BridgeError("--port needs a number") }
                options.port = try port(arguments[i])
            case _ where argument.hasPrefix("--port="):
                options.port = try port(String(argument.dropFirst("--port=".count)))
            case "--no-launch":
                options.launch = false
            case "--help", "-h":
                options.help = true
            default:
                throw BridgeError("unknown argument: \(argument)")
            }
            i += 1
        }
        return options
    }

    static func port(_ text: String) throws -> Int {
        guard let value = Int(text), (1...65535).contains(value) else { throw BridgeError("invalid port: \(text)") }
        return value
    }
}

/// Writes whole lines to a file descriptor, one writer at a time.
public final class LineWriter: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()

    public init(fd: Int32) { self.fd = fd }

    /// Writes `line` and a newline. Returns false when the reader is gone.
    @discardableResult
    public func write(_ line: Data) -> Bool {
        var bytes = line
        bytes.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        return bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                #if canImport(Darwin)
                let n = Darwin.write(fd, base + offset, buffer.count - offset)
                #else
                let n = Glibc.write(fd, base + offset, buffer.count - offset)
                #endif
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }
}

/// Counts work in flight; `waitUntilZero` blocks the calling thread (the stdin thread at exit).
public final class InFlightCounter: @unchecked Sendable {
    private let condition = NSCondition()
    private var count = 0

    public init() {}

    public func enter() {
        condition.lock()
        count += 1
        condition.unlock()
    }

    public func leave() {
        condition.lock()
        count -= 1
        if count == 0 { condition.broadcast() }
        condition.unlock()
    }

    /// True when the count reached zero within `timeout` seconds.
    public func waitUntilZero(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while count > 0 {
            if !condition.wait(until: deadline) { return count == 0 }
        }
        return true
    }
}

/// The `odak-mcp` process: reads stdin line by line on the main thread, handles each line in its own task
/// (requests run concurrently), writes each reply as one line to stdout as soon as it is ready, logs to
/// stderr only, and exits 0 at the end of stdin (after up to `drainTimeout` for replies still in flight).
public enum BridgeCommand {
    public static let drainTimeout: TimeInterval = 5

    public static func main(arguments: [String] = ProcessInfo.processInfo.arguments) -> Never {
        let options: BridgeOptions
        do {
            options = try BridgeOptions.parse(Array(arguments.dropFirst()))
        } catch {
            logToStderr("odak-mcp: \(error)\n\(BridgeOptions.usage)")
            exit(64)
        }
        if options.help {
            logToStderr(BridgeOptions.usage)
            exit(0)
        }
        signal(SIGPIPE, SIG_IGN)

        let log: @Sendable (String) -> Void = { logToStderr($0) }
        let transport = HTTPBridgeTransport(port: options.port)
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: arguments.first ?? "odak-mcp")
        let launcher: (any BridgeLauncher)? = options.launch ? AppLauncher(executableURL: executable, log: log) : nil
        let bridge = StdioBridge(transport: transport, launcher: launcher, log: log)
        let output = LineWriter(fd: 1)
        let inFlight = InFlightCounter()
        log("odak-mcp: forwarding stdio to \(transport.endpoint)" + (options.launch ? "" : " (no launch)"))

        while let line = readLine(strippingNewline: true) {
            let data = Data(line.utf8)
            inFlight.enter()
            Task.detached {
                if let reply = await bridge.handle(line: data) { output.write(reply) }
                inFlight.leave()
            }
        }
        if !inFlight.waitUntilZero(timeout: drainTimeout) {
            log("odak-mcp: stdin closed; leaving replies still in flight")
        }
        exit(0)
    }

    static func logToStderr(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
