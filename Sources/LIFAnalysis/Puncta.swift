import Dispatch
import Foundation

/// How a punctum is classified (auto-QC counter: black / red-only / yellow).
public enum SpotClass: String, Sendable, Codable {
    /// Red and green: an autophagosome (R ≤ G × rThresh).
    case yellow
    /// Red only: an autolysosome (R > G × rThresh).
    case red
    /// Below the cell's red minimum (R < redMinimum); counted but neither red nor yellow.
    case black
}

/// One detected maximum. `x`, `y` are integer pixels; `red`/`green` the median-filtered raw values there.
public struct Spot: Sendable, Codable, Equatable {
    public let x: Int
    public let y: Int
    public let z: Int
    /// The `CellMask.id` of the cell whose ROI produced this maximum.
    public let cell: Int
    public let red: Float
    public let green: Float
    public var cls: SpotClass

    public init(x: Int, y: Int, z: Int, cell: Int, red: Float, green: Float, cls: SpotClass) {
        self.x = x
        self.y = y
        self.z = z
        self.cell = cell
        self.red = red
        self.green = green
        self.cls = cls
    }
}

/// Why `Puncta.detect` refused its input. `description` is an English sentence (MCP `isError` text).
public enum PunctaError: Error, Sendable, Equatable, CustomStringConvertible {
    case channelSizeMismatch(redWidth: Int, redHeight: Int, greenWidth: Int, greenHeight: Int)
    case nonSquarePixels(widthMicrons: Double, heightMicrons: Double)
    case invalidPixelSize(Double)
    case invalidParameter(name: String, value: Double)

    public var description: String {
        switch self {
        case let .channelSizeMismatch(rw, rh, gw, gh):
            return "The red (\(rw)×\(rh)) and green (\(gw)×\(gh)) planes have different sizes."
        case let .nonSquarePixels(w, h):
            return "Puncta analysis needs square pixels; this image has \(w) × \(h) µm pixels."
        case let .invalidPixelSize(v):
            return "The pixel size \(v) µm is not a positive finite number."
        case let .invalidParameter(name, value):
            return "The parameter \(name) = \(value) is out of range."
        }
    }
}

/// The result of `Puncta.detect` (steps 1–5). Everything `classify` needs is here, so changing `rThresh` or
/// `redMinimumSD` never re-runs detection; changing `spotSizeMicrons` or `peakNstd` does (compare `parameters`).
public struct DetectedSpots: Sendable {
    /// All maxima, cell by cell in the order of the `cells` argument, each cell's maxima in ImageJ's
    /// `getSelectionCoordinates` order; `cls` as classified with `parameters`.
    public let spots: [Spot]
    /// Per cell id: redMinimum = mean + redMinimumSD × SD (median-filtered red inside the cell) for `parameters`,
    /// rounded to Float for display. Cells with no pixels are absent. For results and CSV use the exact Double
    /// `Puncta.redMinimum(redStatisticsByCell[id]!, parameters:)`.
    public let redMinimumByCell: [Int: Float]
    /// Only when `detect` was asked (`countOutsideCells: true`), else nil: maxima of the same DoG and prominence
    /// found over the whole image (no ROI) that lie in no cell — puncta no cell accounts for (not in `spots`).
    public let outsideCells: Int?
    /// Per cell id: pixel count, mean and SD of the median-filtered red inside the cell (ImageJ statistics).
    public let redStatisticsByCell: [Int: IJStatistics]
    /// SD of the whole DoG image (ImageJ statistics).
    public let dogStandardDeviation: Double
    /// The Find Maxima prominence actually used: peakNstd × `dogStandardDeviation`, after the macro's
    /// number → text → number round trip (`MacroNumber.roundTrip`).
    public let prominence: Double
    /// The inputs this result was computed with (to recognise stale results).
    public let parameters: PunctaParameters
    public let pixelSizeMicrons: Double
    public let z: Int
    /// True when `isCancelled` stopped the run; `spots` is then empty and the result must be discarded.
    public let wasCancelled: Bool
    /// Set when the input was refused (e.g. red and green of different sizes); `spots` is then empty.
    public let failure: PunctaError?

