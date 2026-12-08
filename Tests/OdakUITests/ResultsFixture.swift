import Foundation
import LIFKit
import LIFAnalysis
@testable import OdakCore
@testable import OdakUI

/// Synthetic analyses for the results window tests and snapshots (built in-test, no image needed): cells are
/// boxes on a 16-pixel grid, each with the asked numbers of yellow, red-only and black spots.
enum ResultsFixture {
    typealias Counts = (yellow: Int, red: Int, black: Int)

    static let date = Date(timeIntervalSince1970: 1_796_000_000)

    static func analysis(series: Int, name: String, cells: [Counts], z: Int = 3, depth: Int = 8,
                         width: Int = 128, height: Int = 128, pixelSize: Double = 1,
                         preset: String = AnalysisPreset.defaultName,
                         parameters: PunctaParameters = PunctaParameters(), edits: EditSummary = EditSummary(),
                         origin: CellOrigin = .nuclei, cellSpacing: Int = 16, cellSize: Int = 8,
                         version: String = "1.1.0", date: Date = ResultsFixture.date) -> SeriesAnalysis {
        let columns = max(1, width / cellSpacing)
        var records: [CellRecord] = []
        var spots: [Spot] = []
        for (k, c) in cells.enumerated() {
            let x0 = (k % columns) * cellSpacing, y0 = ((k / columns) * cellSpacing) % max(cellSpacing, height - cellSpacing)
            let step = max(1, cellSize / 16)
            let w = cellSize + k % 8 * step, h = cellSize + 2 + k % 5 * step
            let mask = CellMask(id: k + 1, width: width, height: height,
                                bounds: PixelRect(minX: x0, minY: y0, maxX: x0 + w, maxY: y0 + h),
                                localBits: Array(repeating: true, count: w * h))
            records.append(CellRecord(mask, redStatistics: IJStatistics(pixelCount: w * h, mean: 100,
                                                                         standardDeviation: 10)))
            var j = 0
            for (n, cls) in [(c.yellow, SpotClass.yellow), (c.red, .red), (c.black, .black)] {
                for _ in 0..<n {
                    spots.append(Spot(x: x0 + j % w, y: y0 + (j / w) % h, z: z, cell: k + 1,
                                      red: cls == .black ? 50 : 180, green: cls == .yellow ? 160 : 40, cls: cls))
                    j += 1
                }
            }
        }
        return SeriesAnalysis(series: series, seriesName: name, z: z, depth: depth, width: width, height: height,
                              pixelSizeMicrons: pixelSize, presetName: preset, parameters: parameters,
                              segmentation: SegmentationParameters(), roles: ChannelRoles(nuclei: 0, red: 2, green: 1),
                              cellOrigin: origin, cells: records, spots: spots, dogStandardDeviation: 10,
                              prominence: 20, edits: edits, odakVersion: version, date: date)
    }

    static func source(_ a: SeriesAnalysis, condition: String, file: String = "exp.lif", document: Int = 1,
                       zStep: Double? = 1) -> ResultsSource {
        ResultsSource(document: DocumentID(raw: document), fileURL: URL(fileURLWithPath: "/tmp/" + file),
                      item: AnalysedSeries(file: file, condition: condition, analysis: a), zStepMicrons: zStep)
    }

    /// Deterministic pseudo-random counts around a mean.
    static func counts(_ n: Int, yellow: Int, red: Int, seed: Int) -> [Counts] {
        var state = UInt64(truncatingIfNeeded: seed &* 7919 &+ 17)
        func next(_ spread: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(2 * spread + 1)) - spread
        }
        return (0..<n).map { _ in (max(0, yellow + next(6)), max(0, red + next(7)), max(0, next(2) + 1)) }
    }

    /// The board's experiment: Control, Bafilomycin and Torin1, two series each (22, 20 and 23 cells), in
    /// "20261201_sample experiment.lif".
    static let boardFile = "20261201_sample experiment.lif"

    static func boardSources() -> [ResultsSource] {
        var edits = EditSummary()
        edits.deleted = 1
        edits.outlinesEdited = 1
        let specs: [(String, String, Int, Int, Int)] = [
            ("rfp gfp lc3", "Control", 12, 12, 17), ("rfp gfp lc3 1", "Control", 10, 12, 17),
            ("rfp gfp lc3 2", "Bafilomycin", 11, 21, 6), ("rfp gfp lc3 3", "Bafilomycin", 9, 21, 6),
            ("rfp gfp lc3 4", "Torin1", 12, 13, 26), ("rfp gfp lc3 5", "Torin1", 11, 13, 26),
        ]
        return specs.enumerated().map { i, spec in
            // Pixel size 0.142 µm (SP8 40x); cells of about 150 × 160 px ≈ 500 µm².
            let a = analysis(series: i, name: spec.0, cells: counts(spec.2, yellow: spec.3, red: spec.4, seed: i),
                             width: 1024, height: 1024, pixelSize: 0.142, edits: i == 0 ? edits : EditSummary(),
                             cellSpacing: 200, cellSize: 150)
            return source(a, condition: spec.1, file: boardFile)
        }
    }
}
