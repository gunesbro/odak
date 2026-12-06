import Foundation
import LIFRender
import OdakCore

/// Where exports go: the Desktop, the folder of the .lif, or a chosen folder.
public enum ExportDestination: Codable, Hashable, Sendable {
    case desktop
    case sameFolder
    case folder(String)

    /// The folder for a file at `lifURL` (the Desktop when the .lif's folder is unknown).
    public func folderURL(lifURL: URL?) -> URL {
        switch self {
        case .desktop: return Self.desktopURL
        case .sameFolder: return lifURL?.deletingLastPathComponent() ?? Self.desktopURL
        case .folder(let path): return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    static var desktopURL: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
    }
}

/// The Destination pop-up's content: Desktop, Same folder as the .lif, up to three recent folders (newest
/// first, no duplicates, none that equals a fixed entry), then Choose…. Pure (tested); persisted as JSON in
/// `UserDefaults` by `ExportSettingsStore`.
public struct DestinationMenuModel: Equatable, Sendable {
    public static let recentLimit = 3

    public private(set) var recent: [String]

    public init(recent: [String] = []) {
        self.recent = []
        for path in recent.reversed() { note(path) }
    }

    /// Records a folder chosen with Choose… (or used for an export): it moves to the top of the recents.
    public mutating func note(_ path: String) {
        let normalized = Self.normalize(path)
        recent.removeAll { Self.normalize($0) == normalized }
        recent.insert(normalized, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast(recent.count - Self.recentLimit) }
    }

    /// Drops a folder from the recents (it no longer exists).
    public mutating func remove(_ path: String) {
        let normalized = Self.normalize(path)
        recent.removeAll { Self.normalize($0) == normalized }
    }

    /// The entries in menu order; `selection` is checked.
    public func items(selection: ExportDestination) -> [Item] {
        var items: [Item] = [
            Item(destination: .desktop, isChecked: selection == .desktop),
            Item(destination: .sameFolder, isChecked: selection == .sameFolder),
        ]
        var folders = recent
        // A chosen folder that is not among the recents is still shown (and checked).
        if case .folder(let path) = selection, !folders.contains(Self.normalize(path)) {
            folders.insert(Self.normalize(path), at: 0)
        }
        for path in folders {
            let destination = ExportDestination.folder(path)
            items.append(Item(destination: destination, isChecked: Self.matches(selection, path)))
        }
        return items
    }

    public struct Item: Equatable, Sendable, Identifiable {
        public let destination: ExportDestination
        public let isChecked: Bool
        public var id: ExportDestination { destination }

        public var isRecent: Bool {
            if case .folder = destination { return true }
            return false
        }
    }

    static func normalize(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        if p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private static func matches(_ selection: ExportDestination, _ path: String) -> Bool {
        if case .folder(let selected) = selection { return normalize(selected) == path }
        return false
    }
}

/// Every choice of the export sheet except the destination. Remembered after each export, so ⌘E (Export
/// Again) repeats it.
public struct ExportPreferences: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// What you see: JPEG, PNG or 8-bit TIFF with display settings applied.
        case rendered
        /// Native bit depth TIFF, no display settings.
        case raw
    }

    public enum Format: String, Codable, CaseIterable, Sendable {
        case jpeg, png, tiff
    }

    public var kind: Kind = .rendered
    public var format: Format = .jpeg
    /// JPEG quality 0.5…1.
    public var quality: Double = 0.9
    public var scale: Int = 1
    public var separateChannels = false
    public var tintSeparate = false
    public var scaleBar = true
    public var template = NamingTemplate()
    public var conflict: ConflictPolicy = .addNumber

    public init() {}

