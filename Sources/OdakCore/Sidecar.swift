import Foundation
import LIFKit
import LIFRender
import LIFMCP

/// Per-file display settings stored next to the .lif as `<name>.lif.odak.json`.
///
/// Schema (version 1):
/// ```json
/// { "version": 1,
///   "series": { "<series index>": [ { "visible": true, "lut": "green", "customColor": [r, g, b],
///                                     "min": 0, "max": 255, "gamma": 1.0 } ] },
///   "autoApplied": [<series index>] }
/// ```
/// Decoding is tolerant: every channel field is optional and falls back to that channel's default
/// (LUT from the file's XML, `max = 2^bits - 1`); an unknown LUT name falls back too; a series whose
/// channel count does not match the file is ignored; a malformed top-level key, series entry or channel
/// entry is ignored on its own. A file with `version` > 1 is not interpreted (`unsupportedVersion` is set,
/// and the document then neither applies nor overwrites it). `autoApplied` lists the series whose
/// auto-contrast on open was applied (so it is applied once); files without it (earlier versions) decode
/// as empty.
///
/// Odak 1.1 adds two optional keys and keeps `version` 1, so Odak 1.0 still reads the file (it ignores keys it
/// does not know): `"analysis": { "<series index>": <SeriesAnalysis> }` (puncta analysis: cells as bounding box
/// + run-length mask, spots, parameters, slice, edits) and `"conditions": { "<series index>": "<label>" }`
/// (condition labels set by the user). A malformed analysis entry, one of a newer format or one whose image size
/// does not match its series is ignored on its own. Top-level keys this build does not know are kept and written
/// back unchanged. (Odak 1.0 drops `analysis` and `conditions` when it rewrites the file: its settings change.)
/// Files without an analysis are pretty-printed as before; with one they are written compactly.
/// The .lif itself is never written.
enum Sidecar {
    static let currentVersion = 1

    /// Decoded sidecar contents.
    struct Contents: Equatable, Sendable {
        var series: [Int: [ChannelSettings]]
        var autoApplied: [Int]
        /// Set when the file declares a newer schema than this build understands.
        var unsupportedVersion: Int? = nil
        var analyses: [Int: SeriesAnalysis] = [:]
        var conditions: [Int: String] = [:]
        /// Top-level keys this build does not know, kept to be written back.
        var extra: [String: JSONValue] = [:]
    }

    static func url(for lif: URL) -> URL {
        lif.appendingPathExtension("odak.json")
    }

    /// Settings per series index, or nil when there is no (readable) sidecar.
    /// Missing fields fall back to the defaults of `series` (or grey / 8-bit when `series` is empty).
    static func load(for lif: URL, series: [LIFSeries] = []) -> [Int: [ChannelSettings]]? {
        loadContents(for: lif, series: series)?.series
    }

    static func loadContents(for lif: URL, series: [LIFSeries] = []) -> Contents? {
        guard let data = try? Data(contentsOf: url(for: lif)) else { return nil }
        return decode(data, series: series)
    }

    static func decode(_ data: Data, series: [LIFSeries] = []) -> Contents? {
        guard let file = try? JSONDecoder().decode(FileDTO.self, from: data) else { return nil }
        if let version = file.version, version > currentVersion {
            return Contents(series: [:], autoApplied: [], unsupportedVersion: version)
        }
        var result: [Int: [ChannelSettings]] = [:]
        for (key, entry) in file.series ?? [:] {
            guard let index = Int(key), index >= 0, let lossy = entry.value else { continue }
            let dtos = lossy.map { $0.value ?? ChannelSettingsDTO() }
            let info = series.indices.contains(index) ? series[index] : nil
            if let info, info.channels.count != dtos.count { continue }
            result[index] = dtos.enumerated().map { c, dto in
                let channel = info?.channels[c]
                let fallback = channel.map(OpenDocument.defaultSettings(for:))
                    ?? ChannelSettings(lut: .grey, max: 255)
                return OpenDocument.normalized(dto.settings(fallback: fallback), bitDepth: channel?.bitDepth ?? 16)
            }
        }
        var analyses: [Int: SeriesAnalysis] = [:]
        for (key, entry) in file.analysis ?? [:] {
            guard let index = Int(key), index >= 0, var analysis = entry.value else { continue }
            if !series.isEmpty {
                guard series.indices.contains(index), series[index].width == analysis.width,
                      series[index].height == analysis.height else { continue }
            }
            analysis.series = index
            analyses[index] = analysis
        }
        var conditions: [Int: String] = [:]
        for (key, entry) in file.conditions ?? [:] {
            guard let index = Int(key), index >= 0, let label = entry.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty else { continue }
            conditions[index] = label
        }
        return Contents(series: result, autoApplied: file.autoApplied ?? [], analyses: analyses,
                        conditions: conditions, extra: file.extra)
    }

