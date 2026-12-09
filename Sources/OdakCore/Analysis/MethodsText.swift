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

    /// Looks up a wording template (an English key) in the UI's language; English: the key itself.
    public typealias Localizer = @Sendable (String) -> String

    static func fill(_ template: String, _ localized: Localizer, _ arguments: CVarArg...) -> String {
        String(format: localized(template), locale: nil, arguments: arguments)
    }

    /// The steps of the puncta method with this analysis' values (the methods sheet's numbered list), worded by
    /// `localized` (numbers always with ".").
    public static func steps(for a: SeriesAnalysis, localized: Localizer = { $0 }) -> [String] {
        let p = a.parameters
        return [
            localized("Median filter, radius 1 px, on all channels"),
            fill("Difference of Gaussians on median-filtered mRFP: σ₁ %@, σ₂ %@ (%@ × spot size)", localized,
                 microns(p.spotSizeMicrons), microns(p.spotSizeMicrons * PunctaParameters.dogMultiplier),
                 number(PunctaParameters.dogMultiplier)),
            fill("Peak threshold = %@ × SD of the whole DoG image", localized, number(p.peakNstd)),
            localized("Local maxima of the DoG inside each cell, prominence ≥ peak threshold"),
            fill("Red minimum per cell = mean + %@ × SD of median-filtered mRFP in that cell", localized,
                 number(p.redMinimumSD)),
            fill("Each maximum: R < red minimum → black; R > G × %@ → red-only; else yellow", localized,
                 decimal(p.rThresh, 2)),
        ]
    }

    /// The parameter table of the methods sheet: (label, value, macro or Odak key) for one analysis.
    public static func parameters(for a: SeriesAnalysis) -> [(label: String, value: String, key: String)] {
        parameters(for: [a])
    }

    /// The parameter table for analyses made with the same parameters (the first one's values): the slice and the
    /// pixel size, which can differ between them, are given as ranges ("3–5 of 8"). `zStepMicrons` adds the slice's
    /// z position for a single analysis.
    public static func parameters(for analyses: [SeriesAnalysis], zStepMicrons: Double? = nil,
                                  localized: Localizer = { $0 }) -> [(label: String, value: String, key: String)] {
        guard let a = analyses.first else { return [] }
        let p = a.parameters
        let facts = SeriesFacts(analyses)
        var slice = fill("%@ of %@", localized, facts.slices, facts.depths)
        if facts.count == 1, let step = zStepMicrons, a.depth > 1 {
            slice += " · z " + microns(Double(a.z) * step)
        }
        let fixed = localized(" (fixed)")
        return [
            (localized("Spot size"), microns(p.spotSizeMicrons), "spotSize"),
            (localized("Spot sensitivity"), number(p.peakNstd) + " " + localized("SD"), "peakNstd"),
            (localized("Dim-spot cutoff"), number(p.redMinimumSD) + " " + localized("SD"), "redMinimumSD"),
            (localized("Red/green threshold"), decimal(p.rThresh, 2), "rThresh"),
            (localized("Median radius"), "1 px" + fixed, "medianRadius"),
            (localized("DoG multiplier"), number(PunctaParameters.dogMultiplier) + fixed, "DoGmultiplier"),
            (localized("Propagation λ"), number(a.segmentation.propagationLambda), "lambda"),
            (localized("Nucleus diameter"), "\(number(a.segmentation.nucleusDiameterMicrons.lowerBound))–"
                + "\(number(a.segmentation.nucleusDiameterMicrons.upperBound)) µm", "nucleusDiameter"),
            (localized("Pixel size"), facts.pixelSize, "pixelSize"),
            (localized("Slice"), slice, "slice"),
            (localized("Channels"), roleText(a.roles, localized), "channels"),
            (localized("Preset"), a.presetName, "preset"),
        ]
    }

    /// What can differ between analyses described together (same parameters): their number, slices, depths, pixel
    /// sizes, Odak versions and dates, and their manual edits summed.
    public struct SeriesFacts: Sendable {
        public let count: Int
        /// "4" or "3–5" (1-based).
        public let slices: String
        /// "8" or "5–8".
        public let depths: String
        /// "0.142 µm" or "0.142–0.284 µm".
        public let pixelSize: String
        /// "1.1.0" or "1.0.1, 1.1.0".
        public let versions: String
        public let firstDate: Date
        public let lastDate: Date
        public let edits: EditSummary

        public init(_ analyses: [SeriesAnalysis]) {
            count = analyses.count
            slices = Self.range(analyses.map { $0.z + 1 })
            depths = Self.range(analyses.map(\.depth))
            let sizes = analyses.map(\.pixelSizeMicrons)
            let low = sizes.min() ?? 0, high = sizes.max() ?? 0
            let lowText = microns(low, decimals: 3), highText = microns(high, decimals: 3)
            pixelSize = lowText == highText ? lowText : lowText.replacingOccurrences(of: " µm", with: "") + "–" + highText
            versions = Array(Set(analyses.map(\.odakVersion))).sorted().joined(separator: ", ")
            let dates = analyses.map(\.date)
            firstDate = dates.min() ?? Date()
            lastDate = dates.max() ?? Date()
            var e = EditSummary()
            for a in analyses {
                e.deleted += a.edits.deleted
                e.merged += a.edits.merged
                e.split += a.edits.split
                e.addedByClick += a.edits.addedByClick
                e.addedByDrawing += a.edits.addedByDrawing
                e.outlinesEdited += a.edits.outlinesEdited
            }
            edits = e
        }

        /// "4" for one value, "3–5" for several.
        public static func range(_ values: [Int]) -> String {
            guard let low = values.min(), let high = values.max() else { return "" }
            return low == high ? String(low) : "\(low)–\(high)"
        }
    }

    /// The paragraph for a paper's methods section: every parameter value, pixel size, slice, how cells were made
    /// and corrected, the Odak version and the references.
    public static func paragraph(for a: SeriesAnalysis) -> String {
        paragraph(for: [a])
    }

    /// The paragraph for analyses made with the same parameters (the first one's values). What differs between them
    /// is given as ranges ("one confocal slice per image (6 images; slices 3–5 of 8; pixel size 0.142–0.284 µm)",
    /// "Odak 1.0.1, 1.1.0") and their manual edits are added up, so the text holds for every one of them.
    public static func paragraph(for analyses: [SeriesAnalysis]) -> String {
        guard var a = analyses.first else { return "" }
        let facts = SeriesFacts(analyses)
        a.edits = facts.edits
        let p = a.parameters
        let s = a.segmentation
        var text = "Puncta were counted in Odak \(facts.versions) with a port of the auto-QC counter (Singh, Ball & "
            + "Ganley, 2020; doi:10.17504/protocols.io.bnzamf2e; \(macroSource)). "
        if facts.count == 1 {
            text += "On a single confocal slice (slice \(a.z + 1) of \(a.depth); pixel size "
                + "\(facts.pixelSize)), all channels were median-filtered (radius 1 px). "
        } else {
            text += "On one confocal slice per image (\(facts.count) images; slice \(facts.slices) of \(facts.depths); "
                + "pixel size \(facts.pixelSize)), all channels were median-filtered (radius 1 px). "
        }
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
        if let focus = focusSentence(analyses) { text += " " + focus }
        return text
    }

    /// The relative focus score of each analysis whose slice looks out of focus (owner ruling R2: the warning stays
    /// with the result, also after "Keep This Result"), in `analyses` order.
    public static func lowFocus(_ analyses: [SeriesAnalysis]) -> [(analysis: SeriesAnalysis, relative: Double)] {
        analyses.compactMap { a -> (analysis: SeriesAnalysis, relative: Double)? in
            for case let .outOfFocus(relative, _) in a.warnings { return (a, relative) }
            return nil
        }
    }

    /// "Slice 1 had a low focus score (14 % of the stack's best); its counts were kept.", or nil when every slice
    /// was in focus.
    static func focusSentence(_ analyses: [SeriesAnalysis]) -> String? {
        let low = lowFocus(analyses)
        guard let first = low.first else { return nil }
        if analyses.count == 1 {
            return "Slice \(first.analysis.z + 1) had a low focus score (\(percent(first.relative)) % of the stack's "
                + "best); its counts were kept."
        }
        return "In \(low.count) of \(analyses.count) images the analysed slice had a low focus score (below "
            + "\(percent(AnalysisWarning.focusLimit)) % of its stack's best); their counts were kept."
    }

    /// A fraction as a whole percentage ("14").
    static func percent(_ fraction: Double) -> String { String(Int((fraction * 100).rounded())) }

    /// The paragraph followed by the reference list.
    public static func fullText(for a: SeriesAnalysis) -> String {
        fullText(for: [a])
    }

    public static func fullText(for analyses: [SeriesAnalysis]) -> String {
        paragraph(for: analyses) + "\n\nReferences\n" + references.map(\.citation).joined(separator: "\n")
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
    public static func microns(_ value: Double, decimals: Int = 2) -> String {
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

    static func roleText(_ r: ChannelRoles, _ localized: Localizer = { $0 }) -> String {
        func ch(_ i: Int) -> String { fill("Ch%lld", localized, i + 1) }
        var parts: [String] = []
        if let n = r.nuclei { parts.append(localized("nuclei") + " " + ch(n)) }
        if let red = r.red { parts.append("mRFP " + ch(red)) }
        if let green = r.green { parts.append("GFP " + ch(green)) }
        return parts.joined(separator: " · ")
    }
}
