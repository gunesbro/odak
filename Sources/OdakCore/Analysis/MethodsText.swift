import Foundation
import LIFAnalysis

/// A literature reference of the analysis methods.
public struct Reference: Sendable, Equatable, Identifiable {
    public var id: String { key }
    /// Short in-text form ("Singh, Ball & Ganley, 2020").
    public let key: String
    /// Full citation, as the methods sheet lists it.
    public let citation: String
    public let doi: String?

    public init(key: String, citation: String, doi: String? = nil) {
        self.key = key
        self.citation = citation
        self.doi = doi
    }
}

/// The methods description of an analysis: numbered steps, parameter values and a paragraph for papers ("Copy
/// methods text"). English; every number is written with a decimal point whatever the locale.
public enum MethodsText {
    /// The auto-QC counter macro the puncta detection is ported from.
    public static let macroSource = "autoQC_counter.ijm @ 3af7b6a (github.com/graemeball/autoQC_counter, MIT licence)"
    public static let cellProfilerVersion = "4.2.8"

    public static let references: [Reference] = [
        Reference(key: "Singh, Ball & Ganley, 2020",
                  citation: "Singh F., Ball G., Ganley I.G. (2020) Semi-automated quantitation of macroautophagy with "
                    + "the auto-QC counter. protocols.io, doi:10.17504/protocols.io.bnzamf2e",
                  doi: "10.17504/protocols.io.bnzamf2e"),
        Reference(key: "Carpenter et al., 2006",
                  citation: "Carpenter A.E. et al. (2006) CellProfiler: image analysis software for identifying and "
                    + "quantifying cell phenotypes. Genome Biology 7:R100",
                  doi: "10.1186/gb-2006-7-10-r100"),
        Reference(key: "Jones et al., 2005",
                  citation: "Jones T.R., Carpenter A., Golland P. (2005) Voronoi-based segmentation of cells on image "
                    + "manifolds. CVBIA, LNCS 3765"),
        Reference(key: "Otsu, 1979",
                  citation: "Otsu N. (1979) A threshold selection method from gray-level histograms. IEEE Trans. Syst. "
                    + "Man Cybern. 9:62–66"),
    ]

    /// The steps of the puncta method with this analysis' values (the methods sheet's numbered list).
    public static func steps(for a: SeriesAnalysis) -> [String] {
        let p = a.parameters
        return [
            "Median filter, radius 1 px, on all channels",
            "Difference of Gaussians on median-filtered mRFP: σ₁ \(microns(p.spotSizeMicrons)), σ₂ "
                + "\(microns(p.spotSizeMicrons * PunctaParameters.dogMultiplier)) "
                + "(\(number(PunctaParameters.dogMultiplier)) × spot size)",
            "Peak threshold = \(number(p.peakNstd)) × SD of the whole DoG image",
            "Local maxima of the DoG inside each cell, prominence ≥ peak threshold",
            "Red minimum per cell = mean + \(number(p.redMinimumSD)) × SD of median-filtered mRFP in that cell",
            "Each maximum: R < red minimum → black; R > G × \(decimal(p.rThresh, 2)) → red-only; else yellow",
        ]
    }

    /// The parameter table of the methods sheet: (label, value, macro or Odak key).
    public static func parameters(for a: SeriesAnalysis) -> [(label: String, value: String, key: String)] {
        let p = a.parameters
        return [
            ("Spot size", microns(p.spotSizeMicrons), "spotSize"),
            ("Spot sensitivity", number(p.peakNstd) + " SD", "peakNstd"),
            ("Dim-spot cutoff", number(p.redMinimumSD) + " SD", "redMinimumSD"),
            ("Red/green threshold", decimal(p.rThresh, 2), "rThresh"),
            ("Median radius", "1 px (fixed)", "medianRadius"),
            ("DoG multiplier", number(PunctaParameters.dogMultiplier) + " (fixed)", "DoGmultiplier"),
            ("Propagation λ", number(a.segmentation.propagationLambda), "lambda"),
            ("Nucleus diameter", "\(number(a.segmentation.nucleusDiameterMicrons.lowerBound))–"
                + "\(number(a.segmentation.nucleusDiameterMicrons.upperBound)) µm", "nucleusDiameter"),
            ("Pixel size", microns(a.pixelSizeMicrons, decimals: 3), "pixelSize"),
            ("Slice", "\(a.z + 1) of \(a.depth)", "slice"),
            ("Channels", roleText(a.roles), "channels"),
            ("Preset", a.presetName, "preset"),
        ]
    }

