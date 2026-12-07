import Foundation
import LIFKit

/// The Info tab's content: grouped metadata rows (Image, Objective, Acquisition, File) and the same data as
/// JSON for "Copy All as JSON". Every value comes from the file; a missing value shows "—" (JSON: null) and is
/// never guessed. Pure (tested).
public enum InfoModel {
    public static let missing = "—"

    public struct Row: Equatable, Sendable, Identifiable {
        public let label: String
        public let value: String
        /// Numbers and units are set in a monospaced face.
        public let monospaced: Bool
        public var id: String { label }
        public var isMissing: Bool { value == InfoModel.missing }
    }

    public struct Group: Equatable, Sendable, Identifiable {
        public let title: String
        public let rows: [Row]
        public var id: String { title }

        /// "Label: value" lines for "Copy section".
        public var text: String { rows.map { "\($0.label): \($0.value)" }.joined(separator: "\n") }
    }

    /// What the tab needs beyond the series.
    public struct FileFacts: Equatable, Sendable {
        public var fileName: String
        public var bytes: Int64?
        public var seriesIndex: Int
        public var seriesCount: Int

        public init(fileName: String, bytes: Int64?, seriesIndex: Int, seriesCount: Int) {
            self.fileName = fileName
            self.bytes = bytes
            self.seriesIndex = seriesIndex
            self.seriesCount = seriesCount
        }
    }

