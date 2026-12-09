import Foundation
import XCTest
import LIFAnalysis

/// Release budget: 1024² nuclei + cytoplasm + cells < 400 ms, asserted on macOS release builds
/// (`swift test -c release --filter SegmentationPerformanceTests`); debug builds run short 256² versions.
final class SegmentationPerformanceTests: XCTestCase {
    #if DEBUG
    private let size = 256
    #else
    private let size = 1024
    #endif

    /// The app's path: 16-bit samples as CellProfiler loads them (÷ 65535, float32 intermediates).
    private static let appScale = IntensityScale.bioFormats(bytesPerSample: 2)

    private func bestOfThree(_ scene: SyntheticCells, scale: IntensityScale = appScale)
        -> (seconds: Double, nuclei: [CellMask], cells: [CellMask]) {
        let p = SegmentationParameters()
        var best = Double.infinity
        var nuclei = [CellMask](), cells = [CellMask]()
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let n = Segmentation.nuclei(scene.dapi, pixelSizeMicrons: scene.pixelSizeMicrons, p, scale: scale,
                                        isCancelled: { false })
            let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: scale, green: scene.green,
                                                        greenScale: scale)
            let c = Segmentation.cells(nuclei: n, cytoplasm: cytoplasm, p)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            nuclei = n.nuclei
            cells = c.cells
        }
        return (best, nuclei, cells)
    }

    /// Typical 40× sampling (0.25 µm/px, ~49 cells in 1024²).
    func testTypicalScenePerformance() {
        let scene = SyntheticCells.tiled(seed: 21, width: size, height: size, scale: 2)
        let run = bestOfThree(scene)
        print("segmentation \(size)² at 0.25 µm/px: \(run.cells.count) cells, best of 3: \(Int(run.seconds * 1000)) ms")
        XCTAssertGreaterThan(run.cells.count, scene.cells.count / 2)
        #if os(macOS) && !DEBUG
        XCTAssertLessThan(run.seconds, 0.4, "1024² nuclei + cells took \(run.seconds) s")
        #endif
    }

    /// Dense packing (0.5 µm/px, 225 cells in 1024²): time budget and mask memory (bounding-box masks).
    func testDenseScenePerformanceAndMemory() {
        let scene = SyntheticCells.tiled(seed: 21, width: size, height: size)
        let run = bestOfThree(scene)
        let bytes = (run.nuclei + run.cells).reduce(0) { $0 + $1.localBits.count }
        print("segmentation \(size)² dense: \(run.cells.count) cells, best of 3: \(Int(run.seconds * 1000)) ms, "
              + "mask storage \(bytes / 1024) KiB")
        // For comparison on the same machine (not gated): the Double path without CellProfiler's float32 rounding.
        let double = bestOfThree(scene, scale: .rawDouble)
        print("segmentation \(size)² dense, Double path (comparison only): best of 3: \(Int(double.seconds * 1000)) ms")
        XCTAssertGreaterThan(run.cells.count, scene.cells.count / 2)
        // < 15 MB for 225 nuclei + cells at 1024² (image-sized masks would need 450 MB); scaled for smaller runs.
        let budget = 15_000_000 * size * size / (1024 * 1024)
        XCTAssertLessThan(bytes, budget)
        #if os(macOS) && !DEBUG
        XCTAssertEqual(run.cells.count, 225)
        XCTAssertLessThan(run.seconds, 0.4, "1024² dense nuclei + cells took \(run.seconds) s")
        #endif
    }
}
