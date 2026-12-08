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
}
