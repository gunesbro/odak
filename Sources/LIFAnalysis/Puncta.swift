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

/// The result of `Puncta.detect` (steps 1–5). Everything `classify` needs is here, so changing `rThresh` or
/// `redMinimumSD` never re-runs detection; changing `spotSizeMicrons` or `peakNstd` does.
public struct DetectedSpots: Sendable {
    /// All maxima, cell by cell in the order of the `cells` argument, each cell's maxima in ImageJ's
    /// `getSelectionCoordinates` order; `cls` as classified with the parameters given to `detect`.
    public let spots: [Spot]
    /// Per cell id: redMinimum = mean + redMinimumSD × SD (median-filtered red inside the cell) for the
    /// parameters given to `detect`, rounded to Float for display. Cells with no pixels are absent.
    /// `classify` uses the exact `redStatisticsByCell` instead.
    public let redMinimumByCell: [Int: Float]
    /// Maxima of the same DoG and prominence found over the whole image (no ROI) that lie in no cell —
    /// puncta that no cell accounts for (a QC figure; they are not in `spots`).
    public let outsideCells: Int
    /// Per cell id: pixel count, mean and SD of the median-filtered red inside the cell (ImageJ statistics).
    public let redStatisticsByCell: [Int: IJStatistics]
    /// SD of the whole DoG image (ImageJ statistics).
    public let dogStandardDeviation: Double
    /// The Find Maxima prominence actually used: peakNstd × `dogStandardDeviation`, after the macro's
    /// number → text → number round trip (`MacroNumber.roundTrip`).
    public let prominence: Double
    /// True when `isCancelled` stopped the run; `spots` is then empty and the result must be discarded.
    public let wasCancelled: Bool

    public init(spots: [Spot], redMinimumByCell: [Int: Float], outsideCells: Int,
                redStatisticsByCell: [Int: IJStatistics], dogStandardDeviation: Double, prominence: Double,
                wasCancelled: Bool = false) {
        self.spots = spots
        self.redMinimumByCell = redMinimumByCell
        self.outsideCells = outsideCells
        self.redStatisticsByCell = redStatisticsByCell
        self.dogStandardDeviation = dogStandardDeviation
        self.prominence = prominence
        self.wasCancelled = wasCancelled
    }

    static let cancelled = DetectedSpots(spots: [], redMinimumByCell: [:], outsideCells: 0, redStatisticsByCell: [:],
                                         dogStandardDeviation: 0, prominence: 0, wasCancelled: true)
}

