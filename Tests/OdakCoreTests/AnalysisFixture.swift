import Foundation
import XCTest
import LIFKit
import LIFAnalysis
@testable import OdakCore

/// A synthetic tandem-LC3 .lif for the analysis tests: `SyntheticLC3` images written as series 0 with channels
/// 0 "DAPI" (nuclei), 1 "GFP", 2 "mRFP" (12-bit), square pixels, `depth` slices. Slice `sharpSlice` holds the
/// fixture; the other slices hold it at a quarter of its values (blurred focus stand-in: a 16× lower Laplacian
/// variance).
enum AnalysisFixture {
    static let defaultName = "rfp gfp lc3 2"

    struct Written {
        let url: URL
        let lc3: SyntheticLC3.Fixture
        let sharpSlice: Int
    }

    static func write(to url: URL, seed: UInt64 = 7, cells: Int = 4, spots: Int = 6, width: Int = 192,
                      height: Int = 160, pixelSize: Double = 0.5, depth: Int = 3, sharpSlice: Int = 1,
                      name: String = defaultName, luts: [String] = ["DAPI", "GFP", "mRFP"],
                      extra: [SyntheticLIFFile.Series] = []) throws -> Written {
        let f = SyntheticLC3.make(seed: seed, cells: cells, spots: spots, width: width, height: height,
                                  pixelSizeMicrons: pixelSize)
        var series = SyntheticLIFFile.Series(name: name, width: width, height: height, channels: luts.count,
                                             depth: depth, bits: 12, luts: luts)
        series.pixelSizeMicrons = pixelSize
        series.pixels = { c, z, x, y in
            let image = c == 0 ? f.nuclei : c == 1 ? f.green : f.red
            let v = Int(image[x, y])
            return z == sharpSlice ? v : v / 4
        }
        try SyntheticLIFFile.write([series] + extra, to: url)
        return Written(url: url, lc3: f, sharpSlice: sharpSlice)
    }

    /// The preset matching the fixture's scale (spot σ₁ = 1 px at 0.5 µm/px).
    static let preset = AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: 0.5))

    /// An analysis holding the fixture's ground-truth cells (no spots), to count with `.existing` cells.
    static func truthBase(_ w: Written, z: Int? = nil, parameters: PunctaParameters = AnalysisFixture.preset.puncta) -> SeriesAnalysis {
        let f = w.lc3
        let zero = IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0)
        return SeriesAnalysis(series: 0, seriesName: defaultName, z: z ?? w.sharpSlice, depth: 3, width: f.width,
                              height: f.height, pixelSizeMicrons: f.pixelSizeMicrons, presetName: preset.name,
                              parameters: parameters, segmentation: preset.segmentation,
                              roles: ChannelRoles(nuclei: 0, red: 2, green: 1), cellOrigin: .manual,
                              cells: f.cells.map { CellRecord($0, redStatistics: zero) }, spots: [],
                              dogStandardDeviation: 0, prominence: 0)
    }

    /// Detection run directly on the fixture's images (the expected result of a run on the sharp slice).
    static func expected(_ w: Written, cells: [CellMask]? = nil, pixelSize: Double,
                         parameters: PunctaParameters = AnalysisFixture.preset.puncta) throws -> DetectedSpots {
        try Puncta.detect(red: w.lc3.red, green: w.lc3.green, cells: cells ?? w.lc3.cells, pixelWidthMicrons: pixelSize,
                          pixelHeightMicrons: pixelSize, z: w.sharpSlice, parameters: parameters, isCancelled: { false })
    }

    /// Intersection over union of two masks of the same image.
    static func iou(_ a: CellMask, _ b: CellMask) -> Double {
        let x0 = min(a.bounds.minX, b.bounds.minX), x1 = max(a.bounds.maxX, b.bounds.maxX)
        let y0 = min(a.bounds.minY, b.bounds.minY), y1 = max(a.bounds.maxY, b.bounds.maxY)
        var inter = 0, union = 0
        guard x0 < x1, y0 < y1 else { return 0 }
        for y in y0..<y1 {
            for x in x0..<x1 {
                let ia = a.contains(x: x, y: y), ib = b.contains(x: x, y: y)
                if ia && ib { inter += 1 }
                if ia || ib { union += 1 }
            }
        }
        return union == 0 ? 0 : Double(inter) / Double(union)
    }
}

/// Holds an analysis worker in its first progress call until the test opens the gate (deterministic mid-run
/// changes). The worker blocks a thread; the test waits for arrival off the main actor.
final class ProgressGate: @unchecked Sendable {
    private let arrived = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var used = false

    var callback: @Sendable (AnalysisProgress) -> Void {
        { [self] _ in
            lock.lock()
            let first = !used
            used = true
            lock.unlock()
            guard first else { return }
            arrived.signal()
            gate.wait()
        }
    }

    func waitForArrival() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.arrived.wait()
                c.resume()
            }
        }
    }

    func open() { gate.signal() }
}
