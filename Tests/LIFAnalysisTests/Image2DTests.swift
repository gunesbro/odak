import XCTest
@testable import LIFAnalysis

final class Image2DTests: XCTestCase {
    func testSubscriptIsRowMajor() {
        var image = Image2D<Float>(width: 3, height: 2, repeating: 0)
        image[2, 1] = 7
        XCTAssertEqual(image.pixels[5], 7)
    }

    func testCellMaskAreaAndContains() {
        let mask = CellMask(id: 1, width: 2, height: 2, bits: [true, false, false, true])
        XCTAssertEqual(mask.area, 2)
        XCTAssertTrue(mask.contains(x: 1, y: 1))
        XCTAssertFalse(mask.contains(x: 1, y: 0))
        XCTAssertFalse(mask.contains(x: -1, y: 0))
        XCTAssertFalse(mask.contains(x: 2, y: 0))
    }

    func testCellMaskStoresATightBoundingBox() {
        var bits = [Bool](repeating: false, count: 6 * 5)
        bits[2 * 6 + 3] = true
        bits[3 * 6 + 4] = true
        let mask = CellMask(id: 7, width: 6, height: 5, bits: bits)
        XCTAssertEqual(mask.bounds, PixelRect(minX: 3, minY: 2, maxX: 5, maxY: 4))
        XCTAssertEqual(mask.localBits, [true, false, false, true])
        XCTAssertEqual(mask.area, 2)
        XCTAssertEqual(mask.bits, bits)
        XCTAssertTrue(mask.contains(x: 4, y: 3))
        XCTAssertFalse(mask.contains(x: 3, y: 3))
        XCTAssertFalse(mask.contains(x: 5, y: 3))
    }

    func testEmptyCellMask() {
        let mask = CellMask(id: 1, width: 4, height: 4, bits: [Bool](repeating: false, count: 16))
        XCTAssertEqual(mask.area, 0)
        XCTAssertTrue(mask.bounds.isEmpty)
        XCTAssertFalse(mask.contains(x: 0, y: 0))
        XCTAssertEqual(mask.bits.count, 16)
    }

    func testSettingBitsRebuildsTheBox() {
        var mask = CellMask(id: 1, width: 3, height: 3, bits: [Bool](repeating: false, count: 9))
        var bits = [Bool](repeating: false, count: 9)
        bits[8] = true
        mask.bits = bits
        XCTAssertEqual(mask.bounds, PixelRect(minX: 2, minY: 2, maxX: 3, maxY: 3))
        XCTAssertEqual(mask.area, 1)
    }
}
