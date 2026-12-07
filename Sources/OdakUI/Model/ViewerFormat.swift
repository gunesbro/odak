import Foundation
import LIFKit
import LIFRender
import OdakCore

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

    /// A clipped fraction (0…1) with one decimal: "2.1%" ("%2,1" in Turkish). A fraction that is not zero but
    /// rounds to it shows as "<0.1%", so a few clipped pixels are never reported as none.
    public static func percent(_ fraction: Double, locale: Locale) -> String {
        let style = FloatingPointFormatStyle<Double>.Percent(locale: locale).precision(.fractionLength(1))
        if fraction > 0, fraction < 0.0005 { return "<" + 0.001.formatted(style) }
        return max(fraction, 0).formatted(style)
    }

    /// "192 MB".
    public static func fileSize(_ bytes: Int64, locale: Locale) -> String {
        bytes.formatted(.byteCount(style: .file).locale(locale))
    }

    /// The colour shown for a channel in swatches and histograms: its custom colour, or for presets a
    /// slightly lighter tint than the pure LUT colour (pure blue is too dark to read on a dark sidebar).
    public static func swatch(_ settings: ChannelSettings) -> SIMD3<Float> {
        if let custom = settings.customColor { return custom }
        switch settings.lut {
        case .red: return SIMD3(1, 0.353, 0.353)
        case .green: return SIMD3(0.204, 0.816, 0.345)
        case .blue: return SIMD3(0.29, 0.482, 1)
        case .cyan: return SIMD3(0.314, 0.902, 1)
        case .magenta: return SIMD3(1, 0.314, 1)
        case .yellow: return SIMD3(1, 0.839, 0.039)
        case .grey: return SIMD3(0.82, 0.82, 0.84)
        }
    }

    /// A channel's name on its card: "Ch1" (Turkish "Kn1").
    public static func channelName(_ index: Int, l10n: L10n) -> String {
        l10n.format("Ch%lld", index + 1)
    }

    /// A channel's name in export file names and the `{channel}` token: always "Ch1", so file names do not
    /// depend on the UI language.
    public static func fileChannelName(_ index: Int) -> String { ExportPlacement.fileChannelName(index) }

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
