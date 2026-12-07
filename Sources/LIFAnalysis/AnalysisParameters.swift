/// The auto-QC counter's parameters (autoQC_counter.ijm @ 3af7b6a, "parameters" block), with its defaults.
public struct PunctaParameters: Sendable, Codable, Equatable {
    /// `spotSize`: σ of the small Gaussian of the DoG, in µm ("scaled"; px = µm / pixel size).
    public var spotSizeMicrons = 0.1
    /// `peakNstd`: Find Maxima prominence = peakNstd × SD of the whole DoG image.
    public var peakNstd = 2.0
    /// `redMinimumSD`: a spot is black when R < mean + redMinimumSD × SD of the median-filtered red in its cell.
    public var redMinimumSD = 1.0
    /// `rThresh`: a spot is red-only when R > G × rThresh (strict), otherwise yellow.
    public var rThresh = 2.0
    /// `DoGmultiplier`: σ of the large Gaussian = spotSize × 5 (fixed in the macro).
    public static let dogMultiplier = 5.0

    public init(spotSizeMicrons: Double = 0.1, peakNstd: Double = 2.0, redMinimumSD: Double = 1.0,
                rThresh: Double = 2.0) {
        self.spotSizeMicrons = spotSizeMicrons
        self.peakNstd = peakNstd
        self.redMinimumSD = redMinimumSD
        self.rThresh = rThresh
    }

    /// Lossy decoding: a missing key keeps its default, so presets and sidecars stay readable across versions.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PunctaParameters()
        spotSizeMicrons = (try? c.decodeIfPresent(Double.self, forKey: .spotSizeMicrons)) ?? d.spotSizeMicrons
        peakNstd = (try? c.decodeIfPresent(Double.self, forKey: .peakNstd)) ?? d.peakNstd
        redMinimumSD = (try? c.decodeIfPresent(Double.self, forKey: .redMinimumSD)) ?? d.redMinimumSD
        rThresh = (try? c.decodeIfPresent(Double.self, forKey: .rThresh)) ?? d.rThresh
    }

    private enum CodingKeys: String, CodingKey { case spotSizeMicrons, peakNstd, redMinimumSD, rThresh }
}
