import Foundation
import LIFKit
import LIFMCP
import LIFAnalysis

/// An experiment preset: the parameters (and optionally the channel roles) used for images acquired with the same
/// settings. `rThresh` depends on the acquisition, so it is kept per preset; `rThreshConfirmed` records that the
/// user confirmed it once with the ratio helper (owner decision 2: a new preset starts unconfirmed at the macro's
/// default 2, and its first analysis opens the helper).
public struct AnalysisPreset: Sendable, Codable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    /// Fixed roles, or empty (`ChannelRoles.isEmpty`) to guess them per series from names and colours.
    public var roles: ChannelRoles
    public var puncta: PunctaParameters
    public var segmentation: SegmentationParameters
    public var rThreshConfirmed: Bool

    public init(name: String, roles: ChannelRoles = ChannelRoles(), puncta: PunctaParameters = PunctaParameters(),
                segmentation: SegmentationParameters = SegmentationParameters(), rThreshConfirmed: Bool = false) {
        self.name = name
        self.roles = roles
        self.puncta = puncta
        self.segmentation = segmentation
        self.rThreshConfirmed = rThreshConfirmed
    }

    public static let defaultName = "Tandem LC3 (SP8 40x)"

    /// The built-in preset: the auto-QC counter macro's defaults (spotSize 0.1 µm, peakNstd 2, redMinimumSD 1,
    /// rThresh 2.0, not yet confirmed), CellProfiler defaults for cells, roles guessed per series.
    public static let tandemLC3 = AnalysisPreset(name: defaultName)

    /// The roles for a series with `channels`: the preset's own when it fixes any, else a guess from names and
    /// colours.
    public func resolvedRoles(for channels: [LIFChannel]) -> ChannelRoles {
        roles.isEmpty ? ChannelRoles.guess(from: channels) : roles
    }

    /// Lossy decoding: a missing or empty name refuses the entry (it is dropped from the list); anything else
    /// missing or malformed takes the default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: c, debugDescription: "empty preset name")
        }
        self.name = name
        roles = (try? c.decodeIfPresent(ChannelRoles.self, forKey: .roles)) ?? ChannelRoles()
        puncta = (try? c.decodeIfPresent(PunctaParameters.self, forKey: .puncta)) ?? PunctaParameters()
        segmentation = (try? c.decodeIfPresent(SegmentationParameters.self, forKey: .segmentation))
            ?? SegmentationParameters()
        rThreshConfirmed = (try? c.decodeIfPresent(Bool.self, forKey: .rThreshConfirmed)) ?? false
    }

    private enum CodingKeys: String, CodingKey { case name, roles, puncta, segmentation, rThreshConfirmed }
}

