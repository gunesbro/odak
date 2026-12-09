import Foundation
import LIFKit
import LIFAnalysis

/// A point in image pixel coordinates (pixel (x, y) spans [x, x + 1) × [y, y + 1)), for drawn lines and outlines.
public struct CellPoint: Sendable, Codable, Equatable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// How the cells of an analysis were made.
public enum CellOrigin: String, Sendable, Codable {
    /// Grown from nuclei (CellProfiler-style), possibly edited by hand afterwards.
    case nuclei
    /// Marked by hand (click-to-outline or drawn), without automatic segmentation.
    case manual
}

/// Where `analyze` takes its cells from.
public enum AnalysisCellSource: String, Sendable, Codable, CaseIterable {
    /// Segment nuclei and grow cells from them (needs a nuclear channel).
    case nuclei
    /// Keep the current cells (after edits, or marked by hand) and count again.
    case existing
}

/// One correction of the cells. Ids stay stable: a kept cell keeps its id, new cells get max(id) + 1.
public enum CellEditOp: Sendable, Equatable {
    /// Removes the cells (and their spots).
    case delete(Set<Int>)
    /// Joins the cells into the one with the smallest id.
    case merge(Set<Int>)
    /// Cuts a cell along a drawn line; the largest piece keeps the id.
    case split(Int, line: [CellPoint])
    /// Outlines a new cell by propagation from a click (pixel coordinates), as without a nuclear channel.
    case addByClick(x: Int, y: Int)
    /// Adds a drawn outline as a new cell (pixels of other cells stay theirs).
    case addOutline([CellPoint])
    /// Replaces a cell's outline with a drawn one, keeping its id (pixels of other cells stay theirs).
    case redraw(Int, outline: [CellPoint])
    /// Moves part of a cell's outline (a dragged handle): only the pixels between the shape before and after the
    /// drag change; holes, other parts of the cell and pixels of other cells stay.
    case reshape(Int, from: [CellPoint], to: [CellPoint])

    /// The name of the undo step ("Undo Delete Cell").
    public var undoAction: UndoAction {
        switch self {
        case .delete: return .deleteCell
        case .merge: return .mergeCells
        case .split: return .splitCell
        case .addByClick, .addOutline: return .addCell
        case .redraw, .reshape: return .editCellOutline
        }
    }
}

/// Counts of the manual corrections made to an analysis' cells (disclosed in the methods text and CSV header).
public struct EditSummary: Sendable, Codable, Equatable {
    /// Cells removed.
    public var deleted = 0
    /// Merge operations.
    public var merged = 0
    /// Split operations that cut a cell.
    public var split = 0
    /// Cells added by click-to-outline.
    public var addedByClick = 0
    /// Cells added by drawing an outline.
    public var addedByDrawing = 0
    /// Outlines replaced by a drawn one.
    public var outlinesEdited = 0

    public init() {}

    public var added: Int { addedByClick + addedByDrawing }
    public var total: Int { deleted + merged + split + added + outlinesEdited }
    public var isEmpty: Bool { total == 0 }

    /// Lossy decoding: missing or malformed counts are 0.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func int(_ key: CodingKeys) -> Int { max(0, (try? c.decodeIfPresent(Int.self, forKey: key)) ?? 0) }
        deleted = int(.deleted)
        merged = int(.merged)
        split = int(.split)
        addedByClick = int(.addedByClick)
        addedByDrawing = int(.addedByDrawing)
        outlinesEdited = int(.outlinesEdited)
    }

    private enum CodingKeys: String, CodingKey {
        case deleted, merged, split, addedByClick, addedByDrawing, outlinesEdited
    }
}

/// Focus of the analysed slice: variance of the Laplacian of the raw mRFP plane (`SlicePolicy.focusScore`), and
/// the sharpest slice of the stack.
public struct FocusInfo: Sendable, Codable, Equatable {
    /// Score of the analysed slice.
    public var score: Double
    /// The slice (0-based) with the highest score, and that score.
    public var bestZ: Int
    public var bestScore: Double

    public init(score: Double, bestZ: Int, bestScore: Double) {
        self.score = score
        self.bestZ = bestZ
        self.bestScore = bestScore
    }