    static func encode(_ settings: [Int: [ChannelSettings]], autoApplied: [Int] = [],
                       analyses: [Int: SeriesAnalysis] = [:], conditions: [Int: String] = [:],
                       extra: [String: JSONValue] = [:]) throws -> Data {
        var series: [String: [ChannelSettingsDTO]] = [:]
        for (index, channels) in settings { series[String(index)] = channels.map(ChannelSettingsDTO.init) }
        var file = FileDTO(version: currentVersion, series: series, autoApplied: autoApplied.sorted())
        if !analyses.isEmpty {
            file.analysis = Dictionary(uniqueKeysWithValues: analyses.map { (String($0.key), Lossy($0.value)) })
        }
        if !conditions.isEmpty {
            file.conditions = Dictionary(uniqueKeysWithValues: conditions.map { (String($0.key), Lossy($0.value)) })
        }
        file.extra = extra
        let encoder = JSONEncoder()
        encoder.outputFormatting = analyses.isEmpty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(file)
    }

    /// Writes the sidecar atomically (temporary file + rename). Throws if the directory is not writable.
    static func save(_ settings: [Int: [ChannelSettings]], autoApplied: [Int] = [], for lif: URL) throws {
        try write(try encode(settings, autoApplied: autoApplied), for: lif)
    }

    static func write(_ data: Data, for lif: URL) throws {
        try data.write(to: url(for: lif), options: .atomic)
    }

    // MARK: - DTOs

    /// Decodes a value, or nil when it is malformed, instead of failing the enclosing container.
    private struct Lossy<T: Codable>: Codable {
        var value: T?

        init(_ value: T?) {
            self.value = value
        }

        init(from decoder: Decoder) throws {
            value = try? decoder.singleValueContainer().decode(T.self)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(value)
        }
    }

    private struct FileDTO: Codable {
        var version: Int?
        var series: [String: Lossy<[Lossy<ChannelSettingsDTO>]>]?
        var autoApplied: [Int]?
        var analysis: [String: Lossy<SeriesAnalysis>]?
        var conditions: [String: Lossy<String>]?
        /// Unknown top-level keys (kept and written back).
        var extra: [String: JSONValue] = [:]

        enum CodingKeys: String, CodingKey, CaseIterable { case version, series, autoApplied, analysis, conditions }