    public init(spots: [Spot], redMinimumByCell: [Int: Float], outsideCells: Int?,
                redStatisticsByCell: [Int: IJStatistics], dogStandardDeviation: Double, prominence: Double,
                parameters: PunctaParameters = PunctaParameters(), pixelSizeMicrons: Double = 0, z: Int = 0,
                wasCancelled: Bool = false, failure: PunctaError? = nil) {
        self.spots = spots
        self.redMinimumByCell = redMinimumByCell
        self.outsideCells = outsideCells
        self.redStatisticsByCell = redStatisticsByCell
        self.dogStandardDeviation = dogStandardDeviation
        self.prominence = prominence
        self.parameters = parameters
        self.pixelSizeMicrons = pixelSizeMicrons
        self.z = z
        self.wasCancelled = wasCancelled
        self.failure = failure
    }

    static func empty(_ parameters: PunctaParameters, _ pixelSize: Double, _ z: Int, cancelled: Bool,
                      failure: PunctaError? = nil) -> DetectedSpots {
        DetectedSpots(spots: [], redMinimumByCell: [:], outsideCells: nil, redStatisticsByCell: [:],
                      dogStandardDeviation: 0, prominence: 0, parameters: parameters, pixelSizeMicrons: pixelSize,
                      z: z, wasCancelled: cancelled, failure: failure)
    }
}

/// Shared state of the parallel per-cell stage. Each worker index owns one workspace and writes only the result
/// slots of the cells it is given, so there is no data race; the box only hides the unsafe pointers from Sendable
/// checking.
private final class CellStage: @unchecked Sendable {
    let dog: Image2D<Float>
    let medianRed: Image2D<Float>
    let cells: [CellMask]
    let prominence: Double
    let workspaces: [MaximumFinder.Workspace]
    var stats: [IJStatistics]
    var points: [[MaximumFinder.Point]]

    init(dog: Image2D<Float>, medianRed: Image2D<Float>, cells: [CellMask], prominence: Double, workers: Int) {
        self.dog = dog
        self.medianRed = medianRed
        self.cells = cells
        self.prominence = prominence
        workspaces = (0..<workers).map { _ in MaximumFinder.Workspace(count: dog.width * dog.height) }
        stats = [IJStatistics](repeating: IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0), count: cells.count)
        points = [[MaximumFinder.Point]](repeating: [], count: cells.count)
    }

    /// Cells `start..<end`, worker `w` taking every `workers`-th one.
    func run(start: Int, end: Int) {
        let workers = workspaces.count
        stats.withUnsafeMutableBufferPointer { stats in
            points.withUnsafeMutableBufferPointer { points in
                let box = Slots(stats: stats, points: points)
                DispatchQueue.concurrentPerform(iterations: min(workers, end - start)) { w in
                    var i = start + w
                    while i < end {
                        let cell = self.cells[i]
                        let s = IJStatistics(self.medianRed, cell: cell)
                        box.stats[i] = s
                        if s.pixelCount > 0 {
                            box.points[i] = MaximumFinder.findMaxima(self.dog, prominence: self.prominence, roi: cell,
                                                                     workspace: self.workspaces[w],
                                                                     isCancelled: { false }) ?? []
                        }
                        i += workers
                    }
                }
            }
        }
    }

    private struct Slots: @unchecked Sendable {
        let stats: UnsafeMutableBufferPointer<IJStatistics>
        let points: UnsafeMutableBufferPointer<[MaximumFinder.Point]>
    }
}

/// Puncta detection and classification, ported from the auto-QC counter macro (autoQC_counter.ijm @ 3af7b6a,
/// Singh, Ball & Ganley 2020; MIT licence) with ImageJ 1.54f's filters (see `RankFilter`, `GaussianBlur`,
/// `MaximumFinder`, `IJStatistics`, `MacroNumber`).
public enum Puncta {
    /// Validating entry point for services: checks parameters (`PunctaParameters.validated()`), pixel size (finite,
    /// > 0, square: x == y) and channel sizes, then runs `detect`.
    public static func detect(red: Image2D<Float>, green: Image2D<Float>, cells: [CellMask],
                              pixelWidthMicrons: Double, pixelHeightMicrons: Double, z: Int,
                              parameters: PunctaParameters, countOutsideCells: Bool = false,
                              isCancelled: () -> Bool) throws -> DetectedSpots {
        let p = try parameters.validated()
        for v in [pixelWidthMicrons, pixelHeightMicrons] where !(v.isFinite && v > 0) {
            throw PunctaError.invalidPixelSize(v)
        }
        guard pixelWidthMicrons == pixelHeightMicrons else {
            throw PunctaError.nonSquarePixels(widthMicrons: pixelWidthMicrons, heightMicrons: pixelHeightMicrons)
        }
        let d = detect(red: red, green: green, cells: cells, pixelSizeMicrons: pixelWidthMicrons, z: z, parameters: p,
                       countOutsideCells: countOutsideCells, isCancelled: isCancelled)
        if let failure = d.failure { throw failure }
        return d
    }

