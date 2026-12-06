import Foundation
import LIFKit
import LIFRender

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
/// channel count does not match the file is ignored. `autoApplied` is reserved (Task 14).
/// The .lif itself is never written.
enum Sidecar {
    static let currentVersion = 1

    /// Decoded sidecar contents.
    struct Contents: Equatable {
        var series: [Int: [ChannelSettings]]
        var autoApplied: [Int]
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
        var result: [Int: [ChannelSettings]] = [:]
        for (key, dtos) in file.series ?? [:] {
            guard let index = Int(key), index >= 0 else { continue }
            let info = series.indices.contains(index) ? series[index] : nil
            if let info, info.channels.count != dtos.count { continue }
            result[index] = dtos.enumerated().map { c, dto in
                let channel = info?.channels[c]
                let fallback = channel.map(OpenDocument.defaultSettings(for:))
                    ?? ChannelSettings(lut: .grey, max: 255)
                return OpenDocument.normalized(dto.settings(fallback: fallback), bitDepth: channel?.bitDepth ?? 16)
            }
        }
        return Contents(series: result, autoApplied: file.autoApplied ?? [])
    }

    static func encode(_ settings: [Int: [ChannelSettings]], autoApplied: [Int] = []) throws -> Data {
        var series: [String: [ChannelSettingsDTO]] = [:]
        for (index, channels) in settings { series[String(index)] = channels.map(ChannelSettingsDTO.init) }
        let file = FileDTO(version: currentVersion, series: series, autoApplied: autoApplied.sorted())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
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

    private struct FileDTO: Codable {
        var version: Int?
        var series: [String: [ChannelSettingsDTO]]?
        var autoApplied: [Int]?
    }

    /// Every field optional so partial or hand-edited files decode.
    private struct ChannelSettingsDTO: Codable {
        var visible: Bool?
        var lut: String?
        var customColor: [Float]?
        var min: Int?
        var max: Int?
        var gamma: Float?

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

    private func runPending() {
        let job = pending
        pending = nil
        job?()
    }
}