    /// The analysed slice's score as a fraction of the stack's best (1 when it is the best, or nothing is sharp).
    public var relative: Double { bestScore > 0 ? min(1, max(0, score / bestScore)) : 1 }
}

/// One cell in compact form: its bounding box and the box's mask run-length encoded, plus the statistics of the
/// median-filtered mRFP inside it (what re-classification needs). Never image-sized.
public struct CellRecord: Sendable, Codable, Equatable {
    public let id: Int
    /// Tight bounding box in image pixels (empty for an empty cell).
    public let bounds: PixelRect
    /// Lengths of alternating runs of the box's row-major mask, starting with a run of unset pixels (which may be
    /// 0); they add up to the box area.
    public let runs: [Int]
    /// Pixels in the cell.
    public let area: Int
    /// Pixel count, mean and SD of the median-filtered mRFP inside the cell (ImageJ statistics).
    public let redStatistics: IJStatistics

    public init(_ mask: CellMask, redStatistics: IJStatistics) {
        id = mask.id
        bounds = mask.bounds
        runs = Self.runs(of: mask.localBits)
        area = mask.area
        self.redStatistics = redStatistics
    }

    /// The cell as a mask of an image of `width` × `height` (cost proportional to the box).
    public func mask(width: Int, height: Int) -> CellMask {
        let bits = Self.bits(fromRuns: runs, count: bounds.width * bounds.height)
            ?? [Bool](repeating: false, count: bounds.width * bounds.height)
        return CellMask(id: id, width: width, height: height, bounds: bounds, localBits: bits)
    }

    /// Whether the record describes a valid mask of an image of `width` × `height`.
    func fits(width: Int, height: Int) -> Bool {
        bounds.minX >= 0 && bounds.minY >= 0 && bounds.maxX <= width && bounds.maxY <= height
            && bounds.minX <= bounds.maxX && bounds.minY <= bounds.maxY
            && Self.bits(fromRuns: runs, count: bounds.width * bounds.height) != nil
    }

    static func runs(of bits: [Bool]) -> [Int] {
        guard !bits.isEmpty else { return [] }
        var out: [Int] = []
        var current = false, length = 0
        for bit in bits {
            if bit == current {
                length += 1
            } else {
                out.append(length)
                current = bit
                length = 1
            }
        }
        out.append(length)
        return out
    }

    static func bits(fromRuns runs: [Int], count: Int) -> [Bool]? {
        guard runs.allSatisfy({ $0 >= 0 }), runs.reduce(0, +) == count else { return nil }
        var out = [Bool](repeating: false, count: count)
        var i = 0, value = false
        for run in runs {
            if value { for k in i..<(i + run) { out[k] = true } }
            i += run
            value.toggle()
        }
        return out
    }
}

/// The result of analysing one series: everything shown, exported and saved, in compact form (no image-sized
/// arrays). Saved in the sidecar under `analysis` (per series index).
public struct SeriesAnalysis: Sendable, Codable, Equatable {
    /// Format of the saved record (a newer one is ignored by this build).
    public static let formatVersion = 1

    public var series: Int
    public var seriesName: String
    /// The analysed slice, 0-based.
    public var z: Int
    public var depth: Int
    public var width: Int
    public var height: Int
    /// µm per pixel (square pixels).
    public var pixelSizeMicrons: Double
    public var presetName: String
    /// The parameters the spots were detected and classified with.
    public var parameters: PunctaParameters
    public var segmentation: SegmentationParameters
    public var roles: ChannelRoles
    public var cellOrigin: CellOrigin
    public var cells: [CellRecord]
    /// Cell by cell in `cells` order (each cell's spots in ImageJ's maxima order).
    public var spots: [Spot]
    /// SD of the whole DoG image and the Find Maxima prominence used (peakNstd × SD, macro rounding).
    public var dogStandardDeviation: Double
    public var prominence: Double
    public var edits: EditSummary
    /// Per analysed channel (index): percentage of pixels at the channel's maximum value (saturated).
    public var saturation: [Int: Double]
    public var focus: FocusInfo?
    public var odakVersion: String
    /// When the analysis was made (whole seconds).
    public var date: Date
    /// The high-water mark (see `highestCellID`); 0 while it equals the highest current number, so analyses that
    /// differ only in how the mark was reached compare equal.
    private var cellIDMark = 0