    /// Steps 1–5 of the spec (median r=1 on both channels, DoG on red, whole-image SD, per-cell maxima,
    /// per-cell redMinimum), plus step 6 with `parameters` so the result is complete.
    ///
    /// - Parameters:
    ///   - red, green: raw values (any bit depth). Different sizes → an empty result with `failure` set.
    ///   - cells: cell ROIs (unique ids). A mask of another image size or with no pixels yields no spots; zero
    ///     cells yield an empty result.
    ///   - pixelSizeMicrons: x = y pixel size; σ px = σ µm / pixel size (≤ 0 or non-finite: σ taken in pixels).
    ///     Services should use the validating overload, which refuses non-square pixels.
    ///   - countOutsideCells: also count whole-image maxima outside every cell (`outsideCells`; one extra pass).
    ///   - isCancelled: polled on the calling thread between stages and between batches of cells; a cancelled run
    ///     returns `wasCancelled = true`. Per-cell Find Maxima runs concurrently; results are deterministic.
    public static func detect(red: Image2D<Float>, green: Image2D<Float>, cells: [CellMask],
                              pixelSizeMicrons: Double, z: Int, parameters: PunctaParameters,
                              countOutsideCells: Bool = false, isCancelled: () -> Bool) -> DetectedSpots {
        guard red.width == green.width && red.height == green.height else {
            return .empty(parameters, pixelSizeMicrons, z, cancelled: false,
                          failure: .channelSizeMismatch(redWidth: red.width, redHeight: red.height,
                                                        greenWidth: green.width, greenHeight: green.height))
        }
        let cancelled = DetectedSpots.empty(parameters, pixelSizeMicrons, z, cancelled: true)
        // 3b: run("Median...", "radius=1") on all channels (both in parallel).
        if isCancelled() { return cancelled }
        let medians = Pair<Image2D<Float>>()
        DispatchQueue.concurrentPerform(iterations: 2) { k in
            let source = k == 0 ? red : green
            medians.set(k, RankFilter.median(source, radius: 1) ?? source)
        }
        let medianRed = medians.values[0]!, medianGreen = medians.values[1]!
        // 3c: dogFilter(redCh, spotSize, DoGmultiplier).
        if isCancelled() { return cancelled }
        let dog = differenceOfGaussians(medianRed, pixelSizeMicrons: pixelSizeMicrons,
                                        spotSizeMicrons: parameters.spotSizeMicrons)
        if isCancelled() { return cancelled }
        // 3d: peakThresh = peakNstd × SD of the whole DoG image; the macro passes it as text.
        let dogStats = IJStatistics(dog)
        let prominence = MacroNumber.roundTrip(parameters.peakNstd * dogStats.standardDeviation)

        // Per cell: statistics and Find Maxima, concurrently, in batches so cancellation is polled here.
        let workers = max(1, min(cells.count, ProcessInfo.processInfo.activeProcessorCount, 8))
        let stage = CellStage(dog: dog, medianRed: medianRed, cells: cells, prominence: prominence, workers: workers)
        let batch = workers * 4
        var start = 0
        while start < cells.count {
            if isCancelled() { return cancelled }
            let end = min(start + batch, cells.count)
            stage.run(start: start, end: end)
            start = end
        }
        var spots: [Spot] = []
        var statsByCell: [Int: IJStatistics] = [:]
        var redMinimumByCell: [Int: Float] = [:]
        for (i, cell) in cells.enumerated() {
            let stats = stage.stats[i]
            statsByCell[cell.id] = stats
            guard stats.pixelCount > 0 else { continue }
            let minimumRed = Puncta.redMinimum(stats, parameters: parameters)
            redMinimumByCell[cell.id] = Float(minimumRed)
            for p in stage.points[i] {
                let r = medianRed[p.x, p.y], g = medianGreen[p.x, p.y]
                spots.append(Spot(x: p.x, y: p.y, z: z, cell: cell.id, red: r, green: g,
                                  cls: classify(red: r, green: g, redMinimum: minimumRed, rThresh: parameters.rThresh)))
            }
        }
        var outside: Int?
        if countOutsideCells {
            if isCancelled() { return cancelled }
            // One label map, then one whole-image Find Maxima.
            var inCell = [Bool](repeating: false, count: red.width * red.height)
            for cell in cells where cell.width == red.width && cell.height == red.height && !cell.bounds.isEmpty {
                let b = cell.bounds
                for y in b.minY..<b.maxY {
                    let local = (y - b.minY) * b.width - b.minX
                    for x in b.minX..<b.maxX where cell.localBits[local + x] { inCell[y * red.width + x] = true }
                }
            }
            guard let all = MaximumFinder.findMaxima(dog, prominence: prominence, roi: nil,
                                                     workspace: stage.workspaces[0], isCancelled: isCancelled)
            else { return cancelled }
            outside = all.reduce(0) { $0 + (inCell[$1.y * red.width + $1.x] ? 0 : 1) }
        }
        return DetectedSpots(spots: spots, redMinimumByCell: redMinimumByCell, outsideCells: outside,
                             redStatisticsByCell: statsByCell, dogStandardDeviation: dogStats.standardDeviation,
                             prominence: prominence, parameters: parameters, pixelSizeMicrons: pixelSizeMicrons, z: z)
    }

