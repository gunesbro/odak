import Foundation
import XCTest
@testable import LIFAnalysis

/// 1024² nuclei + cytoplasm + cells must take < 400 ms in a release build (asserted on macOS only; debug builds
/// run a 256² smoke version). CI runs it in release via `.github/workflows/segmentation-perf.yml`.
final class SegmentationPerformanceTests: XCTestCase {
    private func bestOfThree(_ scene: SyntheticCells) -> (seconds: Double, cells: Int) {
        let p = SegmentationParameters()
        var best = Double.infinity
        var cellCount = 0
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let nuclei = Segmentation.segmentNuclei(scene.dapi, pixelSizeMicrons: scene.pixelSizeMicrons, p,
                                                    isCancelled: { false })
            let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
            let cells = Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, p)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            cellCount = cells.count
        }
        return (best, cellCount)
    }

    /// Typical sampling (0.25 µm/px, ~64 cells in 1024²): the asserted budget.
    func testNucleiAndCellsPerformance() {
        #if DEBUG
        let size = 256
        #else
        let size = 1024
        #endif
        let scene = SyntheticCells.tiled(seed: 21, width: size, height: size, scale: 2)
        let (best, cellCount) = bestOfThree(scene)
        print("segmentation \(size)² at 0.25 µm/px: \(cellCount) cells, best of 3: \(Int(best * 1000)) ms")
        XCTAssertGreaterThan(cellCount, scene.cells.count / 2)
        #if os(macOS) && !DEBUG
        XCTAssertLessThan(best, 0.4, "1024² nuclei + cells took \(best) s")
        #endif
    }

    /// Dense packing (0.5 µm/px, ~225 cells in 1024²): reported, not asserted — each `CellMask` is image-sized,
    /// so hundreds of cells cost hundreds of MB of masks.
    func testDenseScenePerformanceReport() {
        #if DEBUG
        let size = 256
        #else
        let size = 1024
        #endif
        let scene = SyntheticCells.tiled(seed: 21, width: size, height: size)
        let (best, cellCount) = bestOfThree(scene)
        print("segmentation \(size)² dense: \(cellCount) cells, best of 3: \(Int(best * 1000)) ms")
        XCTAssertGreaterThan(cellCount, scene.cells.count / 2)
    }

    /// Prints a per-stage timing breakdown (no assertions).
    func testStageBreakdown() {
        #if DEBUG
        let size = 256
        #else
        let size = 1024
        #endif
        let scene = SyntheticCells.tiled(seed: 21, width: size, height: size)
        var clock = DispatchTime.now().uptimeNanoseconds
        var report = [String]()
        func lap(_ name: String) {
            let now = DispatchTime.now().uptimeNanoseconds
            report.append("\(name) \((now - clock) / 1_000_000) ms")
            clock = now
        }
        let width = size, height = size
        let image = SegImage(scene.dapi)
        lap("convert")
        let threshold = SegOtsu.threshold(image.pixels)
        lap("otsu")
        let smoothed = SegFilters.smoothWithMask(image, sigma: 1)
        lap("smooth σ1")
        var binary = smoothed.pixels.map { $0 >= threshold }
        binary = SegMorphology.fillHoles(binary, width: width, height: height, sizeFn: { size, _ in size < 6400 })
        lap("fill holes (binary)")
        let labels = SegLabeling.label(binary, width: width, height: height, eightConnected: true).labels
        lap("label")
        let blurred = SegFilters.cellProfilerSmooth(image, filterSize: 2.35 * 16 / 3.5)
        lap("cp smooth")
        let maxima = Segmentation.getMaxima(blurred, labels: labels, footprint: SegMorphology.diskOffsets(radius: 6.5),
                                            resizeFactor: 10.0 / 16)
        lap("maxima")
        let markers = SegLabeling.label(maxima, width: width, height: height, eightConnected: true).labels
        let ws = SegWatershed.watershed(image: image.pixels.map { 1 - $0 }, markers: markers.map { -$0 },
                                        mask: labels.map { $0 != 0 }, width: width, height: height, isCancelled: { false })
        lap("watershed")
        let filled = SegMorphology.fillLabeledHoles(ws.map { -$0 }, width: width, height: height)
        lap("fill holes (labels)")
        let (finalLabels, count) = SegLabeling.relabel(filled)
        let masks = Segmentation.masks(from: finalLabels, count: count, width: width, height: height)
        lap("relabel + \(masks.count) masks")
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        lap("cytoplasm image")
        let cyto = SegImage(cytoplasm)
        let foreground = Segmentation.foregroundMask(cyto)
        lap("foreground")
        let propagated = SegPropagation.propagate(image: cyto.pixels, labels: finalLabels, mask: foreground, width: width,
                                                  height: height, weight: 0.05, isCancelled: { false })
        lap("propagate")
        _ = SegMorphology.fillLabeledHoles(propagated, width: width, height: height, mask: propagated.map { $0 == 0 })
        lap("fill holes (cells)")
        print("segmentation stages \(size)²: " + report.joined(separator: ", "))
        let bg = binary.map { !$0 }
        lap("bg map")
        _ = SegLabeling.label(bg, width: width, height: height, eightConnected: false)
        lap("label bg 4")
        _ = SegLabeling.label(bg, width: width, height: height, eightConnected: true)
        lap("label bg 8")
        _ = SegLabeling.label(binary, width: width, height: height, eightConnected: false)
        lap("label fg 4")
        print("segmentation labelling: " + report.suffix(4).joined(separator: ", "))
        SegProfile.enabled = true
        SegProfile.start()
        let n2 = Segmentation.segmentNuclei(scene.dapi, pixelSizeMicrons: 0.5, SegmentationParameters(), isCancelled: { false })
        SegProfile.mark("nuclei done")
        let c2 = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        SegProfile.mark("cytoplasm done")
        _ = Segmentation.cells(nuclei: n2, cytoplasm: c2, SegmentationParameters())
        SegProfile.mark("cells done")
        print("segmentation profile: " + SegProfile.log.joined(separator: ", "))
        SegProfile.enabled = false
    }
}
