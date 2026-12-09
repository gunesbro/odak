import Foundation
import XCTest
@testable import LIFAnalysis

/// The ported building blocks against values computed with SciPy / scikit-image (references in the comments
/// were produced by `scipy.ndimage` and `skimage.filters` on the same inputs).
final class SegmentationPortTests: XCTestCase {
    /// v(i, j) = (7i + 13j) mod 17 + (ij mod 5)/4 on a 7×9 image.
    private func referenceImage() -> SegImage {
        let height = 7, width = 9
        var image = SegImage(width: width, height: height)
        for i in 0..<height {
            for j in 0..<width {
                image.pixels[i * width + j] = Double((i * 7 + j * 13) % 17) + Double(i * j % 5) * 0.25
            }
        }
        return image
    }

    func testDeterministicExpMatchesLibmClosely() {
        for k in -400...20 {
            let x = Double(k) * 0.137
            let ours = SegMath.exp(x)
            let reference = exp(x)
            XCTAssertLessThanOrEqual(abs(ours - reference), 2 * reference.ulp, "x = \(x)")
        }
        XCTAssertEqual(SegMath.exp(0), 1)
        XCTAssertEqual(SegMath.exp(-1000), 0)
    }

    func testOtsuMatchesScikitImage() {
        // skimage.filters.threshold_otsu(np.array([0, 0, 0, 10, 10, 10.])) == 0.01953125
        XCTAssertEqual(SegOtsu.threshold([0, 0, 0, 10, 10, 10]), 0.01953125)
        // threshold_otsu([(i*i) % 97 + (i % 7) * 0.125 for i in range(500)]) == 44.78466796875
        let values = (0..<500).map { Double(($0 * $0) % 97) + Double($0 % 7) * 0.125 }
        XCTAssertEqual(SegOtsu.threshold(values), 44.78466796875)
        XCTAssertEqual(SegOtsu.threshold([]), 0)
        XCTAssertEqual(SegOtsu.threshold([3, 3, 3]), 3)
    }

    func testGaussianMatchesScipy() {
        // scipy.ndimage._filters._gaussian_kernel1d(1.0, 0, 4)[4:]
        let expected = [0.39894346935609776, 0.24197144565660073, 0.05399112742070441,
                        0.0044318616200312655, 0.00013383062461474175]
        let kernel = SegFilters.scipyGaussianHalfKernel(sigma: 1)
        XCTAssertEqual(kernel.count, 5)
        for (a, b) in zip(kernel, expected) { XCTAssertEqual(a, b, accuracy: 1e-16) }
        // gaussian_filter(img, 1.0, mode="constant", cval=0) at [2,3], [0,0], [6,8]
        let g = SegFilters.scipyGaussian(referenceImage(), sigma: 1)
        XCTAssertEqual(g.pixels[2 * 9 + 3], 8.95493747493269, accuracy: 1e-12)
        XCTAssertEqual(g.pixels[0], 3.0251351072428845, accuracy: 1e-12)
        XCTAssertEqual(g.pixels[6 * 9 + 8], 4.351396784152015, accuracy: 1e-12)
    }

    func testCellProfilerSmoothMatchesReference() {
        // IdentifyPrimaryObjects.smooth_image with a minimum diameter of 5 px (filter size 2.35·5/3.5)
        let s = SegFilters.cellProfilerSmooth(referenceImage(), filterSize: 2.35 * 5 / 3.5)
        XCTAssertEqual(s.pixels[2 * 9 + 3], 9.872143827147118, accuracy: 1e-12)
        XCTAssertEqual(s.pixels[0], 5.552211958863691, accuracy: 1e-12)
        XCTAssertEqual(s.pixels[6 * 9 + 8], 9.041974025696508, accuracy: 1e-12)
        XCTAssertEqual(1.3488 / 0.6744 / 2.0, 1.0)
    }