    /// The paragraph for a paper's methods section: every parameter value, pixel size, slice, how cells were made
    /// and corrected, the Odak version and the references.
    public static func paragraph(for a: SeriesAnalysis) -> String {
        let p = a.parameters
        let s = a.segmentation
        var text = "Puncta were counted in Odak \(a.odakVersion) with a port of the auto-QC counter (Singh, Ball & "
            + "Ganley, 2020; doi:10.17504/protocols.io.bnzamf2e; \(macroSource)). "
        text += "On a single confocal slice (slice \(a.z + 1) of \(a.depth); pixel size "
            + "\(microns(a.pixelSizeMicrons, decimals: 3))), all channels were median-filtered (radius 1 px). "
        let sigma1 = microns(p.spotSizeMicrons)
        let sigma2 = microns(p.spotSizeMicrons * PunctaParameters.dogMultiplier)
        text += "Puncta were detected on the mRFP channel as local maxima of a difference-of-Gaussians image "
        text += "(σ₁ = \(sigma1), σ₂ = \(sigma2)) with a prominence of at least \(number(p.peakNstd)) SD of that image. "
        text += "Within each cell, puncta with mRFP below the cell mean + \(number(p.redMinimumSD)) SD were rejected; "
            + "the rest were classed as red-only (autolysosomes) when mRFP > \(decimal(p.rThresh, 1)) × GFP and "
            + "otherwise as yellow (autophagosomes). "
        switch a.cellOrigin {
        case .nuclei:
            let nucleus = roleName(a.roles.nuclei, fallback: "nuclear stain")
            let low = number(s.nucleusDiameterMicrons.lowerBound), high = number(s.nucleusDiameterMicrons.upperBound)
            let border = s.discardBorderNuclei ? ", nuclei touching the image border discarded" : ""
            let lambda = number(s.propagationLambda)
            text += "Nuclei (\(nucleus)) were segmented by Otsu thresholding (Otsu, 1979; accepted diameters "
            text += "\(low)–\(high) µm\(border)) and cells by propagation from nuclei over the mRFP + GFP image "
            text += "(λ = \(lambda); Jones et al., 2005), as in CellProfiler \(cellProfilerVersion) (Carpenter et al., 2006). "
            text += editSentence(a.edits)
        case .manual:
            text += manualSentence(a)
        }
        return text
    }

    /// The paragraph followed by the reference list.
    public static func fullText(for a: SeriesAnalysis) -> String {
        paragraph(for: a) + "\n\nReferences\n" + references.map(\.citation).joined(separator: "\n")
    }

    // MARK: Sentences

    /// The manual changes as phrases ("1 cell was removed"), in a fixed order.
    static func editParts(_ e: EditSummary) -> [String] {
        var parts: [String] = []
        if e.deleted > 0 { parts.append(count(e.deleted, "cell was", "cells were") + " removed") }
        if e.merged > 0 { parts.append(count(e.merged, "merge was", "merges were") + " made") }
        if e.split > 0 { parts.append(count(e.split, "cell was", "cells were") + " split") }
        if e.added > 0 { parts.append(count(e.added, "cell was", "cells were") + " added") }
        if e.outlinesEdited > 0 { parts.append(count(e.outlinesEdited, "outline was", "outlines were") + " redrawn") }
        return parts
    }

    /// What was changed by hand. Odak can't know whether anyone looked at the cells, so it never says so.
    static func editSentence(_ e: EditSummary) -> String {
        let parts = editParts(e)
        guard !parts.isEmpty else { return "No cell outlines were changed by hand." }
        return "By hand, " + list(parts) + "."
    }

    static func manualSentence(_ a: SeriesAnalysis) -> String {
        let e = a.edits
        var how: [String] = []
        if e.addedByClick > 0 {
            how.append(count(e.addedByClick, "cell was", "cells were") + " outlined from a click by propagation over "
                + "the mRFP + GFP image (λ = \(number(a.segmentation.propagationLambda)), within "
                + "\(number(a.segmentation.maxClickRadiusMicrons)) µm; Jones et al., 2005)")
        }
        if e.addedByDrawing > 0 { how.append(count(e.addedByDrawing, "cell was", "cells were") + " drawn by hand") }
        var text = "Cells were marked by hand"
        text += how.isEmpty ? "." : ": " + list(how) + "."
        var later = EditSummary()
        later.deleted = e.deleted
        later.merged = e.merged
        later.split = e.split
        later.outlinesEdited = e.outlinesEdited
        if !later.isEmpty { text += " Then " + list(editParts(later)) + " by hand." }
        return text
    }

    // MARK: Formatting (locale-independent)

    static func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

    static func list(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        }
    }

    /// `value` with at most `maxDecimals` decimals, trailing zeros removed, always a decimal point ("2", "0.05").
    public static func number(_ value: Double, maxDecimals: Int = 4) -> String {
        trimmed(fixed(value, maxDecimals), keep: 0)
    }

    /// At least `minDecimals` and at most 4 decimals ("2.0", "2.25").
    public static func decimal(_ value: Double, _ minDecimals: Int) -> String {
        trimmed(fixed(value, max(minDecimals, 4)), keep: minDecimals)
    }

    /// Fixed decimals with a point ("2.00").
    public static func fixed(_ value: Double, _ decimals: Int) -> String {
        guard value.isFinite else { return "—" }
        let s = String(format: "%.\(max(0, decimals))f", value)
        return s.hasPrefix("-") && Double(s) == 0 ? String(s.dropFirst()) : s
    }

    /// µm with 2 to `decimals` decimals ("0.10 µm", "0.142 µm").
    static func microns(_ value: Double, decimals: Int = 2) -> String {
        trimmed(fixed(value, max(decimals, 4)), keep: decimals) + " µm"
    }

    /// Removes trailing zeros beyond `keep` decimals (and a bare point).
    static func trimmed(_ s: String, keep: Int) -> String {
        guard let dot = s.firstIndex(of: ".") else { return s }
        var out = s
        let minLength = s.distance(from: s.startIndex, to: dot) + (keep > 0 ? keep + 1 : 0)
        while out.count > minLength, out.last == "0" { out.removeLast() }
        if out.last == "." { out.removeLast() }
        return out
    }

    static func roleName(_ channel: Int?, fallback: String) -> String {
        channel.map { "channel \($0 + 1)" } ?? fallback
    }

    static func roleText(_ r: ChannelRoles) -> String {
        var parts: [String] = []
        if let n = r.nuclei { parts.append("nuclei Ch\(n + 1)") }
        if let red = r.red { parts.append("mRFP Ch\(red + 1)") }
        if let green = r.green { parts.append("GFP Ch\(green + 1)") }
        return parts.joined(separator: " · ")
    }
}
