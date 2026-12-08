import Foundation
import LIFKit
import LIFAnalysis

/// Which Z slice a series is analysed on (v1.1 analyses one slice; batch chooses per series).
public enum SlicePolicy: String, Sendable, Codable, CaseIterable {
    /// The slice the series is shown on (the middle slice for a series not shown).
    case current
    /// Slice ⌈n/2⌉ in 1-based numbering (4 of 8).
    case middle
    /// The slice whose raw mRFP plane has the highest variance of the Laplacian.
    case bestFocus

    /// The middle slice, 0-based: ⌈depth/2⌉ − 1 (depth 8 → 3, i.e. "4 / 8"; depth 5 → 2; depth 1 → 0).
    public static func middleSlice(depth: Int) -> Int { max(0, (depth + 1) / 2 - 1) }

    /// Variance of the Laplacian (4-neighbour kernel [0 1 0; 1 −4 1; 0 1 0]) over the interior pixels: a focus
    /// score (higher is sharper). 0 for images smaller than 3 × 3.
    public static func focusScore(_ image: Image2D<Float>) -> Double {
        let w = image.width, h = image.height
        guard w >= 3, h >= 3 else { return 0 }
        var sum = 0.0, sum2 = 0.0
        image.pixels.withUnsafeBufferPointer { (p: UnsafeBufferPointer<Float>) -> Void in
            for y in 1..<(h - 1) {
                let row = y * w
                for x in 1..<(w - 1) {
                    let i = row + x
                    let horizontal: Double = Double(p[i - 1]) + Double(p[i + 1])
                    let vertical: Double = Double(p[i - w]) + Double(p[i + w])
                    let centre: Double = 4 * Double(p[i])
                    let l: Double = horizontal + vertical - centre
                    sum += l
                    sum2 += l * l
                }
            }
        }
        let n = Double((w - 2) * (h - 2))
        let mean = sum / n
        return max(0, sum2 / n - mean * mean)
    }

    /// The focus score of every slice of one channel (raw values). Blocking (reads every plane): call off the main
    /// actor. Returns nil when `isCancelled` stops it.
    public static func focusScores(_ file: LIFFile, series: Int, channel: Int,
                                   isCancelled: () -> Bool = { false }) throws -> [Double]? {
        HeavyWorkProbe.note("focus scores")
        guard file.series.indices.contains(series) else { throw LIFError.outOfRange("series \(series)") }
        var scores: [Double] = []
        for z in 0..<file.series[series].depth {
            if isCancelled() { return nil }
            let plane = try file.plane(series: series, channel: channel, z: z)
            scores.append(focusScore(AnalysisPlanes.image(plane)))
        }
        return scores
    }

    /// The 0-based index of the highest score (the first on ties), or 0 for none.
    public static func best(_ scores: [Double]) -> Int {
        var best = 0
        for (i, s) in scores.enumerated() where s > scores[best] { best = i }
        return best
    }
}

/// Raw planes as analysis images.
public enum AnalysisPlanes {
    /// The plane's raw samples as floats (any bit depth, planar or pixel-interleaved): the same values as
    /// `Image2D(plane:)`, read in one pass over the bytes.
    public static func image(_ plane: LIFPlane) -> Image2D<Float> {
        let w = plane.width, h = plane.height, bps = plane.bytesPerSample
        let stride = plane.pixelStride, rowBytes = plane.rowBytes
        var out = [Float](repeating: 0, count: w * h)
        plane.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h {
                    let row = y * rowBytes, base = y * w
                    for x in 0..<w {
                        let o = row + x * stride
                        guard o >= 0, o + bps <= raw.count else { continue }
                        var v = 0
                        for i in 0..<bps { v |= Int(raw[o + i]) << (8 * i) }
                        dst[base + x] = Float(v)
                    }
                }
            }
        }
        return Image2D(width: w, height: h, pixels: out)
    }

    /// Percentage (0–100) of the plane's pixels at or above the largest value of `bitDepth` bits (saturated).
    public static func saturationPercent(_ image: Image2D<Float>, bitDepth: Int) -> Double {
        guard !image.pixels.isEmpty else { return 0 }
        let top = Float((1 << min(max(bitDepth, 1), 16)) - 1)
        var n = 0
        for v in image.pixels where v >= top { n += 1 }
        return Double(n) * 100 / Double(image.pixels.count)
    }
}