    func testMapCoordinatesMatchesScipy() {
        let image = referenceImage()
        let factor = 10.0 / 16
        let rows = (0..<Int((7 * factor).rounded(.up))).map { Double($0) / factor }
        let cols = (0..<Int((9 * factor).rounded(.up))).map { Double($0) / factor }
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(cols.count, 6)
        // map_coordinates(img, mgrid / 0.625) (order 3, mode constant)
        let r = SegSpline.sampleCubic(coefficients: SegSpline.splineFilter(image), rowCoordinates: rows,
                                      columnCoordinates: cols)
        XCTAssertEqual(r.pixels[1 * 6 + 2], 7.851293517797669, accuracy: 1e-9)
        XCTAssertEqual(r.pixels[0], 3.114241966021011e-15, accuracy: 1e-9)
        XCTAssertEqual(r.pixels[4 * 6 + 5], 0)
        XCTAssertEqual(r.pixels[3 * 6 + 4], 7.531051788739093, accuracy: 1e-9)
        // order 0 on labels (img > 8) * (column + 1)
        var labels = [Int32](repeating: 0, count: 63)
        for i in 0..<63 where image.pixels[i] > 8 { labels[i] = Int32(i % 9 + 1) }
        let nearest = SegSpline.sampleNearest(labels, width: 9, height: 7, rowCoordinates: rows, columnCoordinates: cols)
        XCTAssertEqual(nearest, [0, 3, 0, 6, 7, 0, 1, 0, 0, 6, 0, 9, 0, 3, 4, 0, 7, 0, 0, 3, 0, 6, 7, 0, 0, 0, 0, 0, 0, 0])
        // up-sampling a binary small image back to 7×9 (both axes scaled by 7 / 5)
        var small = SegImage(width: 6, height: 5)
        small.pixels[1 * 6 + 2] = 1
        small.pixels[3 * 6 + 1] = 1
        let inverse = 7.0 / 5.0
        let up = SegSpline.sampleCubic(coefficients: SegSpline.splineFilter(small),
                                       rowCoordinates: (0..<7).map { Double($0) / inverse },
                                       columnCoordinates: (0..<9).map { Double($0) / inverse })
        XCTAssertEqual(up.pixels[2 * 9 + 3], 0.7087604394240411, accuracy: 1e-9)
        XCTAssertEqual(up.pixels[5 * 9 + 2], 0.2809306599277747, accuracy: 1e-9)
        let above = up.pixels.enumerated().filter { $0.element > 0.5 }.map(\.offset)
        XCTAssertEqual(above, [1 * 9 + 3, 2 * 9 + 3, 4 * 9 + 1, 4 * 9 + 2])
    }

    func testCubicThresholdShortcutMatchesFullEvaluation() {
        var rng = SyntheticRandom(seed: 4)
        for _ in 0..<20 {
            let w = 3 + Int(rng.next() * 30), h = 3 + Int(rng.next() * 30)
            let small = SegImage(width: w, height: h, pixels: (0..<(w * h)).map { _ in rng.next() < 0.08 ? 1 : 0 })
            let coefficients = SegSpline.splineFilter(small)
            let factor = 1.6
            let rows = (0..<Int(Double(h) * factor)).map { Double($0) / factor }
            let cols = (0..<Int(Double(w) * factor)).map { Double($0) / factor }
            let full = SegSpline.sampleCubic(coefficients: coefficients, rowCoordinates: rows, columnCoordinates: cols)
            let fast = SegSpline.sampleCubicExceeds(coefficients: coefficients, rowCoordinates: rows,
                                                    columnCoordinates: cols, threshold: 0.5)
            XCTAssertEqual(fast, full.pixels.map { $0 > 0.5 })
        }
    }

    func testLabelingNumbersInRasterOrderLikeScipy() {
        // scipy.ndimage.label(a, ones((3, 3)))
        let a: [Bool] = [0, 0, 0, 1, 1, 0, 0, 1, 1, 0, 1, 1, 0, 0, 0, 0, 0, 1, 0, 1].map { $0 == 1 }
        let (labels, count) = SegLabeling.label(a, width: 4, height: 5, eightConnected: true)
        XCTAssertEqual(count, 4)
        XCTAssertEqual(labels, [0, 0, 0, 1, 2, 0, 0, 1, 2, 0, 1, 1, 0, 0, 0, 0, 0, 3, 0, 4])
        // A U shape merges two provisional labels into the smaller one.
        let u: [Bool] = [0, 1, 0, 0, 1, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0].map { $0 == 1 }
        let (ul, uc) = SegLabeling.label(u, width: 5, height: 3, eightConnected: false)
        XCTAssertEqual(uc, 1)
        XCTAssertEqual(ul, [0, 1, 0, 0, 1, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0])
        XCTAssertEqual(SegLabeling.relabel([0, 5, 5, 9, 0, 2]).labels, [0, 2, 2, 3, 0, 1])
    }

