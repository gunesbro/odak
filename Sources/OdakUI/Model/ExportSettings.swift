import Foundation
import LIFRender
import OdakCore

/// Where exports go: the default folder (set in Settings ▸ Export), the folder of the .lif, or another folder.
public enum ExportDestination: Codable, Hashable, Sendable {
    case defaultFolder
    case sameFolder
    case folder(String)

    /// The folder for a file at `lifURL`; `defaultFolder` stands in when the .lif's folder is unknown.
    public func folderURL(lifURL: URL?, defaultFolder: URL) -> URL {
        switch self {
        case .defaultFolder: return defaultFolder
        case .sameFolder: return lifURL?.deletingLastPathComponent() ?? defaultFolder
        case .folder(let path): return URL(fileURLWithPath: path, isDirectory: true)
        }
    }
}

/// The 9b format of `export.destination`, read once by the migration.
enum LegacyExportDestination: Codable {
    case desktop
    case sameFolder
    case folder(String)
}

/// The Destination pop-up's content: the default folder, Same folder as the .lif, up to three recent folders
/// (newest first, no duplicates, none equal to the default folder), then Choose…. Pure (tested); the recents are
/// persisted by `ExportSettingsStore` and updated after each export, never by choosing.
public struct DestinationMenuModel: Equatable, Sendable {
    public static let recentLimit = 3

    public private(set) var recent: [String]

    public init(recent: [String] = []) {
        self.recent = []
        for path in recent.reversed() { note(path) }
    }

    /// Records a folder used for an export: it moves to the top of the recents.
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

    /// The entries in menu order; `selection` is checked. `defaultFolder` is the default folder's path: a recent
    /// or chosen folder equal to it is shown (and checked) as the default folder entry instead.
    public func items(selection: ExportDestination, defaultFolder: String) -> [Item] {
        let defaultPath = Self.normalize(defaultFolder)
        let selected = Self.canonical(selection, defaultFolder: defaultPath)
        var items: [Item] = [
            Item(destination: .defaultFolder, isChecked: selected == .defaultFolder),
            Item(destination: .sameFolder, isChecked: selected == .sameFolder),
        ]
        var folders = recent.filter { $0 != defaultPath }
        // A chosen folder that is not among the recents is still shown (and checked).
        if case .folder(let path) = selected, !folders.contains(path) {
            folders.insert(path, at: 0)
        }
        for path in folders {
            items.append(Item(destination: .folder(path), isChecked: selected == .folder(path)))
        }
        return items
    }

    /// `.folder` of the default folder's path becomes `.defaultFolder`; folder paths are normalised.
    public static func canonical(_ destination: ExportDestination, defaultFolder: String) -> ExportDestination {
        guard case .folder(let path) = destination else { return destination }
        let normalized = normalize(path)
        return normalized == normalize(defaultFolder) ? .defaultFolder : .folder(normalized)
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

    /// Lexical only, never the file system (see `FolderPath.normalize`). Symbolic links (`/var` ↔
    /// `/private/var`) are resolved once, off the main actor, by the export's pre-flight (`resolved(_:)`)
    /// before a folder is remembered.
    static func normalize(_ path: String) -> String { FolderPath.normalize(path) }

    /// `path` with symbolic links resolved, then normalised. Touches the file system: call it off the main actor.
    static func resolved(_ path: String) -> String { FolderPath.resolved(path) }
}

/// The export sheet's Channels choice: one composite, one file per channel, or the split view's panel.
public enum ExportLayout: String, Codable, CaseIterable, Sendable {
    case composite, separate
    /// "Panel (as shown)": one montage of the channel tiles and the merge, as the split view shows them.
    case panel
}

/// Every choice of the export sheet except the destination. Two copies are stored: the defaults (Settings ▸
/// Export; the sheet and the inspector presets start from them) and the last used (what ⌘E repeats).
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
    /// Series name, objective, pixel size and channel names in the file (see `ExportOptions.embedMetadata`).
    public var embedMetadata = true
    /// Channels "Panel (as shown)" (stored apart from `separateChannels`, so an older Odak reads a panel choice as
    /// Composite).
    public var panel = false
    /// The panel's tile labels.
    public var panelLabels = true

    public init() {}

    /// Composite, each separately or panel (setting it keeps `separateChannels` and `panel` consistent).
    public var layout: ExportLayout {
        get { separateChannels ? .separate : (panel ? .panel : .composite) }
        set {
            separateChannels = newValue == .separate
            panel = newValue == .panel
        }
    }

    /// A panel export (rendered only: raw TIFF ignores the panel and writes the channels' planes).
    public var exportsPanel: Bool { kind == .rendered && layout == .panel }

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
                             channels: separateChannels ? .separate : (exportsPanel ? .panel : .composite),
                             tintSeparateChannels: tintSeparate, embedMetadata: embedMetadata)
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
        case embedMetadata, panel, panelLabels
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
        if let v = try? c.decode(Bool.self, forKey: .embedMetadata) { embedMetadata = v }
        if let v = try? c.decode(Bool.self, forKey: .panel) { panel = v }
        if let v = try? c.decode(Bool.self, forKey: .panelLabels) { panelLabels = v }
    }
}

