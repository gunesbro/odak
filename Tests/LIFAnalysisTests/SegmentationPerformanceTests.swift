import Foundation
import XCTest
import LIFAnalysis

/// 1024² nuclei + cytoplasm + cells must take < 400 ms in a release build (asserted on macOS only; debug builds
/// run a 256² smoke version). CI runs it in release via `.github/workflows/segmentation-perf.yml`.
final class SegmentationPerformanceTests: XCTestCase {
    func testNucleiAndCellsPerformance() {
        #if DEBUG
        let size = 256
        #else
        let size = 1024
        #endif
        let scene = SyntheticCells.tiled(seed: 21, width: size, height: size)
        let p = SegmentationParameters()
        var best = Double.infinity
        var cellCount = 0
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let nuclei = Segmentation.segmentNuclei(scene.dapi, pixelSizeMicrons: scene.pixelSizeMicrons, p,
                                                    isCancelled: { false })
            let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
            let cells = Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, p)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            best = min(best, seconds)
            cellCount = cells.count
        }
        print("segmentation \(size)²: \(cellCount) cells, best of 3: \(Int(best * 1000)) ms")
        XCTAssertGreaterThan(cellCount, scene.cells.count / 2)
        #if os(macOS) && !DEBUG
        XCTAssertLessThan(best, 0.4, "1024² nuclei + cells took \(best) s")
        #endif
    }
}
