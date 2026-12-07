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

          --port N      the port set in Odak ▸ Settings ▸ Agents, 1024–65535 (default 7421)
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

    /// The ports Odak accepts in Settings ▸ Agents (unprivileged).
    public static let validPorts = 1024...65535

    static func port(_ text: String) throws -> Int {
        guard let value = Int(text), validPorts.contains(value) else {
            throw BridgeError("invalid port: \(text) (use the port from Odak ▸ Settings ▸ Agents, 1024–65535)")
        }
        return value
    }
}

/// Reads newline-delimited lines from a file descriptor with a length limit: a line longer than `maxLine`
/// is skipped up to its newline and reported as `.tooLong` with its first bytes (to find its id).
public final class LineReader {
    public enum Item: Equatable, Sendable {
        case line(Data)
        case tooLong(prefix: Data)
    }

    public static let prefixBytes = 4096
    private let fd: Int32
    private let maxLine: Int
    private var buffer = Data()
    private var discarding = false
    private var discardedPrefix = Data()
    private var atEnd = false

    public init(fd: Int32, maxLine: Int) {
        self.fd = fd
        self.maxLine = maxLine
    }

    /// The next line (without its newline), or nil at the end of input. Blocks while reading.
    public func next() -> Item? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if discarding {
                    discarding = false
                    return .tooLong(prefix: discardedPrefix)
                }
                if line.count > maxLine { return .tooLong(prefix: Data(line.prefix(Self.prefixBytes))) }
                return .line(line)
            }
            if discarding {
                buffer.removeAll(keepingCapacity: true)
            } else if buffer.count > maxLine {
                discarding = true
                discardedPrefix = Data(buffer.prefix(Self.prefixBytes))
                buffer.removeAll(keepingCapacity: true)
            }
            if atEnd {
                if discarding {
                    discarding = false
                    return .tooLong(prefix: discardedPrefix)
                }
                guard !buffer.isEmpty else { return nil }
                let rest = buffer
                buffer = Data()
                return rest.count > maxLine ? .tooLong(prefix: Data(rest.prefix(Self.prefixBytes))) : .line(rest)
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                #if canImport(Darwin)
                return Darwin.read(fd, raw.baseAddress, raw.count)
                #else
                return Glibc.read(fd, raw.baseAddress, raw.count)
                #endif
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                atEnd = true
            } else {
                buffer.append(contentsOf: chunk[0..<n])
            }
        }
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

        // stdin is read on this (main) thread; one consumer registers lines with the bridge in input order (so a
        // cancellation always finds the request it names), and each reply is written when it is ready.
        let (lines, feed) = AsyncStream<LineReader.Item>.makeStream()
        let consumed = InFlightCounter()
        consumed.enter()
        Task.detached {
            for await item in lines {
                switch item {
                case .line(let data):
                    let reply = await bridge.submit(line: data)
                    inFlight.enter()
                    Task.detached {
                        if let line = await reply.value { emit(line, to: output, log: log) }
                        inFlight.leave()
                    }
                case .tooLong(let prefix):
                    log("odak-mcp: input line over \(StdioBridge.maxLineBytes) bytes refused")
                    emit(StdioBridge.tooLargeLine(prefix: prefix), to: output, log: log)
                }
            }
            consumed.leave()
        }
        let reader = LineReader(fd: 0, maxLine: StdioBridge.maxLineBytes)
        while let item = reader.next() { feed.yield(item) }
        feed.finish()
        _ = consumed.waitUntilZero(timeout: drainTimeout)
        if !inFlight.waitUntilZero(timeout: drainTimeout) {
            log("odak-mcp: stdin closed; leaving replies still in flight")
        }
        exit(0)
    }

    /// Writes one reply; when stdout is gone (EPIPE: the client quit) there is no one left to answer, so the
    /// bridge stops forwarding and exits 0.
    static func emit(_ line: Data, to output: LineWriter, log: @Sendable (String) -> Void) {
        guard output.write(line) else {
            log("odak-mcp: stdout closed; exiting")
            exit(0)
        }
    }

    /// Plain `write(2)` to stderr; errors are ignored (`FileHandle.write` raises on EPIPE).
    static func logToStderr(_ message: String) {
        let bytes = Array((message + "\n").utf8)
        bytes.withUnsafeBytes { raw in
            #if canImport(Darwin)
            _ = Darwin.write(2, raw.baseAddress, raw.count)
            #else
            _ = Glibc.write(2, raw.baseAddress, raw.count)
            #endif
        }
    }
}
