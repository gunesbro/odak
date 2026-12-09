import Foundation
import LIFKit
import LIFAnalysis

/// CSV export of analysis results: UTF-8, comma-separated, RFC 4180 quoting, "\n" line ends, decimal point always
/// "." whatever the locale. A header block of `# key: value` lines (Odak version, methods and references,
/// parameters, preset, index conventions, date, per-series warnings) comes first; then one header row and one row
/// per cell. Numbers have at most 6 decimals (MCP rounds to 4). The first columns are the auto-QC counter macro's
/// result columns, with its names and in its order (autoQC_counter.ijm @ 3af7b6a, lines 135–206):
/// Image, CellROI, X_tl, Y_tl (bounding-box top-left in pixels, as `Roi.getBounds`), CellArea_µm2,
/// nBlack, nRed, nYellow, spotSize_µm2 (sic: the macro appends "2" to the unit), peakNstd, rThresh, redMinimumSD,
/// redMinimum. Odak's own columns follow: Series, SeriesIndex, Slice, Condition, CellArea_px, Total and
/// YellowRedRatio (empty when nRed = 0).
public enum AnalysisCSV {
    public static let cellColumns = [
        "Image", "CellROI", "X_tl", "Y_tl", "CellArea_µm2", "nBlack", "nRed", "nYellow", "spotSize_µm2", "peakNstd",
        "rThresh", "redMinimumSD", "redMinimum",
        "Series", "SeriesIndex", "Slice", "Condition", "CellArea_px", "Total", "YellowRedRatio",
    ]

    public static let spotColumns = [
        "Image", "Series", "SeriesIndex", "Slice", "CellROI", "x_px", "y_px", "x_µm", "y_µm", "class", "red", "green",
        "redGreenRatio",
    ]

    /// The `# key: value` header lines for these analyses. A value that differs between analyses is written as
    /// "varies (see columns)" or listed per series.
    public static func header(for items: [AnalysedSeries], exported date: Date = Date()) -> [(key: String, value: String)] {
        let analyses = items.map(\.analysis)
        func shared(_ values: [String]) -> String {
            let unique = Array(Set(values))
            if unique.count == 1 { return unique[0] }
            return unique.isEmpty ? "" : "varies (see columns)"
        }
        var lines: [(key: String, value: String)] = []
        func add(_ key: String, _ value: String) { lines.append((key: key, value: value)) }
        add("Odak", analyses.isEmpty ? LIFKit.version : shared(analyses.map(\.odakVersion)))
        add("Puncta method", "auto-QC counter port (" + MethodsText.references[0].citation + "; "
            + MethodsText.macroSource + ")")
        add("Cell method", "CellProfiler " + MethodsText.cellProfilerVersion + "-style nuclei (Otsu) and propagation ("
            + MethodsText.references[1].citation + "; " + MethodsText.references[2].citation + "; "
            + MethodsText.references[3].citation + ")")
        add("preset", shared(analyses.map(\.presetName)))
        let spotSizes: [String] = analyses.map { number($0.parameters.spotSizeMicrons) }
        let peaks: [String] = analyses.map { number($0.parameters.peakNstd) }
        let minimums: [String] = analyses.map { number($0.parameters.redMinimumSD) }
        let thresholds: [String] = analyses.map { number($0.parameters.rThresh) }
        let lambdas: [String] = analyses.map { number($0.segmentation.propagationLambda) }
        let diameters: [String] = analyses.map { a -> String in
            let range = a.segmentation.nucleusDiameterMicrons
            return number(range.lowerBound) + "-" + number(range.upperBound)
        }
        add("spotSize_µm", shared(spotSizes))
        add("peakNstd", shared(peaks))
        add("redMinimumSD", shared(minimums))
        add("rThresh", shared(thresholds))
        add("DoGmultiplier", number(PunctaParameters.dogMultiplier))
        add("medianRadius_px", "1")
        add("propagationLambda", shared(lambdas))
        add("nucleusDiameter_µm", shared(diameters))
        add("indices", indexConventions)
        for item in items {
            let a = item.analysis
            let cells = a.cellOrigin == .nuclei ? "from nuclei" : "marked by hand"
            let e = a.edits
            add("series \(a.series)", "\(item.file) · \(a.seriesName) · slice \(a.z + 1) of \(a.depth) · "
                + "pixel size \(number(a.pixelSizeMicrons)) µm · cells \(cells) · manual edits: \(e.deleted) deleted, "
                + "\(e.merged) merged, \(e.split) split, \(e.added) added, \(e.outlinesEdited) outlines corrected"
                + " · analysed \(iso(a.date))")
            // Quality warnings (saturated channel, slice out of focus, no puncta, no cells: a series without rows)
            // travel with the numbers (owner ruling 2026-12-08: a batch's flagged series stay flagged in the
            // exported results).
            let warnings = a.warnings
            if !warnings.isEmpty {
                add("warnings series \(a.series)", warnings.map { warningText($0, a) }.joined(separator: "; "))
            }
        }
        add("exported", iso(date))
        return lines
    }