    /// The highest cell number this analysis has used, deleted cells included (owner ruling M12): a new cell gets
    /// the next one, so a number is never reused within the analysis. Saved in the sidecar (optional; an older
    /// sidecar's analysis starts at its highest current number). Undo restores the older value with the analysis.
    public var highestCellID: Int {
        get { max(cellIDMark, cells.map(\.id).max() ?? 0) }
        set { cellIDMark = newValue > (cells.map(\.id).max() ?? 0) ? newValue : 0 }
    }

    public init(series: Int, seriesName: String, z: Int, depth: Int, width: Int, height: Int,
                pixelSizeMicrons: Double, presetName: String, parameters: PunctaParameters,
                segmentation: SegmentationParameters, roles: ChannelRoles, cellOrigin: CellOrigin,
                cells: [CellRecord], spots: [Spot], dogStandardDeviation: Double, prominence: Double,
                edits: EditSummary = EditSummary(), saturation: [Int: Double] = [:], focus: FocusInfo? = nil,
                odakVersion: String = LIFKit.version, date: Date = SeriesAnalysis.now()) {
        self.series = series
        self.seriesName = seriesName
        self.z = z
        self.depth = depth
        self.width = width
        self.height = height
        self.pixelSizeMicrons = pixelSizeMicrons
        self.presetName = presetName
        self.parameters = parameters
        self.segmentation = segmentation
        self.roles = roles
        self.cellOrigin = cellOrigin
        self.cells = cells
        self.spots = spots
        self.dogStandardDeviation = dogStandardDeviation
        self.prominence = prominence
        self.edits = edits
        self.saturation = saturation
        self.focus = focus
        self.odakVersion = odakVersion
        self.date = date
    }

    /// Now, truncated to whole seconds (so a saved record reads back equal).
    public static func now() -> Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    // MARK: Derived values

    /// Yellow, red-only and black spots of one cell (or of all cells with nil).
    public func counts(cell: Int? = nil) -> (yellow: Int, red: Int, black: Int) {
        var y = 0, r = 0, b = 0
        for spot in spots where cell == nil || spot.cell == cell {
            switch spot.cls {
            case .yellow: y += 1
            case .red: r += 1
            case .black: b += 1
            }
        }
        return (y, r, b)
    }

    /// Counts per cell id, in one pass.
    public var countsByCell: [Int: (yellow: Int, red: Int, black: Int)] {
        var out: [Int: (yellow: Int, red: Int, black: Int)] = [:]
        for cell in cells { out[cell.id] = (0, 0, 0) }
        for spot in spots {
            var c = out[spot.cell] ?? (0, 0, 0)
            switch spot.cls {
            case .yellow: c.yellow += 1
            case .red: c.red += 1
            case .black: c.black += 1
            }
            out[spot.cell] = c
        }
        return out
    }

    /// The cells as masks (each proportional to its bounding box), in `cells` order.
    public func cellMasks() -> [CellMask] { cells.map { $0.mask(width: width, height: height) } }

    public func cell(_ id: Int) -> CellRecord? { cells.first { $0.id == id } }

    /// The cell's red minimum (mean + redMinimumSD × SD of the median-filtered mRFP inside it), exactly as the
    /// classification uses it.
    public func redMinimum(cell id: Int) -> Double? {
        cell(id).map { Puncta.redMinimum($0.redStatistics, parameters: parameters) }
    }

    /// Area of a cell in µm².
    public func areaMicrons2(_ cell: CellRecord) -> Double {
        Double(cell.area) * pixelSizeMicrons * pixelSizeMicrons
    }