    /// Two result slots filled by two concurrent tasks (distinct indices; read after the join).
    private final class Pair<T>: @unchecked Sendable {
        var values: [T?] = [nil, nil]
        private let lock = NSLock()
        func set(_ i: Int, _ v: T) { lock.lock(); values[i] = v; lock.unlock() }
    }

    /// Step 6 only — cheap; called on every `rThresh` / `redMinimumSD` change. Takes no inputs beyond the
    /// detection result and the parameters (the plan's "…" needs nothing else: per-cell red mean/SD travel in
    /// `DetectedSpots.redStatisticsByCell`). Only `redMinimumSD` and `rThresh` are read; spots keep their order.
    public static func classify(_ d: DetectedSpots, parameters: PunctaParameters) -> [Spot] {
        d.spots.map { spot in
            var s = spot
            if let stats = d.redStatisticsByCell[spot.cell] {
                s.cls = classify(red: spot.red, green: spot.green, redMinimum: redMinimum(stats, parameters: parameters),
                                 rThresh: parameters.rThresh)
            }
            return s
        }
    }

    /// The macro's `redMinimum = mean + (std * redMinimumSD)` (double).
    public static func redMinimum(_ stats: IJStatistics, parameters: PunctaParameters) -> Double {
        stats.mean + (stats.standardDeviation * parameters.redMinimumSD)
    }

    /// The macro's test, in double as the macro language evaluates it: `R < redMinimum` → black;
    /// else `R > G × rThresh` → red; else yellow. (G = 0 and R ≥ redMinimum → red whenever R > 0.)
    public static func classify(red: Float, green: Float, redMinimum: Double, rThresh: Double) -> SpotClass {
        let r = Double(red), g = Double(green)
        if r < redMinimum { return .black }
        if r > g * rThresh { return .red }
        return .yellow
    }

    /// The macro's `dogFilter`: 32-bit copy, Gaussian σ₁ = spotSize and σ₂ = spotSize × 5 ("scaled"; each σ goes
    /// through the macro's number → text conversion), DoG = blur₁ − blur₂ (float). The two blurs run in parallel.
    public static func differenceOfGaussians(_ medianRed: Image2D<Float>, pixelSizeMicrons: Double,
                                             spotSizeMicrons: Double) -> Image2D<Float> {
        let pixel = pixelSizeMicrons.isFinite && pixelSizeMicrons > 0 ? pixelSizeMicrons : 1
        let sigmas = [MacroNumber.roundTrip(spotSizeMicrons) / pixel,
                      MacroNumber.roundTrip(spotSizeMicrons * PunctaParameters.dogMultiplier) / pixel]
        let blurs = Pair<Image2D<Float>>()
        DispatchQueue.concurrentPerform(iterations: 2) { k in
            var image = medianRed
            GaussianBlur.blur(&image, sigmaX: sigmas[k], sigmaY: sigmas[k])
            blurs.set(k, image)
        }
        let blur1 = blurs.values[0]!, blur2 = blurs.values[1]!
        var out = blur1.pixels
        for i in 0..<out.count { out[i] -= blur2.pixels[i] }
        return Image2D(width: medianRed.width, height: medianRed.height, pixels: out)
    }
}
