import Foundation
import LIFAnalysis

/// One row of the results table: one cell of one analysed series.
public struct CellRow: Sendable, Equatable {
    /// The .lif file name (the CSV's "Image").
    public var file: String
    /// Series index, 0-based.
    public var series: Int
    public var seriesName: String
    public var condition: String
    /// The analysed slice, 1-based (as the Z bar shows it).
    public var slice: Int
    public var cell: Int
    /// Top-left pixel of the cell's bounding box (the macro's X_tl, Y_tl: `Roi.getBounds`, in pixels).
    public var xTopLeft: Int
    public var yTopLeft: Int
    public var areaPixels: Int
    public var areaMicrons2: Double
    public var yellow: Int
    public var red: Int
    public var black: Int
    /// yellow + red + black.
    public var total: Int
    /// yellow / red; nil when red = 0 (shown "—", an empty CSV field).
    public var ratio: Double?
    /// The parameters the cell was counted with and its red minimum (mean + redMinimumSD × SD).
    public var parameters: PunctaParameters
    public var redMinimum: Double

    public init(file: String, series: Int, seriesName: String, condition: String, slice: Int, cell: Int,
                xTopLeft: Int = 0, yTopLeft: Int = 0, areaPixels: Int, areaMicrons2: Double, yellow: Int, red: Int,
                black: Int, parameters: PunctaParameters, redMinimum: Double) {
        self.file = file
        self.series = series
        self.seriesName = seriesName
        self.condition = condition
        self.slice = slice
        self.cell = cell
        self.xTopLeft = xTopLeft
        self.yTopLeft = yTopLeft
        self.areaPixels = areaPixels
        self.areaMicrons2 = areaMicrons2
        self.yellow = yellow
        self.red = red
        self.black = black
        total = yellow + red + black
        ratio = ResultsTable.ratio(yellow: yellow, red: red)
        self.parameters = parameters
        self.redMinimum = redMinimum
    }
}

/// Totals of one analysed series (the summary row under its cells).
public struct SeriesSummary: Sendable, Equatable {
    public var file: String
    public var series: Int
    public var seriesName: String
    public var condition: String
    /// 1-based.
    public var slice: Int
    public var cells: Int
    public var areaMicrons2: Double
    public var yellow: Int
    public var red: Int
    public var black: Int
    public var total: Int
    /// Σ yellow / Σ red; nil when Σ red = 0.
    public var ratio: Double?
}

/// The cells of one condition (series grouped by their condition label), with totals.
public struct ConditionGroup: Sendable, Equatable {
    public var condition: String
    public var series: [SeriesSummary]
    public var rows: [CellRow]
    public var cells: Int { rows.count }
    public var yellow: Int { rows.reduce(0) { $0 + $1.yellow } }
    public var red: Int { rows.reduce(0) { $0 + $1.red } }
    public var black: Int { rows.reduce(0) { $0 + $1.black } }
    public var total: Int { yellow + red + black }
    /// Σ yellow / Σ red; nil when Σ red = 0.
    public var ratio: Double? { ResultsTable.ratio(yellow: yellow, red: red) }
    /// Mean yellow and red-only puncta per cell (nil without cells).
    public var meanYellowPerCell: Double? { cells > 0 ? Double(yellow) / Double(cells) : nil }
    public var meanRedPerCell: Double? { cells > 0 ? Double(red) / Double(cells) : nil }
}

/// One analysed series as the results window and CSV take it.
public struct AnalysedSeries: Sendable, Equatable {
    public var file: String
    public var condition: String
    public var analysis: SeriesAnalysis

    public init(file: String, condition: String, analysis: SeriesAnalysis) {
        self.file = file
        self.condition = condition
        self.analysis = analysis
    }
}

/// Builds the per-cell table, per-series summaries and condition groups.
public enum ResultsTable {
    /// yellow / red, nil when red = 0 (never NaN or ∞).
    public static func ratio(yellow: Int, red: Int) -> Double? {
        red > 0 ? Double(yellow) / Double(red) : nil
    }

    /// One row per cell, in the analysis' cell order. A series with no cells has no rows.
    public static func rows(_ item: AnalysedSeries) -> [CellRow] {
        let a = item.analysis
        let counts = a.countsByCell
        return a.cells.map { cell in
            let c = counts[cell.id] ?? (0, 0, 0)
            return CellRow(file: item.file, series: a.series, seriesName: a.seriesName, condition: item.condition,
                           slice: a.z + 1, cell: cell.id, xTopLeft: cell.bounds.minX, yTopLeft: cell.bounds.minY,
                           areaPixels: cell.area, areaMicrons2: a.areaMicrons2(cell),
                           yellow: c.yellow, red: c.red, black: c.black, parameters: a.parameters,
                           redMinimum: Puncta.redMinimum(cell.redStatistics, parameters: a.parameters))
        }
    }

    public static func summary(_ item: AnalysedSeries) -> SeriesSummary {
        let a = item.analysis
        let c = a.counts()
        let area = a.cells.reduce(0.0) { $0 + a.areaMicrons2($1) }
        return SeriesSummary(file: item.file, series: a.series, seriesName: a.seriesName, condition: item.condition,
                             slice: a.z + 1, cells: a.cells.count, areaMicrons2: area, yellow: c.yellow, red: c.red,
                             black: c.black, total: c.yellow + c.red + c.black,
                             ratio: ratio(yellow: c.yellow, red: c.red))
    }

    /// Series grouped by condition, groups in order of first appearance, series in the given order.
    public static func grouped(_ items: [AnalysedSeries]) -> [ConditionGroup] {
        var order: [String] = []
        var groups: [String: ConditionGroup] = [:]
        for item in items {
            if groups[item.condition] == nil {
                order.append(item.condition)
                groups[item.condition] = ConditionGroup(condition: item.condition, series: [], rows: [])
            }
            groups[item.condition]?.series.append(summary(item))
            groups[item.condition]?.rows.append(contentsOf: rows(item))
        }
        return order.compactMap { groups[$0] }
    }
}

/// Condition labels of series (results grouping).
public enum ConditionLabel {
    /// The default label: the series name without a trailing copy index — a space and a whole number
    /// ("rfp gfp lc3 2" → "rfp gfp lc3") — so replicate series group together. Nothing else is cut ("HEK-293",
    /// "CQ_50", "Series001" stay), and a name that is only a number stays as it is.
    public static func defaultLabel(seriesName: String) -> String {
        let name = seriesName.trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = Array(name)
        var end = chars.count
        while end > 0, ("0"..."9").contains(chars[end - 1]) { end -= 1 }
        guard end < chars.count, end > 0, chars[end - 1] == " " else { return name }
        let head = String(chars[..<(end - 1)]).trimmingCharacters(in: .whitespaces)
        return head.isEmpty ? name : head
    }
}