    public static func groups(_ s: LIFSeries, file: FileFacts, l10n: L10n) -> [Group] {
        let locale = l10n.locale
        let m = s.metadata
        func num(_ v: Double?, _ digits: Int) -> String? {
            guard let v, v.isFinite else { return nil }
            return v.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(locale))
        }
        func row(_ label: String, _ value: String?, mono: Bool = false) -> Row {
            let v = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Row(label: label, value: (v?.isEmpty ?? true) ? missing : v!, monospaced: mono)
        }
        let px = validPositive(s.pixelSizeMicrons.x)
        let py = validPositive(s.pixelSizeMicrons.y)
        let zStep = s.depth > 1 ? s.zStepMicrons.map(abs).flatMap(validPositive) : nil
        var fov: String?
        if let px, let py {
            var parts = [num(Double(s.width) * px, 1)!, num(Double(s.height) * py, 1)!]
            if let zStep { parts.append(num(Double(s.depth - 1) * zStep, 1)!) }
            fov = parts.joined(separator: " × ") + " µm"
        }
        let channels = s.channels.count
        let image = Group(title: l10n["Image"], rows: [
            row(l10n["Dimensions"], "\(s.width) × \(s.height) px", mono: true),
            row(l10n["Z slices"], String(s.depth), mono: true),
            row(l10n["Channels"], String(channels), mono: true),
            row(l10n["Bit depth"], l10n.format("%lld-bit", ViewerFormat.bitDepth(s)), mono: true),
            row(l10n["Pixel size"], px.map { ViewerFormat.microns($0, digits: 3, locale: locale) }, mono: true),
            row(l10n["Z step"], zStep.map { ViewerFormat.microns($0, digits: 2, locale: locale) }, mono: true),
            row(l10n["Field of view"], fov, mono: true),
        ])
        let objective = Group(title: l10n["Objective"], rows: [
            row(l10n["Name"], m.objective),
            row(l10n["Magnification"], m.magnification.flatMap { num($0, $0.rounded() == $0 ? 0 : 1) }.map { $0 + "×" },
                mono: true),
            row(l10n["Numerical aperture"], num(m.numericalAperture, 2), mono: true),
            row(l10n["Immersion"], immersion(m).map { immersionLabel($0, l10n: l10n) }),
            row(l10n["Zoom"], num(m.zoom, 2), mono: true),
        ])
        let acquisition = Group(title: l10n["Acquisition"], rows: [
            row(l10n["System"], m.systemType),
            row(l10n["Stand"], m.microscopeModel),
            row(l10n["Lasers"], m.lasers.isEmpty ? nil : m.lasers.joined(separator: " · ")),
            row(l10n["Pinhole"], num(m.pinholeAiry, 2).map { $0 + " AU" }, mono: true),
            row(l10n["Date"], m.acquisitionDate.map {
                $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
            }),
        ])
        let fileGroup = Group(title: l10n["File"], rows: [
            row(l10n["File name"], file.fileName),
            row(l10n["Size"], file.bytes.map { ViewerFormat.fileSize($0, locale: locale) }, mono: true),
            row(l10n["Series"], l10n.format("%lld · this is %lld of %lld", file.seriesCount, file.seriesIndex + 1,
                                            file.seriesCount)),
            row(l10n["Format"], "Leica LAS X (.lif)"),
        ])
        return [image, objective, acquisition, fileGroup]
    }

    /// The immersion medium: the file's explicit `Immersion` attribute when present (known media are
    /// normalised, anything else is shown as written), else what the objective's name states ("… OIL").
    /// Never assumed from the NA.
    static func immersion(_ metadata: LIFMetadata) -> String? {
        if let explicit = metadata.immersion?.trimmingCharacters(in: .whitespaces), !explicit.isEmpty {
            return medium(fromWords: [explicit.uppercased()]) ?? explicit
        }
        return immersion(objectiveName: metadata.objective)
    }

    /// The medium named in an objective name, or nil.
    static func immersion(objectiveName: String?) -> String? {
        guard let name = objectiveName?.uppercased() else { return nil }
        return medium(fromWords: Set(name.split(whereSeparator: { !$0.isLetter }).map(String.init)))
    }

    private static func medium(fromWords words: Set<String>) -> String? {
        if words.contains("OIL") { return "Oil" }
        if words.contains("GLYC") || words.contains("GLYCEROL") || words.contains("GLYCERINE") { return "Glycerol" }
        if words.contains("WATER") || words.contains("W") { return "Water" }
        if words.contains("DRY") || words.contains("AIR") { return "Dry" }
        return nil
    }

    static func immersionLabel(_ medium: String, l10n: L10n) -> String {
        switch medium {
        case "Oil": return l10n["Oil"]
        case "Glycerol": return l10n["Glycerol"]
        case "Water": return l10n["Water"]
        case "Dry": return l10n["Dry"]
        default: return medium
        }
    }

    private static func validPositive(_ v: Double) -> Double? { v.isFinite && v > 0 ? v : nil }

    /// "Copy All as JSON": the same facts with raw numbers (µm, bytes), keys in English, missing values null.
    public static func json(_ s: LIFSeries, file: FileFacts) -> String {
        let m = s.metadata
        func value(_ v: Any?) -> Any { v ?? NSNull() }
        let zStep = s.depth > 1 ? s.zStepMicrons.map(abs) : nil
        let iso = ISO8601DateFormatter()
        let object: [String: Any] = [
            "series": [
                "name": s.name,
                "index": file.seriesIndex,
                "count": file.seriesCount,
            ] as [String: Any],
            "image": [
                "width": s.width,
                "height": s.height,
                "zSlices": s.depth,
                "frames": s.frames,
                "channels": s.channels.count,
                "bitDepth": ViewerFormat.bitDepth(s),
                "pixelSizeMicrons": ["x": value(validPositive(s.pixelSizeMicrons.x)),
                                     "y": value(validPositive(s.pixelSizeMicrons.y))],
                "zStepMicrons": value(zStep),
            ] as [String: Any],
            "objective": [
                "name": value(m.objective),
                "magnification": value(m.magnification),
                "numericalAperture": value(m.numericalAperture),
                "immersion": value(immersion(m)),
                "zoom": value(m.zoom),
            ] as [String: Any],
            "acquisition": [
                "system": value(m.systemType),
                "stand": value(m.microscopeModel),
                "lasers": m.lasers,
                "pinholeAiry": value(m.pinholeAiry),
                "date": value(m.acquisitionDate.map { iso.string(from: $0) }),
            ] as [String: Any],
            "file": [
                "name": file.fileName,
                "bytes": value(file.bytes),
                "format": "Leica LAS X (.lif)",
            ] as [String: Any],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
