import Foundation
import AppKit
import OdakCore

/// One entry of File ▸ Open Recent and the empty window's Recent list.
public struct RecentFile: Codable, Equatable, Identifiable, Sendable {
    public var path: String
    public var seriesCount: Int
    public var bytes: Int64
    public var opened: Date

    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path) }
    public var name: String { url.lastPathComponent }

    public init(path: String, seriesCount: Int, bytes: Int64, opened: Date) {
        self.path = path
        self.seriesCount = seriesCount
        self.bytes = bytes
        self.opened = opened
    }
}

/// Recently opened files, newest first, persisted in `UserDefaults` (no sandbox, so plain paths suffice).
/// Also tells `NSDocumentController` so the Dock menu can list them once the app bundle declares the type.
@MainActor
public final class RecentFiles: ObservableObject {
    public static let shared = RecentFiles()
    public static let limit = 10
    static let defaultsKey = "recentFiles"

    @Published public private(set) var items: [RecentFile] = []
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([RecentFile].self, from: data) {
            items = decoded
        }
    }

    public func note(_ file: RecentFile) {
        items.removeAll { $0.path == file.path }
        items.insert(file, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
        NSDocumentController.shared.noteNewRecentDocumentURL(file.url)
    }

    public func clear() {
        items.removeAll()
        save()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// State of the embedded MCP server, shown as a dot in the sidebar footer and the empty window
/// (`MCPController` drives it through `init(_:)`).
public enum MCPStatus: Equatable, Sendable {
    case off
    case starting
    case on(port: Int, clients: Int = 0)
    /// The server could not start; the sentence explains why (localized by the view).
    case failed(MCPController.Failure)

    @MainActor
    public init(_ controller: MCPController) {
        switch controller.status {
        case .disabled: self = .off
        case .starting: self = .starting
        case .running(let port): self = .on(port: port, clients: controller.clientCount)
        case .failed(let message): self = .failed(controller.lastFailure ?? .other(message))
        }
    }
}