    func testLabelingAgreesWithFloodFillOnRandomMasks() {
        var rng = SyntheticRandom(seed: 8)
        for trial in 0..<60 {
            let width = 1 + Int(rng.next() * 25), height = 1 + Int(rng.next() * 25)
            let density = rng.next()
            let mask = (0..<(width * height)).map { _ in rng.next() < density }
            for eight in [false, true] {
                // Reference: flood fill from each unlabelled pixel in raster order.
                var expected = [Int32](repeating: 0, count: mask.count)
                var next: Int32 = 0
                for start in 0..<mask.count where mask[start] && expected[start] == 0 {
                    next += 1
                    expected[start] = next
                    var stack = [start]
                    while let p = stack.popLast() {
                        let x = p % width, y = p / width
                        for dy in -1...1 {
                            for dx in -1...1 where (dx != 0 || dy != 0) && (eight || dx == 0 || dy == 0) {
                                let nx = x + dx, ny = y + dy
                                guard nx >= 0, ny >= 0, nx < width, ny < height else { continue }
                                let q = ny * width + nx
                                if mask[q] && expected[q] == 0 {
                                    expected[q] = next
                                    stack.append(q)
                                }
                            }
                        }
                    }
                }
                let (labels, count) = SegLabeling.label(mask, width: width, height: height, eightConnected: eight)
                XCTAssertEqual(labels, expected, "trial \(trial), eight \(eight)")
                XCTAssertEqual(count, Int(next))
            }
        }
    }

