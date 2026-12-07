import XCTest
@testable import LIFKit

final class SmokeTests: XCTestCase {
    func testModuleLinks() {
        XCTAssertEqual(LIFKit.version, "1.0.1")
    }
}
