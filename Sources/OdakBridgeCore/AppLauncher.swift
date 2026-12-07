import Foundation

/// Starts Odak for the bridge, in this order:
/// 1. `open -g -b app.odak.Odak` (succeeds when Launch Services knows the bundle id; `-g` keeps the agent's
///    app in front);
/// 2. when `odak-mcp` runs from inside an app bundle (`Odak.app/Contents/MacOS/odak-mcp`): `open -g` on that
///    bundle, and failing that the sibling executable `Contents/MacOS/Odak` itself, detached from our stdio;
/// 3. otherwise a clear error.
///
/// The bundle id is set by the app's Info.plist (Task 13).
public struct AppLauncher: BridgeLauncher {
    public static let bundleIdentifier = "app.odak.Odak"

    /// The running `odak-mcp` executable (symlinks resolved). A path, not a URL: `URL` is not `Sendable` in
    /// every Foundation this builds with.
    public let executablePath: String
    let openTool: String
    let log: @Sendable (String) -> Void

    public init(executableURL: URL, openTool: String = "/usr/bin/open", log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.executablePath = executableURL.resolvingSymlinksInPath().path
        self.openTool = openTool
        self.log = log
    }

    /// `Odak.app` when the executable is `Odak.app/Contents/MacOS/<name>`.
    public static func enclosingApp(of executable: URL) -> URL? {
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              app.pathExtension == "app" else { return nil }
        return app
    }

    public func launch() async throws {
        if await Self.run(openTool, ["-g", "-b", Self.bundleIdentifier]) == 0 {
            log("odak-mcp: launched \(Self.bundleIdentifier)")
            return
        }
        if let app = Self.enclosingApp(of: URL(fileURLWithPath: executablePath)) {
            if await Self.run(openTool, ["-g", app.path]) == 0 {
                log("odak-mcp: launched \(app.path)")
                return
            }
            let sibling = app.appendingPathComponent("Contents/MacOS/Odak")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                let process = Process()
                process.executableURL = sibling
                // Never let the app write into the JSON-RPC stream.
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    log("odak-mcp: started \(sibling.path)")
                    return
                } catch {
                    throw BridgeError("Odak is not running and could not be started from \(sibling.path): "
                        + "\(error.localizedDescription)")
                }
            }
        }
        throw BridgeError("Odak is not running, and odak-mcp could not start it: no app with bundle id "
            + "\(Self.bundleIdentifier) is installed and odak-mcp is not inside Odak.app. Open Odak, or use the "
            + "odak-mcp inside Odak.app/Contents/MacOS.")
    }

    /// Runs a tool with no stdio of its own and returns its exit status (-1 when it cannot run).
    static func run(_ tool: String, _ arguments: [String]) async -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: tool) else { return -1 }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: -1)
            }
        }
    }
}
