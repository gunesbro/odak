import XCTest
@testable import LIFAnalysis

/// Find Maxima cases worked out by hand from MaximumFinder.java (1.54f): candidates sorted by value (ties by
/// decreasing pixel offset), flood fill down to v0 − prominence, non-strict, edge maxima kept, ROI rectangle for
/// candidates and mask for the output.
final class MaximumFinderTests: XCTestCase {
    typealias P = MaximumFinder.Point

    func image(_ values: [(x: Int, y: Int, v: Float)], width: Int = 5, height: Int = 5) -> Image2D<Float> {
        var image = Image2D<Float>(width: width, height: height, repeating: 0)
        for p in values { image[p.x, p.y] = p.v }
        return image
    }

    func mask(_ inside: (Int, Int) -> Bool, width: Int = 5, height: Int = 5) -> CellMask {
        CellMask(id: 1, width: width, height: height,
                 bits: (0..<width * height).map { inside($0 % width, $0 / width) })
    }

    func find(_ image: Image2D<Float>, _ prominence: Double, roi: CellMask? = nil) -> [P] {
        MaximumFinder.findMaxima(image, prominence: prominence, roi: roi) ?? [P(x: -1, y: -1)]
    }

    func testProminenceDecidesWhichPeaksSurvive() {
        let img = image([(1, 1, 5), (3, 1, 3), (4, 4, 9)])
        // Each peak's flood stays on itself (neighbours 0 < v − 2): all three, highest first; the corner peak counts.
        XCTAssertEqual(find(img, 2), [P(x: 4, y: 4), P(x: 1, y: 1), P(x: 3, y: 1)])
        // 3 − 4 < 0: the 3's flood spreads over the zeros into the already processed 5 → not a maximum.
        XCTAssertEqual(find(img, 4), [P(x: 4, y: 4), P(x: 1, y: 1)])
        // 5 − 5 = 0 ≤ 0: the 5 reaches the processed 9 → only the highest remains (non-strict keeps it).
        XCTAssertEqual(find(img, 5), [P(x: 4, y: 4)])
    }

    func testPlateauGivesOnePointNearestItsCentre() {
        // Four equal pixels: processed from the highest offset (2,2); all are EQUAL, centroid (1.5,1.5), all at
        // distance² 0.5 → the first listed, (2,2), is the single point.
        let img = image([(1, 1, 7), (2, 1, 7), (1, 2, 7), (2, 2, 7)])
        XCTAssertEqual(find(img, 1), [P(x: 2, y: 2)])
    }

    func testEqualPeaksAreOrderedByDecreasingOffsetAndMergeWhenProminenceIsLarge() {
        let img = image([(1, 1, 5), (3, 3, 5)])
        XCTAssertEqual(find(img, 1), [P(x: 3, y: 3), P(x: 1, y: 1)])
        // Prominence 10: the first flood covers the whole image including the other 5 (EQUAL); centroid (2,2),
        // both at distance² 2 → the first listed, (3,3).
        XCTAssertEqual(find(img, 10), [P(x: 3, y: 3)])
    }

    func testFlatImageAndSinglePixelRoiHaveNoMaxima() {
        XCTAssertEqual(find(Image2D(width: 5, height: 5, repeating: 3), 0), [])
        let img = image([(2, 2, 9)])
        XCTAssertEqual(find(img, 0, roi: mask { $0 == 2 && $1 == 2 }), [])      // max == min in a 1×1 rectangle
        XCTAssertEqual(find(img, 0, roi: mask { _, _ in false }), [])            // empty cell
        let wrongSize = CellMask(id: 1, width: 4, height: 4, bits: [Bool](repeating: true, count: 16))
        XCTAssertEqual(find(img, 0, roi: wrongSize), [])
    }

