import Foundation
import LIFKit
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
/// "rThreshConfirmed": false } ] }`. Decoding is lossy (a malformed entry is skipped, malformed fields take their
/// defaults). The built-in "Tandem LC3 (SP8 40x)" is always listed first; it can be changed but not removed
/// (removing it restores the defaults). Writes are atomic and run on a background queue; `flush()` waits for them.
/// Thread-safe.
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
    private var loaded: [AnalysisPreset]?
    /// The last write failure (nil after a successful write).
    private var _lastError: String?

    /// A store whose file is `directory/presets.json` (tests pass a temporary folder).
    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("presets.json")
    }

    /// Every preset, the built-in one first.
    public var presets: [AnalysisPreset] {
        lock.lock(); defer { lock.unlock() }
        return current()
    }

    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastError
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

    private func current() -> [AnalysisPreset] {
        if let loaded { return loaded }
        let list = Self.normalized(Self.read(fileURL))
        loaded = list
        return list
    }

    private func mutate(_ body: (inout [AnalysisPreset]) -> Void) {
        lock.lock()
        var list = current()
        body(&list)
        list = Self.normalized(list)
        loaded = list
        let data = try? Self.encode(list)
        lock.unlock()
        guard let data else { return }
        let url = fileURL
        queue.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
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

    /// The built-in preset first (added when missing), names unique (first wins).
    static func normalized(_ list: [AnalysisPreset]) -> [AnalysisPreset] {
        var seen = Set<String>()
        var unique: [AnalysisPreset] = []
        for preset in list where seen.insert(preset.name).inserted { unique.append(preset) }
        let builtIn = unique.first { $0.name == AnalysisPreset.defaultName } ?? .tandemLC3
        return [builtIn] + unique.filter { $0.name != AnalysisPreset.defaultName }
    }

    static func read(_ url: URL) -> [AnalysisPreset] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    static func decode(_ data: Data) -> [AnalysisPreset] {
        guard let file = try? JSONDecoder().decode(FileDTO.self, from: data) else { return [] }
        if let version = file.version, version > 1 { return [] }
        return (file.presets ?? []).compactMap(\.value)
    }

    static func encode(_ list: [AnalysisPreset]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(FileDTO(version: 1, presets: list.map { LossyPreset(value: $0) }))
    }

    private struct FileDTO: Codable {
        var version: Int?
        var presets: [LossyPreset]?

        init(version: Int, presets: [LossyPreset]) {
            self.version = version
            self.presets = presets
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try? c.decodeIfPresent(Int.self, forKey: .version)
            presets = try? c.decodeIfPresent([LossyPreset].self, forKey: .presets)
        }

        private enum CodingKeys: String, CodingKey { case version, presets }
    }

    private struct LossyPreset: Codable {
        var value: AnalysisPreset?

        init(value: AnalysisPreset?) {
            self.value = value
        }

        init(from decoder: Decoder) throws {
            value = try? decoder.singleValueContainer().decode(AnalysisPreset.self)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(value)
        }
    }
}