    public var options: ExportOptions {
        let exportFormat: ExportFormat
        switch (kind, format) {
        case (.raw, _): exportFormat = .tiffRaw
        case (.rendered, .jpeg): exportFormat = .jpeg
        case (.rendered, .png): exportFormat = .png
        case (.rendered, .tiff): exportFormat = .tiff8
        }
        return ExportOptions(format: exportFormat, jpegQuality: min(max(quality, 0.5), 1),
                             scaleBar: kind == .rendered && scaleBar, scale: kind == .raw ? 1 : scale,
                             channels: separateChannels ? .separate : .composite,
                             tintSeparateChannels: tintSeparate)
    }

    public var fileExtension: String {
        switch (kind, format) {
        case (.raw, _), (.rendered, .tiff): return "tif"
        case (.rendered, .jpeg): return "jpg"
        case (.rendered, .png): return "png"
        }
    }

    // Tolerant decoding: a field that is missing or unreadable keeps its default.
    enum CodingKeys: String, CodingKey {
        case kind, format, quality, scale, separateChannels, tintSeparate, scaleBar, template, conflict
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try? c.decode(Kind.self, forKey: .kind) { kind = v }
        if let v = try? c.decode(Format.self, forKey: .format) { format = v }
        if let v = try? c.decode(Double.self, forKey: .quality) { quality = v }
        if let v = try? c.decode(Int.self, forKey: .scale), v == 1 || v == 2 { scale = v }
        if let v = try? c.decode(Bool.self, forKey: .separateChannels) { separateChannels = v }
        if let v = try? c.decode(Bool.self, forKey: .tintSeparate) { tintSeparate = v }
        if let v = try? c.decode(Bool.self, forKey: .scaleBar) { scaleBar = v }
        if let v = try? c.decode(NamingTemplate.self, forKey: .template) { template = v }
        if let v = try? c.decode(ConflictPolicy.self, forKey: .conflict) { conflict = v }
    }
}

/// A quick preset in the inspector's Export tab: exports at once with the remembered destination, name and
/// conflict policy.
public enum ExportPreset: String, CaseIterable, Sendable {
    case jpegComposite, pngChannels, rawTIFF

    public func apply(to base: ExportPreferences) -> ExportPreferences {
        var p = base
        switch self {
        case .jpegComposite:
            p.kind = .rendered
            p.format = .jpeg
            p.separateChannels = false
            p.scaleBar = true
        case .pngChannels:
            p.kind = .rendered
            p.format = .png
            p.separateChannels = true
            p.tintSeparate = false
        case .rawTIFF:
            p.kind = .raw
            p.separateChannels = false
        }
        return p
    }
}

/// Reads and writes the export settings in `UserDefaults` (injected, so tests and snapshots never touch the
/// user's defaults). The destination is shared with Settings ▸ General ▸ Default export folder.
/// `@unchecked Sendable`: `UserDefaults` is thread-safe.
public struct ExportSettingsStore: @unchecked Sendable {
    public static let preferencesKey = "export.preferences"
    public static let destinationKey = "export.destination"
    public static let recentFoldersKey = "export.recentFolders"

    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The last export's choices, or nil before the first export (⌘E is then disabled).
    public var lastPreferences: ExportPreferences? {
        guard let data = defaults.data(forKey: Self.preferencesKey) else { return nil }
        return try? JSONDecoder().decode(ExportPreferences.self, from: data)
    }

    public var preferences: ExportPreferences { lastPreferences ?? ExportPreferences() }

    public func save(_ preferences: ExportPreferences) {
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.preferencesKey) }
    }

    public var destination: ExportDestination {
        get {
            guard let data = defaults.data(forKey: Self.destinationKey),
                  let value = try? JSONDecoder().decode(ExportDestination.self, from: data) else { return .desktop }
            return value
        }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: Self.destinationKey) }
        }
    }

    public var menu: DestinationMenuModel {
        get { DestinationMenuModel(recent: defaults.stringArray(forKey: Self.recentFoldersKey) ?? []) }
        nonmutating set { defaults.set(newValue.recent, forKey: Self.recentFoldersKey) }
    }
}