    func testFillLabeledHoles() {
        // A ring around one hole pixel is filled.
        let ring: [Int32] = [0, 0, 0, 0, 0,
                             0, 1, 1, 1, 0,
                             0, 1, 0, 1, 0,
                             0, 1, 1, 1, 0,
                             0, 0, 0, 0, 0]
        XCTAssertEqual(SegMorphology.fillLabeledHoles(ring, width: 5, height: 5)[12], 1)
        // A gap bounded by two different objects is not a hole.
        let two: [Int32] = [1, 1, 1, 2, 2,
                            1, 0, 0, 0, 2,
                            1, 1, 1, 2, 2]
        XCTAssertEqual(SegMorphology.fillLabeledHoles(two, width: 5, height: 3), two)
        // A hole touching the image edge is not a hole.
        let open: [Int32] = [1, 0, 1, 1, 1, 1, 1, 1, 1]
        XCTAssertEqual(SegMorphology.fillLabeledHoles(open, width: 3, height: 3), open)
        // size_fn: holes of area ≥ 2 are kept.
        var big = [Int32](repeating: 1, count: 25)
        big[6] = 0
        big[7] = 0
        big[18] = 0
        let filled = SegMorphology.fillLabeledHoles(big, width: 5, height: 5, sizeFn: { size, _ in size < 2 })
        XCTAssertEqual(filled[6], 0)
        XCTAssertEqual(filled[7], 0)
        XCTAssertEqual(filled[18], 1)
        // Nested: object 2 inside a hole of object 1 → the whole hole (with 2) becomes 1.
        var nested = [Int32](repeating: 1, count: 49)
        for y in 1...5 { for x in 1...5 { nested[y * 7 + x] = 0 } }
        nested[3 * 7 + 3] = 2
        let n = SegMorphology.fillLabeledHoles(nested, width: 7, height: 7)
        XCTAssertTrue(n.allSatisfy { $0 == 1 })
        // centrosome.cpmorphology.fill_labeled_holes on a 12×12 quadrant pattern with diagonal gaps:
        // labels = 0 where (i + j) mod 4 == 1, else 1 + i/6 + 2·(j/6)
        var quad = [Int32](repeating: 0, count: 144)
        for i in 0..<12 { for j in 0..<12 where (i + j) % 4 != 1 { quad[i * 12 + j] = Int32(1 + i / 6 + 2 * (j / 6)) } }
        let expectedQuad: [Int32] = [1, 0, 1, 1, 1, 0, 3, 3, 3, 0, 3, 3, 0, 1, 1, 1, 1, 1, 3, 3, 3, 3, 3, 3, 1, 1, 1, 1, 1,
                                     1, 3, 3, 3, 3, 3, 0, 1, 1, 1, 1, 1, 1, 0, 3, 3, 3, 3, 3, 1, 1, 1, 1, 1, 0, 3, 3, 3, 3,
                                     3, 3, 0, 1, 1, 1, 0, 1, 3, 3, 0, 3, 3, 3, 2, 2, 2, 0, 2, 2, 4, 0, 4, 4, 4, 0, 2, 2, 2,
                                     2, 2, 2, 0, 4, 4, 4, 4, 4, 2, 2, 2, 2, 2, 0, 4, 4, 4, 4, 4, 4, 0, 2, 2, 2, 2, 2, 4, 4,
                                     4, 4, 4, 4, 2, 2, 2, 2, 2, 2, 4, 4, 4, 4, 4, 0, 2, 2, 0, 2, 2, 2, 0, 4, 4, 4, 0, 4]
        XCTAssertEqual(SegMorphology.fillLabeledHoles(quad, width: 12, height: 12), expectedQuad)
        // ... and as a binary image with size_fn = size < 2: these pixels change
        let binaryFilled = SegMorphology.fillHoles(quad.map { $0 > 0 }, width: 12, height: 12, sizeFn: { size, _ in size < 2 })
        let changed = (0..<144).filter { binaryFilled[$0] != (quad[$0] > 0) }
        XCTAssertEqual(changed, [16, 20, 27, 31, 38, 42, 46, 49, 53, 57, 64, 68, 75, 79, 86, 90, 94, 97, 101, 105, 112,
                                 116, 123, 127])
        // With a mask only the masked background is written.
        let masked = SegMorphology.fillLabeledHoles(ring, width: 5, height: 5, mask: ring.map { $0 == 0 })
        XCTAssertEqual(masked[12], 1)
    }

    func testBinaryShrinkReducesBlobsToPoints() {
        var image = [Bool](repeating: false, count: 100)
        for y in 2...5 { for x in 1...4 { image[y * 10 + x] = true } }   // 4×4 block
        image[8 * 10 + 8] = true                                          // single pixel
        for x in 6...8 { image[1 * 10 + x] = true }                       // short line
        let shrunk = SegMorphology.binaryShrink(image, width: 10, height: 10)
        // centrosome.cpmorphology.binary_shrink gives (1, 7), (3, 2), (8, 8)
        XCTAssertEqual(shrunk.enumerated().filter(\.element).map(\.offset), [17, 32, 88])
        // ... and on bits[i][j] = (7i² + 3j + ij) mod 5 < 2 (12×12): flat indices 10, 13, 18, 65, 125
        var formula = [Bool](repeating: false, count: 144)
        for i in 0..<12 { for j in 0..<12 { formula[i * 12 + j] = (i * i * 7 + j * 3 + i * j) % 5 < 2 } }
        let reduced = SegMorphology.binaryShrink(formula, width: 12, height: 12)
        XCTAssertEqual(reduced.enumerated().filter(\.element).map(\.offset), [10, 13, 18, 65, 125])
    }

    func testIsLocalMaximumKeepsPlateausAndRespectsLabels() {
        let image: [Double] = [1, 2, 2, 1, 5,
                               0, 1, 1, 0, 4]
        let labels: [Int32] = [1, 1, 1, 1, 2,
                               1, 1, 1, 1, 2]
        let maxima = SegMorphology.isLocalMaximum(image, labels: labels, width: 5, height: 2,
                                                  footprint: SegMorphology.diskOffsets(radius: 1.5))
        XCTAssertEqual(maxima.enumerated().filter(\.element).map(\.offset), [1, 2, 4])
        XCTAssertEqual(SegMorphology.diskOffsets(radius: 1).count, 4)
        XCTAssertEqual(SegMorphology.diskOffsets(radius: 6.5).count, 136)
    }