    /// The spots classified again with `parameters`' red/green threshold and dim-spot cutoff (step 6 only; cheap).
    /// Equal to a full run with these parameters. Spot size and spot sensitivity must be unchanged (they decide
    /// which spots exist): otherwise `AnalysisError.needsRedetection`. Out-of-range values throw
    /// `AnalysisError.invalidParameter`.
    public func reclassified(with parameters: PunctaParameters) throws -> SeriesAnalysis {
        let p: PunctaParameters
        do {
            p = try parameters.validated()
        } catch let error as PunctaError {
            throw AnalysisError(error)
        }
        guard p.spotSizeMicrons == self.parameters.spotSizeMicrons, p.peakNstd == self.parameters.peakNstd else {
            throw AnalysisError.needsRedetection
        }
        var stats: [Int: IJStatistics] = [:]
        for cell in cells { stats[cell.id] = cell.redStatistics }
        var out = self
        out.parameters = p
        out.spots = spots.map { spot in
            var s = spot
            if let st = stats[spot.cell] {
                s.cls = Puncta.classify(red: spot.red, green: spot.green, redMinimum: Puncta.redMinimum(st, parameters: p),
                                        rThresh: p.rThresh)
            }
            return s
        }
        return out
    }

    // MARK: Codable (lossy where safe)

    private enum CodingKeys: String, CodingKey {
        case formatVersion, series, seriesName, z, depth, width, height, pixelSizeMicrons, presetName, parameters,
             segmentation, roles, cellOrigin, cells, spots, dogStandardDeviation, prominence, edits, saturation, focus,
             odakVersion, date, highestCellID
    }

    /// Cells, spots, slice and image size are required and must be consistent (a cell inside the image, every spot
    /// in a listed cell); anything else falls back to a default. A record of a newer format is refused.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let version = try? c.decodeIfPresent(Int.self, forKey: .formatVersion), version > Self.formatVersion {
            throw DecodingError.dataCorruptedError(forKey: .formatVersion, in: c,
                                                   debugDescription: "newer analysis format \(version)")
        }
        let z = try c.decode(Int.self, forKey: .z)
        let width = try c.decode(Int.self, forKey: .width)
        let height = try c.decode(Int.self, forKey: .height)
        let cells = try c.decode([CellRecord].self, forKey: .cells)
        let spots = try c.decode([Spot].self, forKey: .spots)
        guard z >= 0, width > 0, height > 0, cells.allSatisfy({ $0.fits(width: width, height: height) }),
              Set(cells.map(\.id)).count == cells.count else {
            throw DecodingError.dataCorruptedError(forKey: .cells, in: c, debugDescription: "cells don't fit the image")
        }
        let ids = Set(cells.map(\.id))
        guard spots.allSatisfy({ ids.contains($0.cell) && $0.x >= 0 && $0.y >= 0 && $0.x < width && $0.y < height })
        else {
            throw DecodingError.dataCorruptedError(forKey: .spots, in: c, debugDescription: "spots outside the cells")
        }
        self.z = z
        self.width = width
        self.height = height
        self.cells = cells
        self.spots = spots
        series = (try? c.decodeIfPresent(Int.self, forKey: .series)) ?? 0
        seriesName = (try? c.decodeIfPresent(String.self, forKey: .seriesName)) ?? ""
        depth = max(1, (try? c.decodeIfPresent(Int.self, forKey: .depth)) ?? 1)
        pixelSizeMicrons = (try? c.decodeIfPresent(Double.self, forKey: .pixelSizeMicrons)) ?? 1
        presetName = (try? c.decodeIfPresent(String.self, forKey: .presetName)) ?? ""
        parameters = (try? c.decodeIfPresent(PunctaParameters.self, forKey: .parameters)) ?? PunctaParameters()
        segmentation = (try? c.decodeIfPresent(SegmentationParameters.self, forKey: .segmentation))
            ?? SegmentationParameters()
        roles = (try? c.decodeIfPresent(ChannelRoles.self, forKey: .roles)) ?? ChannelRoles()
        cellOrigin = (try? c.decodeIfPresent(CellOrigin.self, forKey: .cellOrigin)) ?? .nuclei
        dogStandardDeviation = (try? c.decodeIfPresent(Double.self, forKey: .dogStandardDeviation)) ?? 0
        prominence = (try? c.decodeIfPresent(Double.self, forKey: .prominence)) ?? 0
        edits = (try? c.decodeIfPresent(EditSummary.self, forKey: .edits)) ?? EditSummary()
        saturation = (try? c.decodeIfPresent([Int: Double].self, forKey: .saturation)) ?? [:]
        focus = (try? c.decodeIfPresent(FocusInfo.self, forKey: .focus)) ?? nil
        odakVersion = (try? c.decodeIfPresent(String.self, forKey: .odakVersion)) ?? ""
        let dateText = (try? c.decodeIfPresent(String.self, forKey: .date)) ?? nil
        date = dateText.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date(timeIntervalSince1970: 0)
        highestCellID = (try? c.decodeIfPresent(Int.self, forKey: .highestCellID)) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.formatVersion, forKey: .formatVersion)
        try c.encode(series, forKey: .series)
        try c.encode(seriesName, forKey: .seriesName)
        try c.encode(z, forKey: .z)
        try c.encode(depth, forKey: .depth)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(pixelSizeMicrons, forKey: .pixelSizeMicrons)
        try c.encode(presetName, forKey: .presetName)
        try c.encode(parameters, forKey: .parameters)
        try c.encode(segmentation, forKey: .segmentation)
        try c.encode(roles, forKey: .roles)
        try c.encode(cellOrigin, forKey: .cellOrigin)
        try c.encode(cells, forKey: .cells)
        try c.encode(spots, forKey: .spots)
        try c.encode(dogStandardDeviation, forKey: .dogStandardDeviation)
        try c.encode(prominence, forKey: .prominence)
        try c.encode(edits, forKey: .edits)
        try c.encode(saturation, forKey: .saturation)
        try c.encodeIfPresent(focus, forKey: .focus)
        try c.encode(odakVersion, forKey: .odakVersion)
        try c.encode(ISO8601DateFormatter().string(from: date), forKey: .date)
        try c.encode(highestCellID, forKey: .highestCellID)
    }
}