    func testHigherNeighbourJustOutsideTheRoiHidesTheEdgePeak() {
        let img = image([(2, 2, 6), (3, 2, 7)])
        let left = mask { x, _ in x <= 2 }
        // (2,2) has a higher neighbour (3,2) outside the rectangle → not even a candidate.
        XCTAssertEqual(find(img, 2, roi: left), [])
        XCTAssertEqual(find(img, 2), [P(x: 3, y: 2)])
    }

    func testPeakOnTheRoiEdgeIsKeptAndFloodLeavesTheRoi() {
        let img = image([(2, 2, 6), (4, 2, 9)])
        let left = mask { x, _ in x <= 2 }
        XCTAssertEqual(find(img, 2, roi: left), [P(x: 2, y: 2)])
        // 6 − 7 < 0: the flood leaves the ROI over the zeros and meets the higher 9 → no maximum.
        XCTAssertEqual(find(img, 7, roi: left), [])
    }

    func testMaskedOutMaximumInsideTheRectangleStillCounts() {
        // L-shaped cell (columns 0–1 and row 0): its bounding rectangle is the whole image, so the 8 at (3,3) is
        // processed first, but it is not in the mask and is not output.
        let img = image([(3, 3, 8), (1, 3, 5)])
        let lShape = mask { x, y in x <= 1 || y == 0 }
        XCTAssertEqual(find(img, 3, roi: lShape), [P(x: 1, y: 3)])
        // With prominence 6 the 5's flood reaches the processed 8 → nothing, although the 8 is not in the cell.
        XCTAssertEqual(find(img, 6, roi: lShape), [])
    }

    func testCornerPeakInsideRoiIsNotExcluded() {
        let img = image([(0, 0, 4), (4, 4, 2)])
        XCTAssertEqual(find(img, 1, roi: mask { x, y in x + y <= 2 }), [P(x: 0, y: 0)])
        XCTAssertEqual(find(img, 1), [P(x: 0, y: 0), P(x: 4, y: 4)])
    }

    func testSortingErrorRestartsFromTheHigherPeak() {
        // The 1e6 pixel makes the sort buckets 5e-4 wide, so 100 and 100.0001 share a bucket and are visited by
        // decreasing offset: (3,3) = 100 first. Its flood (≥ 95) reaches 100.0001 via the 99 — higher, but within
        // maxSortingError (5.5e-4) — so it restarts from (1,3). ImageJ 1.54f gives "0,0 1,3" (checked with Java).
        var img = image([(1, 3, 100.0001), (2, 3, 99), (3, 3, 100)], width: 6, height: 5)
        img[0, 0] = 1e6
        XCTAssertEqual(find(img, 5), [P(x: 0, y: 0), P(x: 1, y: 3)])
    }

    func testReusedWorkspaceGivesFreshResults() throws {
        // detect reuses one workspace per worker; each call must clear exactly what it marked.
        var px = [Float](repeating: 0, count: 30 * 20)
        var state: UInt64 = 7
        for i in px.indices {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            px[i] = Float(state >> 40 & 0xff) / 8
        }
        let img = Image2D(width: 30, height: 20, pixels: px)
        let rois: [CellMask?] = [nil, mask({ x, _ in x < 12 }, width: 30, height: 20), mask({ x, y in x > 10 && y > 5 }, width: 30, height: 20)]
        let workspace = MaximumFinder.Workspace(count: 600)
        for _ in 0..<2 {
            for roi in rois {
                for prominence in [0.5, 3.0] {
                    let reused = try XCTUnwrap(MaximumFinder.findMaxima(img, prominence: prominence, roi: roi,
                                                                        workspace: workspace, isCancelled: { false }))
                    XCTAssertEqual(reused, find(img, prominence, roi: roi))
                    XCTAssertTrue(workspace.types.allSatisfy { $0 == 0 })
                }
            }
        }
    }

    func testCancellation() {
        let img = image([(1, 1, 5)])
        XCTAssertNil(MaximumFinder.findMaxima(img, prominence: 1, roi: nil, isCancelled: { true }))
    }
}