    /// Which numbers count from 0 and which from 1 (the header's `indices` line).
    public static let indexConventions = "SeriesIndex and \"series N\" are 0-based; Slice, CellROI and channels "
        + "(ChN) are 1-based"

    /// A warning for people reading the file: 1-based slices and channels, with the channel's role
    /// ("mRFP (Ch3) 3.2 % saturated pixels"). MCP keeps `AnalysisWarning.message`.
    static func warningText(_ warning: AnalysisWarning, _ a: SeriesAnalysis) -> String {
        switch warning {
        case .noCells:
            return "no cells, so this series has no rows"
        case .noPuncta:
            return "no puncta found in the cells"
        case let .saturated(channel, percent):
            let role = a.roles.red == channel ? "mRFP" : a.roles.green == channel ? "GFP"
                : a.roles.nuclei == channel ? "nuclei" : "channel"
            return "\(role) (Ch\(channel + 1)) \(MethodsText.number(percent, maxDecimals: 2)) % saturated pixels; "
                + "counts may be underestimated"
        case let .outOfFocus(relative, bestZ):
            return "slice \(a.z + 1) looks out of focus (focus score \(Int((relative * 100).rounded())) % of the "
                + "sharpest, slice \(bestZ + 1))"
        }
    }

    /// The per-cell CSV: header block, column row, one row per cell.
    public static func cells(_ rows: [CellRow], header: [(key: String, value: String)]) -> String {
        var out = headerBlock(header)
        out += line(cellColumns)
        for r in rows {
            let macro: [String] = [
                r.file, String(r.cell), String(r.xTopLeft), String(r.yTopLeft), number(r.areaMicrons2), String(r.black),
                String(r.red), String(r.yellow), number(r.parameters.spotSizeMicrons), number(r.parameters.peakNstd),
                number(r.parameters.rThresh), number(r.parameters.redMinimumSD), number(r.redMinimum),
            ]
            let odak: [String] = [
                r.seriesName, String(r.series), String(r.slice), r.condition, String(r.areaPixels), String(r.total),
                r.ratio.map { number($0) } ?? "",
            ]
            out += line(macro + odak)
        }
        return out
    }

    /// The per-cell CSV of analysed series (rows and header built here).
    public static func cells(_ items: [AnalysedSeries], exported date: Date = Date()) -> String {
        cells(items.flatMap { ResultsTable.rows($0) }, header: header(for: items, exported: date))
    }

    /// The per-spot CSV: one row per detected maximum (x, y in pixels and µm: pixel index × pixel size; class;
    /// median-filtered red and green; red/green, empty when green = 0).
    public static func spots(_ items: [AnalysedSeries], header: [(key: String, value: String)]) -> String {
        var out = headerBlock(header)
        out += line(spotColumns)
        for item in items {
            let a = item.analysis
            for s in a.spots {
                out += line([
                    item.file, a.seriesName, String(a.series), String(a.z + 1), String(s.cell), String(s.x), String(s.y),
                    number(Double(s.x) * a.pixelSizeMicrons), number(Double(s.y) * a.pixelSizeMicrons), s.cls.rawValue,
                    number(Double(s.red)), number(Double(s.green)),
                    s.green != 0 ? number(Double(s.red) / Double(s.green)) : "",
                ])
            }
        }
        return out
    }

    // MARK: Formatting

    static func headerBlock(_ header: [(key: String, value: String)]) -> String {
        header.map { "# \(oneLine($0.key)): \(oneLine($0.value))\n" }.joined()
    }

    static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    static func line(_ fields: [String]) -> String {
        fields.map(quoted).joined(separator: ",") + "\n"
    }

    /// RFC 4180: a field with a comma, a double quote, CR or LF (or leading/trailing spaces, or a leading "#"
    /// that would read as a header line) is quoted, inner quotes doubled.
    public static func quoted(_ field: String) -> String {
        // Scalars, not Characters: "\r\n" is one Character equal to neither "\r" nor "\n".
        let needs = field.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" })
            || field.hasPrefix(" ") || field.hasSuffix(" ") || field.hasPrefix("#")
        guard needs else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Up to 6 decimals, trailing zeros removed, "." as decimal point ("2", "0.1", "0.729064").
    public static func number(_ value: Double) -> String {
        MethodsText.number(value, maxDecimals: 6)
    }

    static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