    func testWatershedSplitsAtTheValleyAndBreaksTiesByAge() {
        // Two basins (markers at both ends) meeting at the bright ridge in the middle.
        let image: [Double] = [0, 1, 2, 3, 9, 3, 2, 1, 0]
        let markers: [Int32] = [1, 0, 0, 0, 0, 0, 0, 0, 2]
        let out = SegWatershed.watershed(image: image, markers: markers, mask: [Bool](repeating: true, count: 9),
                                         width: 9, height: 1, isCancelled: { false })
        XCTAssertEqual(Array(out[0...3]), [1, 1, 1, 1])
        XCTAssertEqual(Array(out[5...8]), [2, 2, 2, 2])
        // The ridge pixel is pushed by the label popped first on equal values: marker 1 (raster order).
        XCTAssertEqual(out[4], 1)
        // Masked pixels stay 0.
        var mask = [Bool](repeating: true, count: 9)
        mask[2] = false
        let masked = SegWatershed.watershed(image: image, markers: markers, mask: mask, width: 9, height: 1,
                                            isCancelled: { false })
        XCTAssertEqual(masked[2], 0)
        XCTAssertEqual(masked[1], 1)
    }

    func testPropagationStaysInMaskAndReachesEveryConnectedPixel() {
        let width = 40, height = 30
        var rng = SyntheticRandom(seed: 11)
        let image = (0..<(width * height)).map { _ in rng.uniform(0, 1) }
        var mask = [Bool](repeating: false, count: width * height)
        for y in 0..<height { for x in 0..<width where (x - 15) * (x - 15) + (y - 15) * (y - 15) < 120 || (x > 25 && y < 20) {
            mask[y * width + x] = true
        } }
        mask[3 * width + 38] = true   // reachable via the right block
        mask[28 * width + 2] = true   // isolated pixel: unreachable
        var seeds = [Int32](repeating: 0, count: width * height)
        seeds[15 * width + 15] = 1
        seeds[5 * width + 30] = 2
        let out = SegPropagation.propagate(image: image, labels: seeds, mask: mask, width: width, height: height,
                                           weight: 0.05, isCancelled: { false })
        let reachable = SegLabeling.label(mask, width: width, height: height, eightConnected: true).labels
        let seededComponents = Set([reachable[15 * width + 15], reachable[5 * width + 30]])
        for i in 0..<out.count {
            if out[i] != 0 { XCTAssertTrue(mask[i] || seeds[i] != 0, "pixel \(i) outside the mask") }
            if mask[i] && seededComponents.contains(reachable[i]) { XCTAssertNotEqual(out[i], 0, "pixel \(i) not reached") }
        }
        XCTAssertEqual(out[28 * width + 2], 0)
        // Deterministic.
        let again = SegPropagation.propagate(image: image, labels: seeds, mask: mask, width: width, height: height,
                                             weight: 0.05, isCancelled: { false })
        XCTAssertEqual(out, again)
    }

    func testPropagationTiesFollowTheQueueOrder() {
        // Flat image, two seeds symmetric about column 3: the middle column is equidistant. centrosome pops equal
        // distances by (label, row, column), so label 1 reaches it first.
        let width = 7, height = 1
        let image = [Double](repeating: 0.5, count: 7)
        var seeds = [Int32](repeating: 0, count: 7)
        seeds[0] = 1
        seeds[6] = 2
        let out = SegPropagation.propagate(image: image, labels: seeds, mask: [Bool](repeating: true, count: 7),
                                           width: width, height: height, weight: 1, isCancelled: { false })
        XCTAssertEqual(out, [1, 1, 1, 1, 2, 2, 2])
        // Seeds outside the mask keep their label but do not grow.
        var mask = [Bool](repeating: true, count: 7)
        mask[0] = false
        let blocked = SegPropagation.propagate(image: image, labels: seeds, mask: mask, width: width, height: height,
                                               weight: 1, isCancelled: { false })
        XCTAssertEqual(blocked, [1, 2, 2, 2, 2, 2, 2])
    }
}
