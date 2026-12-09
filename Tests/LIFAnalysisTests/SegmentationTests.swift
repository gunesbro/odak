import Foundation
import XCTest
@testable import LIFAnalysis

final class SegmentationTests: XCTestCase {
    private let parameters = SegmentationParameters()

    private func segment(_ scene: SyntheticCells, _ p: SegmentationParameters = SegmentationParameters())
        -> (nuclei: NucleiSegmentation, cells: [CellMask]) {
        let nuclei = Segmentation.nuclei(scene.dapi, pixelSizeMicrons: scene.pixelSizeMicrons, p,
                                         scale: .rawDouble, isCancelled: { false })
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        let cells = Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, p)
        XCTAssertFalse(nuclei.wasCancelled)
        XCTAssertFalse(cells.wasCancelled)
        return (nuclei, cells.cells)
    }

    func testParametersConvertDiametersToWholePixels() {
        XCTAssertEqual(parameters.nucleusDiameterPixels(pixelSizeMicrons: 0.5), 16...80)
        XCTAssertEqual(parameters.nucleusDiameterPixels(pixelSizeMicrons: 0.3), 27...133)
        XCTAssertEqual(parameters.nucleusDiameterPixels(pixelSizeMicrons: 0), 8...40)
        let data = try? JSONEncoder().encode(parameters)
        XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(SegmentationParameters.self, from: $0) }, parameters)
    }

    func testParametersDecodeLossily() throws {
        func decode(_ json: String) throws -> SegmentationParameters {
            try JSONDecoder().decode(SegmentationParameters.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode("{}"), SegmentationParameters())
        var custom = SegmentationParameters()
        custom.discardBorderNuclei = false
        custom.propagationLambda = 0.2
        XCTAssertEqual(try decode(#"{"discardBorderNuclei": false, "propagationLambda": 0.2, "futureKey": [1, 2]}"#),
                       custom)
        // Wrong types and invalid ranges fall back to the defaults.
        XCTAssertEqual(try decode(#"{"nucleusDiameterMicrons": [40, 8], "typicalNucleusMicrons": "x", "maxClickRadiusMicrons": -3}"#),
                       SegmentationParameters())
        var range = SegmentationParameters()
        range.nucleusDiameterMicrons = 5...30
        XCTAssertEqual(try decode(#"{"nucleusDiameterMicrons": [5, 30]}"#), range)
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
                let bits = nucleus.bits
                for i in 0..<seen.count where bits[i] {
                    XCTAssertEqual(seen[i], 0)
                    seen[i] = Int32(nucleus.id)
                }
            }
            XCTAssertEqual(seen, result.labels)
            XCTAssertEqual(result.nuclei.labelMap(width: scene.width, height: scene.height), result.labels)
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
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        let foreground = Segmentation.foregroundMask(SegImage(cytoplasm))
        var owner = [Int](repeating: 0, count: scene.width * scene.height)
        for (cell, nucleus) in zip(cells, nuclei.nuclei) {
            let cellBits = cell.bits, nucleusBits = nucleus.bits
            for i in 0..<owner.count {
                if nucleusBits[i] { XCTAssertTrue(cellBits[i], "cell \(cell.id) must contain its nucleus") }
                guard cellBits[i] else { continue }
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
        let blankResult = Segmentation.nuclei(blank, pixelSizeMicrons: 0.5, parameters, scale: .rawDouble, isCancelled: { false })
        XCTAssertEqual(blankResult.nuclei, [])
        XCTAssertFalse(blankResult.wasCancelled)
        let scene = SyntheticCells.standard()
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        XCTAssertEqual(Segmentation.cells(seededBy: [], cytoplasm: cytoplasm, parameters), CellSegmentation(cells: []))
        let none = Segmentation.nuclei(Image2D(width: 256, height: 256, repeating: 0), pixelSizeMicrons: 0.5,
                                       parameters, scale: .rawDouble, isCancelled: { false })
        XCTAssertEqual(Segmentation.cells(nuclei: none, cytoplasm: cytoplasm, parameters), CellSegmentation(cells: []))
        let empty = Image2D<Float>(width: 0, height: 0, pixels: [])
        let emptyResult = Segmentation.nuclei(empty, pixelSizeMicrons: 0.5, parameters, scale: .rawDouble, isCancelled: { false })
        XCTAssertEqual(emptyResult.nuclei, [])
        XCTAssertFalse(emptyResult.wasCancelled)
        XCTAssertEqual(Segmentation.cytoplasmImage(red: empty, redScale: .rawDouble, green: empty, greenScale: .rawDouble).pixels, [])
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
        let cytoplasm = Segmentation.cytoplasmImage(red: zero, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        XCTAssertTrue(cytoplasm.pixels.allSatisfy(\.isFinite))
        XCTAssertTrue(Segmentation.cytoplasmImage(red: zero, redScale: .rawDouble, green: zero, greenScale: .rawDouble).pixels.allSatisfy { $0 == 0 })
    }

    func testCellsFromEditedNucleusMasksKeepIds() {
        let scene = SyntheticCells.standard()
        let (nuclei, reference) = segment(scene)
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        let fromMasks = Segmentation.cells(seededBy: nuclei.nuclei, cytoplasm: cytoplasm, parameters).cells
        XCTAssertEqual(fromMasks, reference)   // nothing was discarded, so both seedings agree
        // Re-numbered nuclei keep their ids.
        let renumbered = nuclei.nuclei.reversed().enumerated().map { k, n in
            CellMask(id: 100 + k, width: n.width, height: n.height, bits: n.bits)
        }
        let cells = Segmentation.cells(seededBy: renumbered, cytoplasm: cytoplasm, parameters).cells
        XCTAssertEqual(cells.map(\.id), renumbered.map(\.id))
    }

    func testSegmentationIsDeterministicAndCancellable() {
        let scene = SyntheticCells.standard()
        let a = segment(scene), b = segment(scene)
        XCTAssertEqual(a.nuclei, b.nuclei)
        XCTAssertEqual(a.cells, b.cells)
        // Cancellation is reported, never confused with "no nuclei" / "no cells".
        let cancelled = Segmentation.nuclei(scene.dapi, pixelSizeMicrons: 0.5, parameters, scale: .rawDouble, isCancelled: { true })
        XCTAssertTrue(cancelled.wasCancelled)
        XCTAssertEqual(cancelled.nuclei, [])
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        let cells = Segmentation.cells(nuclei: a.nuclei, cytoplasm: cytoplasm, parameters, isCancelled: { true })
        XCTAssertTrue(cells.wasCancelled)
        XCTAssertTrue(Segmentation.cells(nuclei: cancelled, cytoplasm: cytoplasm, parameters).wasCancelled)
        XCTAssertTrue(Segmentation.cells(seededBy: a.nuclei.nuclei, cytoplasm: cytoplasm, parameters,
                                         isCancelled: { true }).wasCancelled)
        XCTAssertTrue(Segmentation.cellFromClick(x: 180, y: 90, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5,
                                                 existing: [], parameters, isCancelled: { true }).wasCancelled)
        var calls = 0
        let late = Segmentation.nuclei(scene.dapi, pixelSizeMicrons: 0.5, parameters, scale: .rawDouble, isCancelled: {
            calls += 1
            return calls > 3
        })
        XCTAssertTrue(late.wasCancelled)
        XCTAssertEqual(late.nuclei, [])
        // Cancelled during propagation.
        var cellCalls = 0
        let lateCells = Segmentation.cells(nuclei: a.nuclei, cytoplasm: cytoplasm, parameters, isCancelled: {
            cellCalls += 1
            return cellCalls > 2
        })
        XCTAssertTrue(lateCells.wasCancelled)
        XCTAssertEqual(lateCells.cells, [])
    }

    func testCellFromClick() {
        let scene = SyntheticCells.standard()
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, redScale: .rawDouble, green: scene.green, greenScale: .rawDouble)
        func click(_ x: Int, _ y: Int, _ existing: [CellMask], _ p: SegmentationParameters? = nil) -> CellSegmentation {
            Segmentation.cellFromClick(x: x, y: y, cytoplasm: cytoplasm, pixelSizeMicrons: 0.5, existing: existing,
                                       p ?? parameters)
        }
        // Click in the cytoplasm of the free cell 3 (centre 180, 70; nucleus radius ≤ 14).
        guard let cell = click(180, 90, []).cells.first else { return XCTFail("no cell") }
        XCTAssertEqual(cell.id, 1)
        XCTAssertGreaterThanOrEqual(segmentationIoU(cell, scene.cells[2]), 0.9)
        // Existing cells keep their pixels and the id is max + 1.
        let existing = [CellMask(id: 4, width: 256, height: 256,
                                 bits: scene.cells[2].bits.enumerated().map { $0.offset % 256 < 180 && $0.element })]
        let clipped = click(185, 90, existing).cells.first
        XCTAssertEqual(clipped?.id, 5)
        if let clipped {
            let bits = clipped.bits, taken = existing[0].bits
            for i in 0..<bits.count where bits[i] { XCTAssertFalse(taken[i]) }
        }
        // Inside an existing cell, outside the image, on background → no cell (and not cancelled).
        for result in [click(172, 80, existing), click(-1, 5, []), click(2, 2, [])] {
            XCTAssertEqual(result, CellSegmentation(cells: []))
        }
        // The radius bounds the cell.
        var small = parameters
        small.maxClickRadiusMicrons = 5   // 10 px
        let bounded = click(180, 90, [], small).cells.first
        XCTAssertNotNil(bounded)
        bounded?.forEachPixel { x, y in
            let dx = Double(x - 180), dy = Double(y - 90)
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

    private func disjoint(_ a: CellMask, _ b: CellMask) -> Bool {
        var overlap = false
        a.forEachPixel { x, y in if b.contains(x: x, y: y) { overlap = true } }
        return !overlap
    }

    /// A dragged handle changes only the pixels between the old and the new shape: the hole and a second component
    /// of the cell survive, other cells keep their pixels.
    func testReshapeChangesOnlyTheRegionBetweenTheShapes() {
        var bits = [Bool](repeating: false, count: 400)
        for y in 2...12 { for x in 2...12 where !(6...7).contains(x) || !(6...7).contains(y) { bits[y * 20 + x] = true } }
        for y in 16...18 { for x in 16...18 { bits[y * 20 + x] = true } }
        let cell = CellMask(id: 1, width: 20, height: 20, bits: bits)
        let neighbour = rect(id: 2, 14, 2, 18, 6)
        let cells = [cell, neighbour]
        XCTAssertEqual(cell.area, 126)

        let grown = CellEdit.reshape(1, from: rect(id: 0, 2, 2, 12, 12), to: rect(id: 0, 2, 2, 15, 12), in: cells)
        XCTAssertEqual(grown[0].area, 126 + 11 + 12, "the neighbour keeps its pixels")
        XCTAssertEqual(grown[1], neighbour)
        XCTAssertFalse(grown[0].contains(x: 6, y: 6), "the hole survives")
        XCTAssertTrue(grown[0].contains(x: 17, y: 17), "the other component survives")
        XCTAssertTrue(disjoint(grown[0], neighbour))

        let shrunk = CellEdit.reshape(1, from: rect(id: 0, 2, 2, 12, 12), to: rect(id: 0, 2, 2, 10, 12), in: cells)
        XCTAssertEqual(shrunk[0].area, 126 - 22)
        XCTAssertFalse(shrunk[0].contains(x: 7, y: 6))
        XCTAssertTrue(shrunk[0].contains(x: 17, y: 17))
        for y in 0..<20 {
            for x in 0..<11 { XCTAssertEqual(shrunk[0].contains(x: x, y: y), cell.contains(x: x, y: y), "\(x), \(y)") }
        }
        // The same shape, an unknown cell, or removing everything → unchanged.
        XCTAssertEqual(CellEdit.reshape(1, from: rect(id: 0, 2, 2, 12, 12), to: rect(id: 0, 2, 2, 12, 12), in: cells), cells)
        XCTAssertEqual(CellEdit.reshape(9, from: rect(id: 0, 2, 2, 12, 12), to: rect(id: 0, 2, 2, 15, 12), in: cells), cells)
        let one = [rect(id: 3, 0, 0, 1, 1)]
        let empty = CellMask(id: 0, width: 20, height: 20, bits: [Bool](repeating: false, count: 400))
        XCTAssertEqual(CellEdit.reshape(3, from: rect(id: 0, 0, 0, 1, 1), to: empty, in: one), one)
    }

    func testCellEditsKeepIdsStable() {
        let cells = [rect(id: 1, 0, 0, 4, 4), rect(id: 2, 6, 0, 9, 4), rect(id: 5, 0, 6, 9, 9)]
        XCTAssertEqual(CellEdit.delete([2], from: cells).map(\.id), [1, 5])
        XCTAssertEqual(CellEdit.delete([42], from: cells), cells)

        let merged = CellEdit.merge([2, 5], in: cells)
        XCTAssertEqual(merged.map(\.id), [1, 2])
        XCTAssertEqual(merged[1].area, cells[1].area + cells[2].area)
        XCTAssertEqual(merged[1].bounds, PixelRect(minX: 0, minY: 0, maxX: 10, maxY: 10))
        XCTAssertEqual(CellEdit.merge([2], in: cells), cells)

        // A vertical line through the bottom bar (x 0…9, y 6…9) at x = 3.5 splits it.
        let split = CellEdit.split(5, byLine: [(3.5, 5), (3.5, 11)], in: cells)
        XCTAssertEqual(split.map(\.id), [1, 2, 5, 6])
        XCTAssertEqual(split[2].area + split[3].area, cells[2].area)
        XCTAssertEqual(split[2].area, 24)   // the larger piece keeps the id; the line pixels joined the other
        XCTAssertEqual(split[3].area, 16)
        XCTAssertTrue(disjoint(split[2], split[3]))
        // A line that does not separate the cell, misses it, or is a single point → unchanged.
        XCTAssertEqual(CellEdit.split(5, byLine: [(3.5, 6), (3.5, 7)], in: cells), cells)
        XCTAssertEqual(CellEdit.split(5, byLine: [(15.5, 0), (15.5, 19)], in: cells), cells)
        XCTAssertEqual(CellEdit.split(5, byLine: [(3.5, 6)], in: cells), cells)
        XCTAssertEqual(CellEdit.split(99, byLine: [(0, 0), (9, 9)], in: cells), cells)

        let added = CellEdit.add(rect(id: 1, 3, 3, 7, 7), to: cells)
        XCTAssertEqual(added.map(\.id), [1, 2, 5, 6])
        for other in cells { XCTAssertTrue(disjoint(added[3], other)) }
        XCTAssertEqual(added[3].area, 25 - 4 - 4 - 10)
        XCTAssertEqual(CellEdit.add(rect(id: 9, 0, 0, 1, 1), to: cells), cells)
        XCTAssertEqual(CellEdit.nextId([]), 1)
    }

    func testSplitOnlySeparatesWhatTheLineCuts() {
        // A cell already in two parts (a merge of two separate rectangles).
        let twoParts = CellEdit.merge([2, 5], in: [rect(id: 2, 6, 0, 9, 4), rect(id: 5, 0, 6, 9, 9)])
        XCTAssertEqual(twoParts.count, 1)
        // A line far from the cell, or through the top part without separating it → unchanged.
        XCTAssertEqual(CellEdit.split(2, byLine: [(15.5, 0), (15.5, 19)], in: twoParts), twoParts)
        XCTAssertEqual(CellEdit.split(2, byLine: [(5, 2.5), (8.5, 2.5)], in: twoParts), twoParts)
        // Splitting the bottom part: only it is divided; the untouched top part stays with the id.
        let split = CellEdit.split(2, byLine: [(3.5, 5), (3.5, 11)], in: twoParts)
        XCTAssertEqual(split.map(\.id), [2, 3])
        XCTAssertEqual(split[0].area, 24 + 20)
        XCTAssertEqual(split[1].area, 16)
        XCTAssertTrue(split[0].contains(x: 7, y: 2))

        // Two blocks joined only diagonally are one 8-connected cell: a line through one block that does not
        // separate it leaves the cell alone.
        var bits = [Bool](repeating: false, count: 100)
        for y in 0..<4 { for x in 0..<4 { bits[y * 10 + x] = true; bits[(y + 4) * 10 + x + 4] = true } }
        let diagonal = [CellMask(id: 7, width: 10, height: 10, bits: bits)]
        XCTAssertEqual(CellEdit.split(7, byLine: [(-1, 1.5), (2.5, 1.5)], in: diagonal), diagonal)
        // A line through the diagonal joint separates the blocks.
        let joint = CellEdit.split(7, byLine: [(0, 7.6), (7.6, 0)], in: diagonal)
        XCTAssertEqual(joint.map(\.id), [7, 8])
        XCTAssertEqual(joint[0].area + joint[1].area, 32)
        XCTAssertEqual(joint[0].area, 16)

        // Clipping a corner makes a sliver below the minimum piece size: unchanged.
        let square = [rect(id: 1, 0, 0, 9, 9)]
        XCTAssertEqual(CellEdit.split(1, byLine: [(0, 2.5), (2.5, 0)], in: square), square)
        // A straight cut across the square splits it in two.
        let halves = CellEdit.split(1, byLine: [(4.5, -1), (4.5, 11)], in: square)
        XCTAssertEqual(halves.map(\.id), [1, 2])
        XCTAssertEqual(halves.map(\.area).reduce(0, +), 100)
    }

    /// Splits `id` and checks the result is exactly two disjoint pieces (old id + max+1) covering the cell.
    private func assertSplitsInTwo(_ cell: CellMask, _ line: [(x: Double, y: Double)], _ message: String,
                                   file: StaticString = #filePath, lineNumber: UInt = #line) {
        let result = CellEdit.split(cell.id, byLine: line, in: [cell])
        XCTAssertEqual(result.map(\.id), [cell.id, cell.id + 1], message, file: file, line: lineNumber)
        guard result.count == 2 else { return }
        XCTAssertEqual(result[0].area + result[1].area, cell.area, message, file: file, line: lineNumber)
        XCTAssertTrue(disjoint(result[0], result[1]), message, file: file, line: lineNumber)
        XCTAssertGreaterThanOrEqual(result[0].area, result[1].area, message, file: file, line: lineNumber)
        var union = true
        cell.forEachPixel { x, y in if !result[0].contains(x: x, y: y) && !result[1].contains(x: x, y: y) { union = false } }
        XCTAssertTrue(union, message, file: file, line: lineNumber)
    }

    func testSplitCutsAtAnyAngle() {
        // A 40×40 square at (10, 10) in a 60×60 image.
        let square = rect(id: 3, 10, 10, 49, 49, width: 60, height: 60)
        assertSplitsInTwo(square, [(10, 10), (50, 50)], "45° through the corners")
        assertSplitsInTwo(square, [(50, 10), (10, 50)], "anti-diagonal through the corners")
        assertSplitsInTwo(square, [(10.5, 10.5), (49.5, 49.5)], "45° through pixel centres")
        assertSplitsInTwo(square, [(0, 0), (60, 60)], "45° from outside")
        assertSplitsInTwo(square, [(10, 10.3), (50, 50.9)], "near 45°")
        assertSplitsInTwo(square, [(5, 20), (30, 45), (55, 20)], "V-shaped polyline")
        assertSplitsInTwo(square, [(5, 30), (20, 25.5), (35, 34.5), (55, 30)], "zig-zag polyline")
        // An irregular (wobbly, convex) cell.
        var bits = [Bool](repeating: false, count: 3600)
        for y in 0..<60 {
            for x in 0..<60 {
                let dx = Double(x) + 0.5 - 30, dy = Double(y) + 0.5 - 30
                let angle = atan2(dy, dx)
                bits[y * 60 + x] = (dx * dx + dy * dy).squareRoot() <= 18 * (1 + 0.08 * sin(3 * angle))
            }
        }
        let blob = CellMask(id: 9, width: 60, height: 60, bits: bits)
        // Random angles through the central region: every line crosses fully and must give exactly two pieces.
        var rng = SyntheticRandom(seed: 2026)
        for cell in [square, blob] {
            for k in 0..<400 {
                let angle = rng.uniform(0, Double.pi)
                let px = 30 + rng.uniform(-6, 6), py = 30 + rng.uniform(-6, 6)
                let dx = cos(angle) * 100, dy = sin(angle) * 100
                assertSplitsInTwo(cell, [(px - dx, py - dy), (px + dx, py + dy)], "cell \(cell.id) line \(k)")
            }
        }
    }

    func testLineCutStopsAtTheEndpointPixel() {
        let box = PixelRect(minX: -10, minY: -10, maxX: 20, maxY: 20)
        for (a, b) in [((2.0, 2.0), (5.0, 5.0)), ((5.0, 5.0), (2.0, 2.0)), ((5.0, 2.0), (2.0, 5.0)),
                       ((2.0, 5.0), (5.0, 2.0)), ((0.0, 0.0), (7.0, 3.0)), ((7.0, 0.0), (0.0, 3.0))] {
            var pixels = [(Int, Int)]()
            SegLineCut.traverse(from: (a.0, a.1), to: (b.0, b.1), within: box) { pixels.append(($0, $1)) }
            let name = "\(a) → \(b)"
            XCTAssertEqual(pixels.first.map { [$0.0, $0.1] }, [Int(a.0), Int(a.1)], name)
            XCTAssertEqual(pixels.last.map { [$0.0, $0.1] }, [Int(b.0), Int(b.1)], name)
            for (p, q) in zip(pixels, pixels.dropFirst()) {
                XCTAssertEqual(abs(p.0 - q.0) + abs(p.1 - q.1), 1, "\(name): not 4-connected")
            }
            for p in pixels {
                XCTAssertTrue((min(Int(a.0), Int(b.0))...max(Int(a.0), Int(b.0))).contains(p.0), "\(name): past the end")
                XCTAssertTrue((min(Int(a.1), Int(b.1))...max(Int(a.1), Int(b.1))).contains(p.1), "\(name): past the end")
            }
        }
    }

    func testSplitIgnoresShortLinesAndBadCoordinates() {
        // A 20×20 square at 10…29: a line ending 1 px short of the far (left) edge does not split it.
        let square = [rect(id: 1, 10, 10, 29, 29, width: 40, height: 40)]
        XCTAssertEqual(CellEdit.split(1, byLine: [(35, 4), (11, 14)], in: square), square)
        XCTAssertEqual(CellEdit.split(1, byLine: [(35, 20), (11, 20)], in: square), square)
        XCTAssertEqual(CellEdit.split(1, byLine: [(20, 35), (20, 11)], in: square), square)
        // ... but reaching past the edge does.
        XCTAssertEqual(CellEdit.split(1, byLine: [(35, 20), (5, 20)], in: square).count, 2)
        // NaN, infinite and absurdly large coordinates cut nothing (and do not trap).
        for line: [(x: Double, y: Double)] in [[(.nan, 20), (5, 20)], [(35, 20), (-.infinity, 20)],
                                               [(1e300, 20), (-1e300, 20)], [(20, -1e12), (20, 1e12)]] {
            XCTAssertEqual(CellEdit.split(1, byLine: line, in: square), square)
        }
    }

    func testLabelMapSkipsUnrepresentableCells() {
        let a = rect(id: 1, 0, 0, 1, 1, width: 4, height: 4)
        let zero = rect(id: 0, 2, 2, 3, 3, width: 4, height: 4)
        let duplicate = rect(id: 1, 2, 0, 3, 1, width: 4, height: 4)
        let other = rect(id: 2, 1, 1, 2, 2, width: 4, height: 4)     // overlaps a: the later cell wins
        let foreign = rect(id: 3, 0, 0, 1, 1, width: 5, height: 5)  // another image size
        let map = [a, zero, duplicate, other, foreign].labelMap(width: 4, height: 4)
        XCTAssertEqual(map, [1, 1, 0, 0,
                             1, 2, 2, 0,
                             0, 2, 2, 0,
                             0, 0, 0, 0])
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
            let local = SegRaster.fillLocal(loops: cell.outline, width: cell.width, height: cell.height)
            XCTAssertEqual(CellMask(id: cell.id, width: cell.width, height: cell.height, bounds: local.0,
                                    localBits: local.1), cell)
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