/// Puncta detection and classification, ported from the auto-QC counter macro (autoQC_counter.ijm @ 3af7b6a,
/// Singh, Ball & Ganley 2020; MIT licence) with ImageJ 1.54f's filters (see `RankFilter`, `GaussianBlur`,
/// `MaximumFinder`, `IJStatistics`, `MacroNumber`).
public enum Puncta {
    /// Steps 1–5 of the spec (median r=1 on both channels, DoG on red, whole-image SD, per-cell maxima,
    /// per-cell redMinimum), plus step 6 with `parameters` so the result is complete.
    ///
    /// - Parameters:
    ///   - red, green: raw values (any bit depth), same size.
    ///   - cells: cell ROIs (image-sized masks with unique ids). A mask of another size or with no pixels yields
    ///     no spots; zero cells yield an empty result.
    ///   - pixelSizeMicrons: x = y pixel size; σ px = σ µm / pixel size (≤ 0 or non-finite: σ taken in pixels).
    ///   - isCancelled: polled between steps and every few rows; returns `wasCancelled = true` results.
    public static func detect(red: Image2D<Float>, green: Image2D<Float>, cells: [CellMask],
                              pixelSizeMicrons: Double, z: Int, parameters: PunctaParameters,
                              isCancelled: () -> Bool) -> DetectedSpots {
        precondition(red.width == green.width && red.height == green.height, "red and green must have the same size")
        // 3b: run("Median...", "radius=1") on all channels.
        guard !isCancelled(), let medianRed = RankFilter.median(red, radius: 1, isCancelled: isCancelled),
              let medianGreen = RankFilter.median(green, radius: 1, isCancelled: isCancelled),
              !isCancelled() else { return .cancelled }
        // 3c: dogFilter(redCh, spotSize, DoGmultiplier).
        guard let dog = differenceOfGaussians(medianRed, pixelSizeMicrons: pixelSizeMicrons,
                                              spotSizeMicrons: parameters.spotSizeMicrons,
                                              isCancelled: isCancelled) else { return .cancelled }
        // 3d: peakThresh = peakNstd × SD of the whole DoG image; the macro passes it as text.
        let dogStats = IJStatistics(dog)
        let prominence = MacroNumber.roundTrip(parameters.peakNstd * dogStats.standardDeviation)

        let workspace = MaximumFinder.Workspace(count: red.width * red.height)
        var spots: [Spot] = []
        var statsByCell: [Int: IJStatistics] = [:]
        var redMinimumByCell: [Int: Float] = [:]
        for cell in cells {
            if isCancelled() { return .cancelled }
            let sameSize = cell.width == red.width && cell.height == red.height
            let stats = sameSize ? IJStatistics(medianRed, mask: cell.bits) : IJStatistics(pixelCount: 0, sum: 0, sum2: 0)
            statsByCell[cell.id] = stats
            guard stats.pixelCount > 0 else { continue }
            let minimumRed = Puncta.redMinimum(stats, parameters: parameters)
            redMinimumByCell[cell.id] = Float(minimumRed)
            guard let points = MaximumFinder.findMaxima(dog, prominence: prominence, roi: cell, workspace: workspace,
                                                        isCancelled: isCancelled) else { return .cancelled }
            for p in points {
                let r = medianRed[p.x, p.y], g = medianGreen[p.x, p.y]
                spots.append(Spot(x: p.x, y: p.y, z: z, cell: cell.id, red: r, green: g,
                                  cls: classify(red: r, green: g, redMinimum: minimumRed, rThresh: parameters.rThresh)))
            }
        }
        // QC: whole-image maxima that fall in no cell.
        guard let all = MaximumFinder.findMaxima(dog, prominence: prominence, roi: nil, workspace: workspace,
                                                 isCancelled: isCancelled) else { return .cancelled }
        let outside = all.filter { p in !cells.contains { $0.contains(x: p.x, y: p.y) } }.count
        return DetectedSpots(spots: spots, redMinimumByCell: redMinimumByCell, outsideCells: outside,
                             redStatisticsByCell: statsByCell, dogStandardDeviation: dogStats.standardDeviation,
                             prominence: prominence)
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
    /// through the macro's number → text conversion), DoG = blur₁ − blur₂ (float). Nil if cancelled.
    public static func differenceOfGaussians(_ medianRed: Image2D<Float>, pixelSizeMicrons: Double,
                                             spotSizeMicrons: Double,
                                             isCancelled: () -> Bool = { false }) -> Image2D<Float>? {
        let pixel = pixelSizeMicrons.isFinite && pixelSizeMicrons > 0 ? pixelSizeMicrons : 1
        let sigma1 = MacroNumber.roundTrip(spotSizeMicrons) / pixel
        let sigma2 = MacroNumber.roundTrip(spotSizeMicrons * PunctaParameters.dogMultiplier) / pixel
        var blur1 = medianRed
        var blur2 = medianRed
        guard GaussianBlur.blur(&blur1, sigmaX: sigma1, sigmaY: sigma1, isCancelled: isCancelled),
              GaussianBlur.blur(&blur2, sigmaX: sigma2, sigmaY: sigma2, isCancelled: isCancelled) else { return nil }
        var out = blur1.pixels
        for i in 0..<out.count { out[i] -= blur2.pixels[i] }
        return Image2D(width: medianRed.width, height: medianRed.height, pixels: out)
    }
}
