import Foundation
import XCTest
@testable import LIFAnalysis

final class SegmentationTests: XCTestCase {
    private let parameters = SegmentationParameters()

    private func segment(_ scene: SyntheticCells, _ p: SegmentationParameters = SegmentationParameters())
        -> (nuclei: NucleiSegmentation, cells: [CellMask]) {
        let nuclei = Segmentation.segmentNuclei(scene.dapi, pixelSizeMicrons: scene.pixelSizeMicrons, p,
                                                isCancelled: { false })
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        return (nuclei, Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, p))
    }

    func testParametersConvertDiametersToWholePixels() {
        XCTAssertEqual(parameters.nucleusDiameterPixels(pixelSizeMicrons: 0.5), 16...80)
        XCTAssertEqual(parameters.nucleusDiameterPixels(pixelSizeMicrons: 0.3), 27...133)
        XCTAssertEqual(parameters.nucleusDiameterPixels(pixelSizeMicrons: 0), 8...40)
        let data = try? JSONEncoder().encode(parameters)
        XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(SegmentationParameters.self, from: $0) }, parameters)
    }

    func testNucleiMatchGroundTruthAndTouchingNucleiAreSplit() {
        for seed: UInt64 in [1, 7] {
            let scene = SyntheticCells.standard(seed: seed)
            let result = segment(scene).nuclei
            XCTAssertEqual(result.nuclei.count, 6, "seed \(seed)")
            XCTAssertEqual(result.nuclei.map(\.id), Array(1..<(result.nuclei.count + 1)))
            let ious = bestIoUs(truth: scene.nuclei, predicted: result.nuclei)
            for (k, iou) in ious.enumerated() { XCTAssertGreaterThanOrEqual(iou, 0.9, "nucleus \(k + 1), seed \(seed)") }
            // The touching pair (ground truth 1 and 2) ends up in two different nuclei.
            let owners = [scene.nuclei[0], scene.nuclei[1]].map { truth in
                result.nuclei.max { segmentationIoU(truth, $0) < segmentationIoU(truth, $1) }?.id
            }
            XCTAssertNotEqual(owners[0], owners[1])
            // Masks are disjoint and agree with the label image.
            var seen = [Int32](repeating: 0, count: scene.width * scene.height)
            for nucleus in result.nuclei {
                for i in 0..<seen.count where nucleus.bits[i] {
                    XCTAssertEqual(seen[i], 0)
                    seen[i] = Int32(nucleus.id)
                }
            }
            XCTAssertEqual(seen, result.labels)
        }
    }

    func testCellsMatchGroundTruthKeepNucleusIdsAndStayInForeground() {
        let scene = SyntheticCells.standard()
        let (nuclei, cells) = segment(scene)
        XCTAssertEqual(cells.count, nuclei.nuclei.count)
        XCTAssertEqual(cells.map(\.id), nuclei.nuclei.map(\.id))
        for (k, iou) in bestIoUs(truth: scene.cells, predicted: cells).enumerated() {
            XCTAssertGreaterThanOrEqual(iou, 0.9, "cell \(k + 1)")
        }
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        let foreground = Segmentation.foregroundMask(SegImage(cytoplasm))
        var owner = [Int](repeating: 0, count: scene.width * scene.height)
        for (cell, nucleus) in zip(cells, nuclei.nuclei) {
            for i in 0..<owner.count {
                if nucleus.bits[i] { XCTAssertTrue(cell.bits[i], "cell \(cell.id) must contain its nucleus") }
                guard cell.bits[i] else { continue }
                XCTAssertEqual(owner[i], 0, "cells overlap")
                owner[i] = cell.id
                XCTAssertTrue(foreground[i] || nuclei.uneditedLabels[i] != 0, "cell \(cell.id) left the foreground")
            }
        }
        // Every foreground pixel connected to a nucleus belongs to some cell.
        let components = SegLabeling.label(foreground, width: scene.width, height: scene.height, eightConnected: true)
        var seeded = Set<Int32>()
        for i in 0..<owner.count where nuclei.labels[i] != 0 && foreground[i] { seeded.insert(components.labels[i]) }
        for i in 0..<owner.count where foreground[i] && seeded.contains(components.labels[i]) {
            XCTAssertNotEqual(owner[i], 0, "reachable foreground pixel \(i) unassigned")
        }
    }

    func testBorderNucleiDiscardToggle() {
        let scene = SyntheticCells.make(seed: 3, width: 256, height: 256, specs: SyntheticCells.borderSpecs)
        let on = segment(scene)
        XCTAssertEqual(on.nuclei.nuclei.count, 2)
        XCTAssertEqual(on.cells.count, 2)
        // The neighbour of the discarded border cell does not absorb its territory (CellProfiler seeds with it).
        let onIoUs = bestIoUs(truth: Array(scene.cells[1...]), predicted: on.cells)
        for iou in onIoUs { XCTAssertGreaterThanOrEqual(iou, 0.9) }
        for cell in on.cells { XCTAssertFalse(cell.contains(x: 0, y: 120)) }

        var keep = SegmentationParameters()
        keep.discardBorderNuclei = false
        let off = segment(scene, keep)
        XCTAssertEqual(off.nuclei.nuclei.count, 3)
        XCTAssertEqual(off.cells.count, 3)
        for iou in bestIoUs(truth: scene.cells, predicted: off.cells) { XCTAssertGreaterThanOrEqual(iou, 0.9) }
        XCTAssertTrue(off.nuclei.nuclei.contains { $0.contains(x: 0, y: 120) })
    }

    func testNoNucleiGivesNoCells() {
        let blank = Image2D<Float>(width: 64, height: 48, repeating: 7)
        XCTAssertEqual(Segmentation.nuclei(blank, pixelSizeMicrons: 0.5, parameters, isCancelled: { false }), [])
        let scene = SyntheticCells.standard()
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        XCTAssertEqual(Segmentation.cells(nuclei: [CellMask](), cytoplasm: cytoplasm, parameters), [])
        let none = Segmentation.segmentNuclei(Image2D(width: 256, height: 256, repeating: 0), pixelSizeMicrons: 0.5,
                                              parameters, isCancelled: { false })
        XCTAssertEqual(Segmentation.cells(nuclei: none, cytoplasm: cytoplasm, parameters), [])
        let empty = Image2D<Float>(width: 0, height: 0, pixels: [])
        XCTAssertEqual(Segmentation.nuclei(empty, pixelSizeMicrons: 0.5, parameters, isCancelled: { false }), [])
        XCTAssertEqual(Segmentation.cytoplasmImage(red: empty, green: empty).pixels, [])
    }

    func testReviewFocusBorderOnlyAndZeroCellsAreValid() {
        // Only a border nucleus: discarded → zero nuclei, zero cells, no crash.
        let scene = SyntheticCells.make(seed: 5, width: 128, height: 128,
                                        specs: [SyntheticCells.Spec(cx: 4, cy: 64, a: 14, b: 11)])
        let result = segment(scene)
        XCTAssertEqual(result.nuclei.nuclei, [])
        XCTAssertEqual(result.cells, [])
        // Kept: one cell touching the border with a finite, positive area.
        var keep = SegmentationParameters()
        keep.discardBorderNuclei = false
        let kept = segment(scene, keep)
        XCTAssertEqual(kept.cells.count, 1)
        XCTAssertGreaterThan(kept.cells.first?.area ?? 0, 0)
        XCTAssertFalse(kept.cells.first?.outline.isEmpty ?? true)
        // A zero red channel still gives a finite cytoplasm image.
        let zero = Image2D<Float>(width: 128, height: 128, repeating: 0)
        let cytoplasm = Segmentation.cytoplasmImage(red: zero, green: scene.green)
        XCTAssertTrue(cytoplasm.pixels.allSatisfy(\.isFinite))
        XCTAssertTrue(Segmentation.cytoplasmImage(red: zero, green: zero).pixels.allSatisfy { $0 == 0 })
    }

    func testCellsFromEditedNucleusMasksKeepIds() {
        let scene = SyntheticCells.standard()
        let (nuclei, reference) = segment(scene)
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        let fromMasks = Segmentation.cells(nuclei: nuclei.nuclei, cytoplasm: cytoplasm, parameters)
        XCTAssertEqual(fromMasks, reference)   // nothing was discarded, so both seedings agree
        // Re-numbered nuclei keep their ids.
        let renumbered = nuclei.nuclei.reversed().enumerated().map { k, n in
            CellMask(id: 100 + k, width: n.width, height: n.height, bits: n.bits)
        }
        let cells = Segmentation.cells(nuclei: renumbered, cytoplasm: cytoplasm, parameters)
        XCTAssertEqual(cells.map(\.id), renumbered.map(\.id))
    }

    func testSegmentationIsDeterministicAndCancellable() {
        let scene = SyntheticCells.standard()
        let a = segment(scene), b = segment(scene)
        XCTAssertEqual(a.nuclei, b.nuclei)
        XCTAssertEqual(a.cells, b.cells)
        XCTAssertEqual(Segmentation.nuclei(scene.dapi, pixelSizeMicrons: 0.5, parameters, isCancelled: { true }), [])
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        XCTAssertEqual(Segmentation.cells(nuclei: a.nuclei, cytoplasm: cytoplasm, parameters, isCancelled: { true }), [])
        var calls = 0
        let late = Segmentation.nuclei(scene.dapi, pixelSizeMicrons: 0.5, parameters, isCancelled: {
            calls += 1
            return calls > 3
        })
        XCTAssertEqual(late, [])
    }

    func testCellFromClick() {
        let scene = SyntheticCells.standard()
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        // Click in the cytoplasm of the free cell 3 (centre 180, 70; nucleus radius ≤ 14).
        guard let cell = Segmentation.cellFromClick(x: 180, y: 90, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                    existing: [], parameters) else {
            return XCTFail("no cell")
        }
        XCTAssertEqual(cell.id, 1)
        XCTAssertGreaterThanOrEqual(segmentationIoU(cell, scene.cells[2]), 0.9)
        // Existing cells keep their pixels and the id is max + 1.
        let existing = [CellMask(id: 4, width: 256, height: 256, bits: scene.cells[2].bits.enumerated().map { $0.offset % 256 < 180 && $0.element })]
        let clipped = Segmentation.cellFromClick(x: 185, y: 90, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                 existing: existing, parameters)
        XCTAssertEqual(clipped?.id, 5)
        if let clipped {
            for i in 0..<clipped.bits.count where clipped.bits[i] { XCTAssertFalse(existing[0].bits[i]) }
        }
        // Inside an existing cell, outside the image, on background → nil.
        XCTAssertNil(Segmentation.cellFromClick(x: 172, y: 80, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                existing: existing, parameters))
        XCTAssertNil(Segmentation.cellFromClick(x: -1, y: 5, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                existing: [], parameters))
        XCTAssertNil(Segmentation.cellFromClick(x: 2, y: 2, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                existing: [], parameters))
        // The radius bounds the cell.
        var small = parameters
        small.maxClickRadiusMicrons = 5   // 10 px
        let bounded = Segmentation.cellFromClick(x: 180, y: 90, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                 existing: [], small)
        XCTAssertNotNil(bounded)
        for i in 0..<(bounded?.bits.count ?? 0) where bounded?.bits[i] == true {
            let dx = Double(i % 256 - 180), dy = Double(i / 256 - 90)
            XCTAssertLessThanOrEqual(dx * dx + dy * dy, 100.0001)
        }
    }

    func testCellFromPolygon() {
        let square = Segmentation.cellFromPolygon([(2, 2), (6, 2), (6, 5), (2, 5)], width: 10, height: 8, id: 3)
        XCTAssertEqual(square.id, 3)
        XCTAssertEqual(square.area, 12)
        XCTAssertTrue(square.contains(x: 2, y: 2))
        XCTAssertTrue(square.contains(x: 5, y: 4))
        XCTAssertFalse(square.contains(x: 6, y: 4))
        let triangle = Segmentation.cellFromPolygon([(0, 0), (8, 0), (0, 8)], width: 10, height: 10, id: 1)
        XCTAssertEqual(triangle.area, 28)   // centres with x + y < 8 − 1
        XCTAssertEqual(Segmentation.cellFromPolygon([(0, 0), (5, 5)], width: 10, height: 10, id: 1).area, 0)
        let outside = Segmentation.cellFromPolygon([(-50, -50), (500, -50), (500, 500), (-50, 500)], width: 10, height: 10, id: 1)
        XCTAssertEqual(outside.area, 100)
    }

    private func rect(id: Int, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, width: Int = 20, height: Int = 20) -> CellMask {
        var bits = [Bool](repeating: false, count: width * height)
        for y in y0...y1 { for x in x0...x1 { bits[y * width + x] = true } }
        return CellMask(id: id, width: width, height: height, bits: bits)
    }

    func testCellEditsKeepIdsStable() {
        let cells = [rect(id: 1, 0, 0, 4, 4), rect(id: 2, 6, 0, 9, 4), rect(id: 5, 0, 6, 9, 9)]
        XCTAssertEqual(CellEdit.delete([2], from: cells).map(\.id), [1, 5])
        XCTAssertEqual(CellEdit.delete([42], from: cells), cells)

        let merged = CellEdit.merge([2, 5], in: cells)
        XCTAssertEqual(merged.map(\.id), [1, 2])
        XCTAssertEqual(merged[1].area, cells[1].area + cells[2].area)
        XCTAssertEqual(CellEdit.merge([2], in: cells), cells)

        // A vertical line through the bottom bar (x 0…9, y 6…9) at x = 3.5 splits it.
        let split = CellEdit.split(5, byLine: [(3.5, 5), (3.5, 11)], in: cells)
        XCTAssertEqual(split.map(\.id), [1, 2, 5, 6])
        XCTAssertEqual(split[2].area + split[3].area, cells[2].area)
        XCTAssertGreaterThan(split[2].area, split[3].area)   // the larger piece keeps the id
        for i in 0..<400 { XCTAssertFalse(split[2].bits[i] && split[3].bits[i]) }
        // A line that does not cross the cell, or a single point → unchanged.
        XCTAssertEqual(CellEdit.split(5, byLine: [(3.5, 6), (3.5, 7)], in: cells), cells)
        XCTAssertEqual(CellEdit.split(5, byLine: [(3.5, 6)], in: cells), cells)
        XCTAssertEqual(CellEdit.split(99, byLine: [(0, 0), (9, 9)], in: cells), cells)

        let added = CellEdit.add(rect(id: 1, 3, 3, 7, 7), to: cells)
        XCTAssertEqual(added.map(\.id), [1, 2, 5, 6])
        for other in cells { for i in 0..<400 { XCTAssertFalse(added[3].bits[i] && other.bits[i]) } }
        XCTAssertEqual(CellEdit.add(rect(id: 9, 0, 0, 1, 1), to: cells), cells)
        XCTAssertEqual(CellEdit.nextId([]), 1)
    }

    func testOutlineIsClosedOrderedAndHandlesHolesAndComponents() {
        let single = CellMask(id: 1, width: 1, height: 1, bits: [true])
        XCTAssertEqual(single.outline.count, 1)
        XCTAssertEqual(single.outline[0].map { [$0.x, $0.y] }, [[0, 0.5], [0.5, 0], [1, 0.5], [0.5, 1]])

        var ringBits = [Bool](repeating: true, count: 25)
        ringBits[12] = false
        let ring = CellMask(id: 1, width: 5, height: 5, bits: ringBits).outline
        XCTAssertEqual(ring.count, 2)
        let areas = ring.map(signedArea).sorted()
        XCTAssertLessThan(areas[0], 0)      // hole runs the other way
        XCTAssertGreaterThan(areas[1], 0)

        let two = CellMask(id: 1, width: 6, height: 3, bits: [true, true, false, false, false, true,
                                                              true, true, false, false, false, true,
                                                              false, false, false, false, false, false])
        XCTAssertEqual(two.outline.count, 2)
        XCTAssertEqual(CellMask(id: 1, width: 3, height: 3, bits: [Bool](repeating: false, count: 9)).outline.count, 0)

        // Random masks: every loop is closed and ordered, and filling the loops gives the mask back.
        var rng = SyntheticRandom(seed: 99)
        for _ in 0..<200 {
            let width = 1 + Int(rng.next() * 14), height = 1 + Int(rng.next() * 14)
            let density = rng.next()
            let bits = (0..<(width * height)).map { _ in rng.next() < density }
            let loops = CellMask(id: 1, width: width, height: height, bits: bits).outline
            for loop in loops {
                XCTAssertGreaterThanOrEqual(loop.count, 4)
                for k in 0..<loop.count {
                    let a = loop[k], b = loop[(k + 1) % loop.count]
                    XCTAssertLessThanOrEqual(max(abs(a.x - b.x), abs(a.y - b.y)), 1)
                    XCTAssertFalse(a.x == b.x && a.y == b.y)
                }
            }
            XCTAssertEqual(SegRaster.fill(loops: loops, width: width, height: height), bits)
        }

        // A segmented cell's outline round-trips too.
        let scene = SyntheticCells.standard()
        let cells = segment(scene).cells
        for cell in cells {
            XCTAssertEqual(SegRaster.fill(loops: cell.outline, width: cell.width, height: cell.height), cell.bits)
        }
    }

    private func signedArea(_ loop: [(x: Double, y: Double)]) -> Double {
        var sum = 0.0
        for k in 0..<loop.count {
            let a = loop[k], b = loop[(k + 1) % loop.count]
            sum += a.x * b.y - b.x * a.y
        }
        return sum / 2
    }
}