/// The batch sheet's choices besides the destination: the export choices plus how Z-stacks are exported and which
/// display settings are used. The last used are stored (⌘E in multi-select repeats them).
public struct BatchPreferences: Codable, Equatable, Sendable {
    public var preferences: ExportPreferences
    public var zMode: BatchZMode = .maxProjection
    /// Apply the focused series' settings to all (else each series' own).
    public var applyCurrent = false
    public var destination: ExportDestination = .defaultFolder

    public init(preferences: ExportPreferences = ExportPreferences(), zMode: BatchZMode = .maxProjection,
                applyCurrent: Bool = false, destination: ExportDestination = .defaultFolder) {
        self.preferences = preferences
        self.zMode = zMode
        self.applyCurrent = applyCurrent
        self.destination = destination
    }

    enum CodingKeys: String, CodingKey {
        case preferences, zMode, applyCurrent, destination
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preferences = (try? c.decode(ExportPreferences.self, forKey: .preferences)) ?? ExportPreferences()
        if let v = try? c.decode(BatchZMode.self, forKey: .zMode) { zMode = v }
        if let v = try? c.decode(Bool.self, forKey: .applyCurrent) { applyCurrent = v }
        if let v = try? c.decode(ExportDestination.self, forKey: .destination) { destination = v }
    }
}

/// A quick preset in the inspector's Export tab (InspectorExport board): the export defaults with the preset's
/// own choices on top; exports at once to the Destination shown under the presets.
public enum ExportPreset: String, CaseIterable, Sendable {
    /// JPEG · 1× · scale bar.
    case jpeg1x
    /// PNG · 2× · scale bar.
    case png2x
    /// Raw TIFF of every visible channel in one file.
    case rawTIFF

    public func apply(to base: ExportPreferences) -> ExportPreferences {
        var p = base
        switch self {
        case .jpeg1x:
            p.kind = .rendered
            p.format = .jpeg
            p.scale = 1
            p.separateChannels = false
            p.scaleBar = true
        case .png2x:
            p.kind = .rendered
            p.format = .png
            p.scale = 2
            p.separateChannels = false
            p.scaleBar = true
        case .rawTIFF:
            p.kind = .raw
            p.separateChannels = false
        }
        return p
    }
}

/// Reads and writes the export settings in `UserDefaults` (injected, so tests and snapshots never touch the
/// user's defaults). Keys:
/// - `export.defaults`: Settings ▸ Export (the sheet and the presets start from these);
/// - `export.lastUsed`: the last export's choices (⌘E repeats them);
/// - `export.defaultFolder`: set only in Settings; unset means `~/Pictures/Odak Exports`, created on first use;
/// - `export.lastDestination`: the Destination last used in the sheet or the inspector;
/// - `export.recentFolders`: at most 3 folders, updated after each export.
/// UserDefaults only, no file system: safe on the main actor.
/// `@unchecked Sendable`: `UserDefaults` is thread-safe.
public struct ExportSettingsStore: @unchecked Sendable {
    /// The app's store on `UserDefaults.standard`, shared by the windows and Settings (its init, and so the
    /// legacy migration, runs once per launch).
    public static let shared = ExportSettingsStore()

    public static let defaultsKey = "export.defaults"
    public static let lastUsedKey = "export.lastUsed"
    public static let defaultFolderKey = "export.defaultFolder"
    public static let lastDestinationKey = "export.lastDestination"
    public static let recentFoldersKey = "export.recentFolders"
    public static let lastBatchKey = "export.lastBatch"
    /// 9b keys, migrated once by `migrateLegacyKeys()` and then removed.
    public static let legacyPreferencesKey = "export.preferences"
    public static let legacyDestinationKey = "export.destination"
    /// The default folder's name when none is set (owner board: "Odak Exports").
    public static let fallbackFolderName = "Odak Exports"

    public let defaults: UserDefaults
    /// The default folder while none is set in Settings. Tests inject a temporary folder.
    public let fallbackFolder: URL

    public init(defaults: UserDefaults = .standard, fallbackFolder: URL? = nil) {
        self.defaults = defaults
        self.fallbackFolder = fallbackFolder ?? Self.picturesFallback
        migrateLegacyKeys()
    }

