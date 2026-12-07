import XCTest
@testable import LIFAnalysis

/// End-to-end cross-check against a reference run of the same algorithms on the real libraries: SciPy
/// (`gaussian_filter`, `convolve1d`, `label`, `map_coordinates`), scikit-image (`threshold_otsu`, `watershed`)
/// and centrosome's own Python `fill_labeled_holes` / `binary_shrink` (their Cython loops and `propagate`
/// ported line by line), wired as CellProfiler 4.2.8 IdentifyPrimaryObjects / IdentifySecondaryObjects do.
/// The scene is `SyntheticCells.make(seed: 17, 128×128, crossCheckSpecs)`, regenerated bit-identically in Python.
final class SegmentationReferenceTests: XCTestCase {
    static let crossCheckSpecs: [SyntheticCells.Spec] = [
        SyntheticCells.Spec(cx: 40, cy: 40, a: 14, b: 10, direction: (1, 0), cellScale: 1.9),
        SyntheticCells.Spec(cx: 64, cy: 46, a: 12, b: 10, direction: (12, 5), cellScale: 1.9),
        SyntheticCells.Spec(cx: 95, cy: 95, a: 13, b: 11, direction: (5, 12), cellScale: 1.8),
    ]

    /// Run-length encoded label image (value, count, value, count, …), row-major.
    static let referenceNuclei: [Int32] = [
        0, 3876, 1, 8, 0, 117, 1, 14, 0, 112, 1, 18, 0, 109, 1, 20, 0, 107, 1, 22, 0, 105, 1, 24, 0, 103, 1, 26, 0,
        5, 2, 9, 0, 88, 1, 26, 0, 3, 2, 13, 0, 85, 1, 28, 2, 17, 0, 83, 1, 28, 2, 18, 0, 82, 1, 27, 2, 20, 0, 81, 1,
        27, 2, 21, 0, 81, 1, 26, 2, 21, 0, 81, 1, 26, 2, 22, 0, 81, 1, 25, 2, 22, 0, 82, 1, 23, 2, 23, 0, 83, 1, 20,
        0, 2, 2, 24, 0, 83, 1, 18, 0, 4, 2, 23, 0, 85, 1, 14, 0, 6, 2, 22, 0, 89, 1, 8, 0, 10, 2, 21, 0, 107, 2, 21,
        0, 108, 2, 19, 0, 110, 2, 18, 0, 111, 2, 16, 0, 114, 2, 13, 0, 117, 2, 8, 0, 3480, 3, 2, 0, 122, 3, 9, 0,
        118, 3, 12, 0, 115, 3, 14, 0, 113, 3, 16, 0, 111, 3, 18, 0, 110, 3, 19, 0, 108, 3, 20, 0, 108, 3, 21, 0,
        107, 3, 21, 0, 107, 3, 22, 0, 106, 3, 22, 0, 106, 3, 22, 0, 106, 3, 22, 0, 106, 3, 22, 0, 106, 3, 22, 0,
        107, 3, 21, 0, 107, 3, 21, 0, 108, 3, 20, 0, 108, 3, 19, 0, 110, 3, 18, 0, 111, 3, 16, 0, 113, 3, 14, 0,
        115, 3, 12, 0, 118, 3, 9, 0, 122, 3, 2, 0, 2591
    ]

