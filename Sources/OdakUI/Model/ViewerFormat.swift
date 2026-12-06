import Foundation
import LIFKit

/// Display strings shared by the toolbar, sidebar and Z bar. Pure functions of their inputs (tested).
public enum ViewerFormat {
    /// "7.30 µm" with the locale's decimal separator ("7,30 µm" in Turkish).
    public static func microns(_ value: Double, digits: Int = 2, locale: Locale) -> String {
        let number = value.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(locale))
        return "\(number) µm"
    }

    /// A scale-bar label: no trailing zeros ("20 µm", "0.5 µm").
    public static func scaleBarLabel(_ microns: Double, locale: Locale) -> String {
        let number = microns.formatted(.number.precision(.fractionLength(0...3)).grouping(.never).locale(locale))
        return "\(number) µm"
    }

    /// "z = 7.30 µm": the position of 0-based slice `index` from the first slice, or nil without a Z step.
    public static func zPosition(index: Int, stepMicrons: Double?, locale: Locale) -> String? {
        guard let step = stepMicrons, step.isFinite, step > 0 else { return nil }
        return "z = " + microns(Double(index) * step, locale: locale)
    }

    /// "/ 5" after the 1-based slice field.
    public static func sliceTotal(depth: Int) -> String { "/ \(depth)" }

    /// The Z bar's info text: "Step 3.65 µm · 1024 × 1024 · 8 bit".
    public static func zInfo(_ series: LIFSeries, l10n: L10n) -> String {
        var parts: [String] = []
        if let step = series.zStepMicrons.map(abs), step > 0 {
            parts.append(l10n.format("Step %@", microns(step, locale: l10n.locale)))
        }
        parts.append(size(series))
        parts.append(l10n.format("%lld bit", bitDepth(series)))
        return parts.joined(separator: " · ")
    }

    /// "1024 × 1024".
    public static func size(_ series: LIFSeries) -> String { "\(series.width) × \(series.height)" }

    /// The sidebar row's second line: "1024 × 1024 · 5 slices · 3 ch" (no slices part for a single plane).
    public static func dims(_ series: LIFSeries, l10n: L10n) -> String {
        var parts = [size(series)]
        if series.depth > 1 { parts.append(l10n.format("%lld slices", series.depth)) }
        parts.append(l10n.format("%lld ch", series.channels.count))
        return parts.joined(separator: " · ")
    }

    /// The canvas's VoiceOver label: "rfp gfp lc3 2, slice 3 of 5", "rfp gfp lc3 2, max projection", or the
    /// series name alone for a single plane.
    public static func canvasAccessibilityLabel(name: String, z: Int, depth: Int, maxProjection: Bool,
                                                l10n: L10n) -> String {
        guard depth > 1 else { return name }
        if maxProjection { return l10n.format("%@, max projection", name) }
        return l10n.format("%@, slice %lld of %lld", name, z + 1, depth)
    }

    /// Deepest channel bit depth of a series.
    public static func bitDepth(_ series: LIFSeries) -> Int {
        series.channels.map(\.bitDepth).max() ?? 8
    }

    /// The window subtitle: "file.lif · TCS SP8 · 40x/1.30". Parts that are unknown are left out.
    public static func subtitle(fileName: String, metadata: LIFMetadata, locale: Locale) -> String {
        var parts = [fileName]
        if let system = metadata.systemType ?? metadata.microscopeModel, !system.isEmpty { parts.append(system) }
        if let objective = objective(metadata, locale: locale) { parts.append(objective) }
        return parts.joined(separator: " · ")
    }

    /// "40x/1.30" from magnification and NA, else the objective name from the file.
    public static func objective(_ metadata: LIFMetadata, locale: Locale) -> String? {
        if let mag = metadata.magnification, let na = metadata.numericalAperture, mag > 0, na > 0 {
            let m = mag.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
            let n = na.formatted(.number.precision(.fractionLength(2)).locale(locale))
            return "\(m)x/\(n)"
        }
        if let name = metadata.objective?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        return nil
    }

    /// "75%" (English) or "%75" (Turkish).
    public static func zoomPercent(_ scale: Double, locale: Locale) -> String {
        scale.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    /// "192 MB".
    public static func fileSize(_ bytes: Int64, locale: Locale) -> String {
        bytes.formatted(.byteCount(style: .file).locale(locale))
    }

    /// Localized colour name of a LUT preset.
    public static func lutName(_ lut: LUTPreset, l10n: L10n) -> String {
        switch lut {
        case .red: return l10n["Red"]
        case .green: return l10n["Green"]
        case .blue: return l10n["Blue"]
        case .cyan: return l10n["Cyan"]
        case .magenta: return l10n["Magenta"]
        case .yellow: return l10n["Yellow"]
        case .grey: return l10n["Grey"]
        }
    }
}