    static var picturesFallback: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        return pictures.appendingPathComponent(fallbackFolderName, isDirectory: true)
    }

    // MARK: Choices

    /// Settings ▸ Export. The sheet opens with these and the inspector presets build on them.
    public var defaultPreferences: ExportPreferences {
        get { decode(Self.defaultsKey) ?? ExportPreferences() }
        nonmutating set { encode(newValue, Self.defaultsKey) }
    }

    /// The last export's choices, or nil before the first export (⌘E then opens the sheet).
    public var lastPreferences: ExportPreferences? { decode(Self.lastUsedKey) }

    public func saveLastUsed(_ preferences: ExportPreferences) {
        encode(preferences, Self.lastUsedKey)
    }

    /// The last batch export's choices (`export.lastBatch`), or nil before the first one.
    public var lastBatch: BatchPreferences? {
        get { decode(Self.lastBatchKey) }
        nonmutating set {
            if let newValue { encode(newValue, Self.lastBatchKey) } else { defaults.removeObject(forKey: Self.lastBatchKey) }
        }
    }

    // MARK: Folders

    /// The folder set in Settings ▸ Export, or nil for the fallback (`~/Pictures/Odak Exports`).
    public var defaultFolderPath: String? {
        get { defaults.string(forKey: Self.defaultFolderKey).flatMap { $0.isEmpty ? nil : $0 } }
        nonmutating set {
            if let newValue, !newValue.isEmpty {
                defaults.set(DestinationMenuModel.normalize(newValue), forKey: Self.defaultFolderKey)
            } else {
                defaults.removeObject(forKey: Self.defaultFolderKey)
            }
        }
    }

    /// Where `.defaultFolder` exports go.
    public var defaultFolder: URL {
        defaultFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? fallbackFolder
    }

    /// True when `.defaultFolder` means the fallback, which the export creates if it is missing. A folder set in
    /// Settings is never re-created (it was moved or deleted).
    public var defaultFolderIsFallback: Bool { defaultFolderPath == nil }

    /// The Destination the sheet and the inspector show (the last one used); the default folder at first.
    public var lastDestination: ExportDestination {
        get { decode(Self.lastDestinationKey) ?? .defaultFolder }
        nonmutating set { encode(newValue, Self.lastDestinationKey) }
    }

    public func folderURL(_ destination: ExportDestination, lifURL: URL?) -> URL {
        destination.folderURL(lifURL: lifURL, defaultFolder: defaultFolder)
    }

    public var menu: DestinationMenuModel {
        get { DestinationMenuModel(recent: defaults.stringArray(forKey: Self.recentFoldersKey) ?? []) }
        nonmutating set { defaults.set(newValue.recent, forKey: Self.recentFoldersKey) }
    }

    /// Records the folder an export wrote to (paths resolved by the export's pre-flight) among the recents, as
    /// every export does (the sheet, the inspector and MCP `export_image`). The default folder takes no recent
    /// slot: returns false for it and leaves the recents alone.
    @discardableResult
    public func noteExportFolder(_ paths: ResolvedFolders) -> Bool {
        guard paths.folder != paths.defaultFolder else { return false }
        var menu = self.menu
        menu.note(paths.folder)
        self.menu = menu
        return true
    }

    /// The pop-up's entries for `selection`.
    public func menuItems(selection: ExportDestination) -> [DestinationMenuModel.Item] {
        menu.items(selection: selection, defaultFolder: defaultFolder.path)
    }

    // MARK: Migration

    /// 9b stored the last choices in `export.preferences` and one destination, shared by the sheet and
    /// Settings ▸ General, in `export.destination`. Once: the choices become the last used; a chosen folder
    /// seeds the default folder (unless one is set) and becomes the last destination as `.defaultFolder`;
    /// Same folder stays the last destination; the Desktop is dropped. The old keys are then removed.
    public func migrateLegacyKeys() {
        if let data = defaults.data(forKey: Self.legacyPreferencesKey) {
            if defaults.object(forKey: Self.lastUsedKey) == nil { defaults.set(data, forKey: Self.lastUsedKey) }
            defaults.removeObject(forKey: Self.legacyPreferencesKey)
        }
        if let data = defaults.data(forKey: Self.legacyDestinationKey) {
            let hasLast = defaults.object(forKey: Self.lastDestinationKey) != nil
            switch try? JSONDecoder().decode(LegacyExportDestination.self, from: data) {
            case .folder(let path)?:
                if defaultFolderPath == nil { defaultFolderPath = path }
                if !hasLast {
                    lastDestination = DestinationMenuModel.canonical(.folder(path), defaultFolder: defaultFolder.path)
                }
            case .sameFolder?:
                if !hasLast { lastDestination = .sameFolder }
            case .desktop?, nil:
                break
            }
            defaults.removeObject(forKey: Self.legacyDestinationKey)
        }
    }

    // MARK: Coding

    private func decode<T: Decodable>(_ key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func encode<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}

/// MCP `export_image` names files into a folder with the Settings ▸ Export template and records the folder among
/// the recents, as the sheet does.
extension ExportSettingsStore: ExportSettingsProviding {
    public var exportNamingTemplate: NamingTemplate { defaultPreferences.template }
}