        /// Any key, for the unknown ones.
        struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(version: Int, series: [String: [ChannelSettingsDTO]], autoApplied: [Int]) {
            self.version = version
            self.series = series.mapValues { Lossy($0.map { Lossy($0) }) }
            self.autoApplied = autoApplied
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try? c.decodeIfPresent(Int.self, forKey: .version)
            series = try? c.decodeIfPresent([String: Lossy<[Lossy<ChannelSettingsDTO>]>].self, forKey: .series)
            autoApplied = try? c.decodeIfPresent([Int].self, forKey: .autoApplied)
            analysis = try? c.decodeIfPresent([String: Lossy<SeriesAnalysis>].self, forKey: .analysis)
            conditions = try? c.decodeIfPresent([String: Lossy<String>].self, forKey: .conditions)
            let known = Set(CodingKeys.allCases.map(\.rawValue))
            if let all = try? decoder.container(keyedBy: AnyKey.self) {
                for key in all.allKeys where !known.contains(key.stringValue) {
                    if let value = try? all.decode(JSONValue.self, forKey: key) { extra[key.stringValue] = value }
                }
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: AnyKey.self)
            for (key, value) in extra where CodingKeys(rawValue: key) == nil {
                try c.encode(value, forKey: AnyKey(stringValue: key))
            }
            func key(_ k: CodingKeys) -> AnyKey { AnyKey(stringValue: k.rawValue) }
            try c.encodeIfPresent(version, forKey: key(.version))
            try c.encodeIfPresent(series, forKey: key(.series))
            try c.encodeIfPresent(autoApplied, forKey: key(.autoApplied))
            try c.encodeIfPresent(analysis, forKey: key(.analysis))
            try c.encodeIfPresent(conditions, forKey: key(.conditions))
        }
    }

    /// Every field optional so partial or hand-edited files decode.
    private struct ChannelSettingsDTO: Codable {
        var visible: Bool?
        var lut: String?
        var customColor: [Float]?
        var min: Int?
        var max: Int?
        var gamma: Float?

        init() {}

        init(_ s: ChannelSettings) {
            visible = s.visible
            lut = s.lut.rawValue
            customColor = s.customColor.map { [$0.x, $0.y, $0.z] }
            min = s.min
            max = s.max
            gamma = s.gamma
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            visible = try? c.decodeIfPresent(Bool.self, forKey: .visible)
            lut = try? c.decodeIfPresent(String.self, forKey: .lut)
            customColor = try? c.decodeIfPresent([Float].self, forKey: .customColor)
            min = try? c.decodeIfPresent(Int.self, forKey: .min)
            max = try? c.decodeIfPresent(Int.self, forKey: .max)
            gamma = try? c.decodeIfPresent(Float.self, forKey: .gamma)
        }

        func settings(fallback: ChannelSettings) -> ChannelSettings {
            var s = fallback
            if let visible { s.visible = visible }
            if let lut, let preset = LUTPreset(rawValue: lut.lowercased()) { s.lut = preset }
            if let rgb = customColor, rgb.count == 3, rgb.allSatisfy({ $0.isFinite }) {
                s.customColor = SIMD3(rgb[0], rgb[1], rgb[2])
            }
            if let min { s.min = min }
            if let max { s.max = max }
            if let gamma { s.gamma = gamma }
            return s
        }
    }
}

/// Debounced background writer for one document's sidecar.
///
/// `@unchecked Sendable`: all mutable state (`generation`, `pending`) is only read or written on the
/// private serial `queue`.
final class SidecarWriter: @unchecked Sendable {
    typealias Completion = @Sendable (_ error: String?) -> Void

    private let queue = DispatchQueue(label: "odak.sidecar", qos: .utility)
    private let delay: TimeInterval
    private var generation = 0
    private var pending: (() -> Void)?

    init(delay: TimeInterval = 0.5) {
        self.delay = delay
    }

    /// (Re)starts the debounce timer; only the last scheduled write within `delay` runs.
    func schedule(_ data: Data, for lif: URL, completion: @escaping Completion) {
        queue.async {
            self.generation += 1
            let mine = self.generation
            self.pending = {
                do {
                    try Sidecar.write(data, for: lif)
                    completion(nil)
                } catch {
                    completion(String(describing: error))
                }
            }
            self.queue.asyncAfter(deadline: .now() + self.delay) {
                if self.generation == mine { self.runPending() }
            }
        }
    }

    /// Runs a pending write now (if any) and returns when it has finished.
    func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.runPending()
                continuation.resume()
            }
        }
    }

    /// Runs a pending write now (if any) on the calling thread's behalf and returns when it has finished.
    /// Blocks the caller: only for application termination.
    func flushNow() {
        queue.sync { runPending() }
    }

    private func runPending() {
        let job = pending
        pending = nil
        job?()
    }
}
