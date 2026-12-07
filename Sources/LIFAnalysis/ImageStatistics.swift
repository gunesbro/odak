/// Mean and standard deviation as ImageJ's `getStatistics(area, mean, min, max, std)` computes them.
///
/// Ported from ImageJ 1.54f `ij/process/FloatStatistics.java` `getStatistics` (l. 49–118: double sums of v and v²
/// over the ROI rectangle in row-major order, pixels outside the mask skipped) and `ij/process/ImageStatistics.java`
/// `calculateStdDev` (l. 144: sd = √((n·Σv² − (Σv)²) / n / (n − 1)), 0 when that is ≤ 0). For 8- and 16-bit images
/// ImageJ uses `ByteStatistics`/`ShortStatistics`, which form the same sums from the histogram; for integer values the
/// double sums are exact either way, so the results are identical.
public struct IJStatistics: Sendable, Codable, Equatable {
    public let pixelCount: Int
    /// Σv / n (0 when n = 0, where ImageJ would give NaN).
    public let mean: Double
    /// Sample standard deviation (n − 1).
    public let standardDeviation: Double

    public init(pixelCount: Int, mean: Double, standardDeviation: Double) {
        self.pixelCount = pixelCount
        self.mean = mean
        self.standardDeviation = standardDeviation
    }

    /// Statistics of the whole image, or of the pixels where `mask` is set (row-major, image-sized).
    /// Non-finite values are skipped, as FloatStatistics' range test does.
    public init(_ image: Image2D<Float>, mask: [Bool]? = nil) {
        var n = 0
        var sum = 0.0, sum2 = 0.0
        image.pixels.withUnsafeBufferPointer { px in
            if let mask = mask, mask.count == px.count {
                for i in 0..<px.count where mask[i] {
                    let v = Double(px[i])
                    guard v.isFinite else { continue }
                    n += 1; sum += v; sum2 += v * v
                }
            } else if mask == nil {
                for i in 0..<px.count {
                    let v = Double(px[i])
                    guard v.isFinite else { continue }
                    n += 1; sum += v; sum2 += v * v
                }
            }
        }
        self.init(pixelCount: n, sum: sum, sum2: sum2)
    }

    /// Statistics of the pixels inside `cell` — ImageJ's ROI statistics: the cell's bounding rectangle row by row,
    /// pixels outside its mask skipped (same order as FloatStatistics). A cell of another image size gives n = 0.
    public init(_ image: Image2D<Float>, cell: CellMask) {
        var n = 0
        var sum = 0.0, sum2 = 0.0
        let b = cell.bounds
        if cell.width == image.width, cell.height == image.height, !b.isEmpty {
            let boxWidth = b.width
            image.pixels.withUnsafeBufferPointer { px in
                cell.localBits.withUnsafeBufferPointer { bits in
                    for y in b.minY..<b.maxY {
                        let row = y * image.width, local = (y - b.minY) * boxWidth - b.minX
                        for x in b.minX..<b.maxX where bits[local + x] {
                            let v = Double(px[row + x])
                            guard v.isFinite else { continue }
                            n += 1; sum += v; sum2 += v * v
                        }
                    }
                }
            }
        }
        self.init(pixelCount: n, sum: sum, sum2: sum2)
    }

    init(pixelCount n: Int, sum: Double, sum2: Double) {
        pixelCount = n
        mean = n > 0 ? sum / Double(n) : 0
        var sd = 0.0
        if n > 0 {
            let dn = Double(n)
            sd = (dn * sum2 - sum * sum) / dn
            sd = sd > 0 ? (sd / (dn - 1.0)).squareRoot() : 0
        }
        standardDeviation = sd
    }
}