    static let referenceCells: [Int32] = [
        0, 2725, 1, 6, 0, 116, 1, 18, 0, 107, 1, 24, 0, 102, 1, 28, 0, 98, 1, 32, 0, 94, 1, 34, 0, 93, 1, 35, 0, 5,
        2, 6, 0, 80, 1, 37, 2, 1, 0, 3, 2, 10, 0, 76, 1, 37, 2, 1, 0, 3, 2, 14, 0, 73, 1, 36, 2, 2, 0, 2, 2, 16, 0,
        71, 1, 37, 2, 2, 0, 1, 2, 19, 0, 68, 1, 38, 2, 23, 0, 67, 1, 38, 2, 25, 0, 64, 1, 39, 2, 26, 0, 63, 1, 39,
        2, 27, 0, 61, 1, 40, 2, 27, 0, 61, 1, 40, 2, 28, 0, 60, 1, 40, 2, 29, 0, 59, 1, 40, 2, 29, 0, 59, 1, 39, 2,
        31, 0, 58, 1, 39, 2, 31, 0, 58, 1, 39, 2, 32, 0, 57, 1, 39, 2, 32, 0, 58, 1, 38, 2, 32, 0, 58, 1, 37, 2, 34,
        0, 58, 1, 36, 2, 34, 0, 58, 1, 36, 2, 34, 0, 59, 1, 35, 2, 34, 0, 60, 1, 34, 2, 34, 0, 60, 1, 34, 2, 34, 0,
        61, 1, 33, 2, 34, 0, 63, 1, 31, 2, 33, 0, 65, 1, 30, 2, 33, 0, 67, 1, 28, 2, 33, 0, 69, 1, 22, 0, 1, 1, 2,
        2, 33, 0, 72, 1, 20, 0, 2, 2, 34, 0, 75, 1, 15, 0, 4, 2, 33, 0, 82, 1, 6, 0, 7, 2, 32, 0, 97, 2, 30, 0, 99,
        2, 28, 0, 102, 2, 25, 0, 104, 2, 22, 0, 109, 2, 17, 0, 114, 2, 12, 0, 1043, 3, 1, 0, 122, 3, 12, 0, 114, 3,
        16, 0, 110, 3, 20, 0, 107, 3, 22, 0, 105, 3, 25, 0, 102, 3, 27, 0, 100, 3, 29, 0, 98, 3, 31, 0, 97, 3, 32,
        0, 95, 3, 33, 0, 95, 3, 34, 0, 93, 3, 35, 0, 93, 3, 36, 0, 92, 3, 37, 0, 90, 3, 38, 0, 90, 3, 38, 0, 90, 3,
        39, 0, 89, 3, 39, 0, 89, 3, 39, 0, 89, 3, 39, 0, 89, 3, 40, 0, 88, 3, 40, 0, 88, 3, 40, 0, 88, 3, 40, 0, 89,
        3, 39, 0, 89, 3, 39, 0, 89, 3, 39, 0, 89, 3, 39, 0, 90, 3, 38, 0, 90, 3, 38, 0, 90, 3, 37, 0, 92, 3, 36, 0,
        93, 3, 35, 0, 93, 3, 34, 0, 95, 3, 33, 0, 96, 3, 31, 0, 97, 3, 31, 0, 98, 3, 29, 0, 100, 3, 27, 0, 102, 3,
        25, 0, 105, 3, 22, 0, 107, 3, 20, 0, 110, 3, 16, 0, 114, 3, 12, 0, 121, 3, 2, 0, 1310
    ]

    private func decode(_ rle: [Int32]) -> [Int32] {
        var out = [Int32]()
        for k in stride(from: 0, to: rle.count, by: 2) {
            out += [Int32](repeating: rle[k], count: Int(rle[k + 1]))
        }
        return out
    }

    func testMatchesReferenceImplementation() {
        let scene = SyntheticCells.make(seed: 17, width: 128, height: 128, specs: Self.crossCheckSpecs)
        // The Python generator produced the same pixels (sum of the DAPI plane as a fingerprint).
        XCTAssertEqual(scene.dapi.pixels.reduce(0.0) { $0 + Double($1) }, 417420.5130252838, accuracy: 1e-6)
        let p = SegmentationParameters()
        let nuclei = Segmentation.segmentNuclei(scene.dapi, pixelSizeMicrons: scene.pixelSizeMicrons, p,
                                                isCancelled: { false })
        let expectedNuclei = decode(Self.referenceNuclei)
        XCTAssertEqual(expectedNuclei.count, 128 * 128)
        XCTAssertEqual(nuclei.labels, expectedNuclei)
        let cytoplasm = Segmentation.cytoplasmImage(red: scene.red, green: scene.green)
        XCTAssertEqual(cytoplasm.pixels.reduce(0.0) { $0 + Double($1) }, 3728.55656019412, accuracy: 1e-6)
        let cells = Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, p)
        var labels = [Int32](repeating: 0, count: 128 * 128)
        for cell in cells { for i in 0..<labels.count where cell.bits[i] { labels[i] = Int32(cell.id) } }
        let expectedCells = decode(Self.referenceCells)
        let mismatches = (0..<labels.count).filter { labels[$0] != expectedCells[$0] }.count
        XCTAssertEqual(mismatches, 0, "cell pixels differing from the reference")
    }
}