/// The experiment presets, stored in `<Application Support>/Odak/presets.json`:
/// `{ "version": 1, "presets": [ { "name": …, "roles": {…}, "puncta": {…}, "segmentation": {…},
/// "rThreshConfirmed": false } ] }`. Decoding is lossy (malformed fields take their defaults); an entry this build
/// can't read (no name, newer shape) is not listed but kept verbatim and written back. A file that can't be read
/// at all (not JSON, a newer `version`) is never overwritten: before the first write it is moved aside to
/// `presets.json.bak-<timestamp>` and `warning` says so. The built-in "Tandem LC3 (SP8 40x)" is always listed
/// first; it can be changed but not removed (removing it restores the defaults). Writes are atomic and run on a
/// background queue in the order they were made; `flush()` waits for them. Thread-safe.
public final class AnalysisPresetStore: @unchecked Sendable {
    /// The app's store (Application Support). Nothing is written until a preset is saved.
    public static let shared = AnalysisPresetStore(directory: AnalysisPresetStore.defaultDirectory)

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Odak", isDirectory: true)
    }

    public let fileURL: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "odak.presets", qos: .utility)
    private var loaded: Loaded?
    /// The last write failure (nil after a successful write).
    private var _lastError: String?
    private var _warning: String?

    /// What the file held when it was read.
    private struct Loaded {
        var presets: [AnalysisPreset]
        /// Entries this build can't read, written back as they were.
        var raw: [JSONValue]
        /// The file exists but can't be read at all: move it aside before writing.
        var unreadable: Bool
    }

    /// A store whose file is `directory/presets.json` (tests pass a temporary folder).
    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("presets.json")
    }

    /// Every preset, the built-in one first.
    public var presets: [AnalysisPreset] {
        lock.lock(); defer { lock.unlock() }
        return current().presets
    }

    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastError
    }

    /// A non-fatal problem to show once (an unreadable presets file was moved aside), or nil.
    public var warning: String? {
        lock.lock(); defer { lock.unlock() }
        return _warning
    }

    /// The preset with this name (exact), or nil.
    public func preset(named name: String) -> AnalysisPreset? {
        presets.first { $0.name == name }
    }

    /// The built-in preset as currently saved.
    public var defaultPreset: AnalysisPreset { preset(named: AnalysisPreset.defaultName) ?? .tandemLC3 }

    /// Adds `preset`, or replaces the one with the same name (keeping its position), and saves.
    public func save(_ preset: AnalysisPreset) {
        mutate { list in
            if let i = list.firstIndex(where: { $0.name == preset.name }) {
                list[i] = preset
            } else {
                list.append(preset)
            }
        }
    }

    /// Removes the preset with this name; the built-in one is reset to its defaults instead.
    public func remove(named name: String) {
        mutate { list in
            if name == AnalysisPreset.defaultName {
                if let i = list.firstIndex(where: { $0.name == name }) { list[i] = .tandemLC3 }
            } else {
                list.removeAll { $0.name == name }
            }
        }
    }

    /// Records the user's confirmation of `rThresh` for the preset (first-use guidance, owner decision 2).
    public func confirmRThreshold(_ rThresh: Double, forPreset name: String) {
        mutate { list in
            guard let i = list.firstIndex(where: { $0.name == name }) else { return }
            list[i].puncta.rThresh = rThresh
            list[i].rThreshConfirmed = true
        }
    }

    /// Waits for pending writes.
    public func flush() {
        queue.sync {}
    }

    // MARK: File

    private func current() -> Loaded {
        if let loaded { return loaded }
        var state = Self.read(fileURL)
        state.presets = Self.normalized(state.presets)
        loaded = state
        return state
    }

    private func mutate(_ body: (inout [AnalysisPreset]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var state = current()
        body(&state.presets)
        state.presets = Self.normalized(state.presets)
        let moveAside = state.unreadable
        state.unreadable = false
        loaded = state
        guard let data = try? Self.encode(state.presets, raw: state.raw) else { return }
        let url = fileURL
        // Enqueued under the lock, so writes land in the order the changes were made.
        queue.async { [weak self] in
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if moveAside, fm.fileExists(atPath: url.path) {
                    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                    let backup = url.deletingLastPathComponent().appendingPathComponent("presets.json.bak-\(stamp)")
                    try fm.moveItem(at: url, to: backup)
                    self?.setWarning("The presets file couldn't be read, so it was kept as \(backup.lastPathComponent) "
                        + "and a new one was started.")
                }
                try data.write(to: url, options: .atomic)
                self?.setError(nil)
            } catch {
                self?.setError(String(describing: error))
            }
        }
    }

    private func setError(_ message: String?) {
        lock.lock(); _lastError = message; lock.unlock()
    }

    private func setWarning(_ message: String) {
        lock.lock(); _warning = message; lock.unlock()
    }

    /// The built-in preset first (added when missing), names unique (first wins).
    static func normalized(_ list: [AnalysisPreset]) -> [AnalysisPreset] {
        var seen = Set<String>()
        var unique: [AnalysisPreset] = []
        for preset in list where seen.insert(preset.name).inserted { unique.append(preset) }
        let builtIn = unique.first { $0.name == AnalysisPreset.defaultName } ?? .tandemLC3
        return [builtIn] + unique.filter { $0.name != AnalysisPreset.defaultName }
    }

    private static func read(_ url: URL) -> Loaded {
        guard let data = try? Data(contentsOf: url) else { return Loaded(presets: [], raw: [], unreadable: false) }
        return decode(data)
    }

    private static func decode(_ data: Data) -> Loaded {
        let unreadable = Loaded(presets: [], raw: [], unreadable: true)
        guard let file = try? JSONDecoder().decode(JSONValue.self, from: data), let object = file.objectValue else {
            return unreadable
        }
        if let version = object["version"], version.intValue.map({ $0 > 1 }) ?? true { return unreadable }
        var entries: [JSONValue] = []
        if let list = object["presets"] {
            guard let array = list.arrayValue else { return unreadable }
            entries = array
        }
        var presets: [AnalysisPreset] = []
        var raw: [JSONValue] = []
        let decoder = JSONDecoder()
        for entry in entries {
            if let encoded = try? JSONEncoder().encode(entry),
               let preset = try? decoder.decode(AnalysisPreset.self, from: encoded) {
                presets.append(preset)
            } else {
                raw.append(entry)
            }
        }
        return Loaded(presets: presets, raw: raw, unreadable: false)
    }

    static func encode(_ list: [AnalysisPreset], raw: [JSONValue] = []) throws -> Data {
        let entries = try list.map { try JSONValue(encoding: $0) } + raw
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(JSONValue.object(["version": .int(1), "presets": .array(entries)]))
    }
}