/// Something about an analysis' input or result the user should know (the AnalysisStates board).
public enum AnalysisWarning: Sendable, Equatable {
    /// No cells were found or marked.
    case noCells
    /// Cells, but no punctum in any of them.
    case noPuncta
    /// An analysed channel has saturated pixels (≥ `AnalysisWarning.saturationLimit` %).
    case saturated(channel: Int, percent: Double)
    /// The slice is much less sharp than the best one of the stack (score < `focusLimit` of the best).
    case outOfFocus(relative: Double, bestZ: Int)

    /// Saturation from this percentage on is reported.
    public static let saturationLimit = 0.1
    /// A slice whose focus score is below this fraction of the stack's best is reported.
    public static let focusLimit = 0.5

    /// English sentence (agents).
    public var message: String {
        switch self {
        case .noCells:
            return "There are no cells: no nucleus passed the size and border filters, or none was marked. Mark cells "
                + "by hand, or check the nuclear channel and the nucleus diameter."
        case .noPuncta:
            return "No puncta were found in the cells."
        case let .saturated(channel, percent):
            return "Channel \(channel) has \(MethodsText.number(percent, maxDecimals: 2)) % saturated pixels; "
                + "saturated puncta merge and their red/green ratio flattens, so counts may be underestimated."
        case let .outOfFocus(relative, bestZ):
            return "This slice looks out of focus (mRFP focus score \(Int((relative * 100).rounded())) % of the "
                + "stack's best); slice \(bestZ) (0-based) is sharpest."
        }
    }
}

public extension SeriesAnalysis {
    /// The warnings for this analysis, most important first.
    var warnings: [AnalysisWarning] {
        var out: [AnalysisWarning] = []
        if cells.isEmpty {
            out.append(.noCells)
        } else if spots.isEmpty {
            out.append(.noPuncta)
        }
        for channel in saturation.keys.sorted() {
            if let percent = saturation[channel], percent >= AnalysisWarning.saturationLimit {
                out.append(.saturated(channel: channel, percent: percent))
            }
        }
        if let focus, focus.bestZ != z, focus.relative < AnalysisWarning.focusLimit {
            out.append(.outOfFocus(relative: focus.relative, bestZ: focus.bestZ))
        }
        return out
    }
}
