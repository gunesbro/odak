import XCTest
@testable import LIFAnalysis

/// A cross-implementation **consistency** check, not a CellProfiler parity test: the same scenes run through a
/// Python re-implementation of the IdentifyPrimaryObjects / IdentifySecondaryObjects orchestration on the real
/// SciPy / scikit-image / centrosome code (`Scripts/segmentation-reference/generate.py`, versions in
/// `SegmentationReferenceData.swift`). Scenes: touching nuclei (low-resolution maxima), border-touching and
/// size-filtered nuclei on a non-square image, and the full-resolution maxima path (min diameter 10 px).
/// CellProfiler 4.2.8 itself is the authority in the validation workflow (Task A3).
final class SegmentationReferenceTests: XCTestCase {
    private func decode(_ rle: [Int32]) -> [Int32] {
        var out = [Int32]()
        for k in stride(from: 0, to: rle.count, by: 2) {
            out += [Int32](repeating: rle[k], count: Int(rle[k + 1]))
        }
        return out
    }

    func testMatchesReferenceImplementation() {
        XCTAssertEqual(SegmentationReferenceData.scenes.count, 3)
        for scene in SegmentationReferenceData.scenes {
            var synthetic = SyntheticCells.make(seed: scene.seed, width: scene.width, height: scene.height,
                                                specs: scene.specs)
            synthetic.pixelSizeMicrons = scene.pixelSizeMicrons
            let p = SegmentationParameters()
            let nuclei = Segmentation.nuclei(synthetic.dapi, pixelSizeMicrons: synthetic.pixelSizeMicrons, p,
                                             scale: .rawDouble, isCancelled: { false })
            let expectedNuclei = decode(scene.nuclei)
            XCTAssertEqual(expectedNuclei.count, scene.width * scene.height, scene.name)
            let nucleusMismatches = zip(nuclei.labels, expectedNuclei).filter { $0 != $1 }.count
            XCTAssertEqual(nucleusMismatches, 0, "\(scene.name): nucleus pixels differing from the reference")
            let cytoplasm = Segmentation.cytoplasmImage(red: synthetic.red, redScale: .rawDouble, green: synthetic.green, greenScale: .rawDouble)
            let cells = Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, p).cells
            let labels = cells.labelMap(width: scene.width, height: scene.height)
            let cellMismatches = zip(labels, decode(scene.cells)).filter { $0 != $1 }.count
            XCTAssertEqual(cellMismatches, 0, "\(scene.name): cell pixels differing from the reference")
            XCTAssertEqual(Set(cells.map(\.id)), Set(nuclei.nuclei.map(\.id)), scene.name)
        }
    }
}
