import XCTest
@testable import LIFAnalysis

/// CellProfiler's loading scale chosen from the sample size, and the float32 pieces of the `.cellProfiler` path.
final class IntensityScaleTests: XCTestCase {
    func testScaleByBytesPerSample() {
        XCTAssertEqual(IntensityScale.bioFormats(bytesPerSample: 1), .cellProfiler(rawMaximum: 255))
        // 12-bit Leica data arrives in 2-byte samples; python-bioformats divides uint16 by 65535 (no
        // MaxSampleValue from the LIF reader).
        XCTAssertEqual(IntensityScale.bioFormats(bytesPerSample: 2), .cellProfiler(rawMaximum: 65535))
        // 32-bit integer (Bio-Formats scale 2^32) and float (scale 1) samples: documented fallback to Double.
        XCTAssertEqual(IntensityScale.bioFormats(bytesPerSample: 4), .rawDouble)
        XCTAssertEqual(IntensityScale.bioFormats(bytesPerSample: 8), .rawDouble)
        XCTAssertEqual(IntensityScale.bioFormats(bytesPerSample: 0), .rawDouble)
        XCTAssertNil(IntensityScale.rawDouble.rawMaximum)
        XCTAssertEqual(IntensityScale.cellProfiler(rawMaximum: 255).rawMaximum, 255)
    }

    func testLoadIsFloat32Division() {
        let plane = Image2D<Float>(width: 4, height: 1, pixels: [0, 1, 128, 255])
        let loaded = IntensityScale.cellProfiler(rawMaximum: 255).load(plane)
        XCTAssertEqual(loaded.pixels, [0, Double(Float(1) / 255), Double(Float(128) / 255), 1])
        XCTAssertEqual(IntensityScale.rawDouble.load(plane).pixels, [0, 1, 128, 255])
    }

    func testFloat32OtsuReturnsAFloat32Centre() {
        let values = (0..<1000).map { Double(Float(Double(($0 * 37) % 251) / 255)) }
        let t32 = SegOtsu.threshold(values, float32: true)
        XCTAssertEqual(t32, Double(Float(t32)), "a float32 bin centre")
        let t64 = SegOtsu.threshold(values)
        XCTAssertEqual(t32, t64, accuracy: 1e-6)
    }

    func testFloat32CytoplasmIsFloat32AndHandlesAnEmptyChannel() {
        let scale = IntensityScale.cellProfiler(rawMaximum: 255)
        let red = Image2D<Float>(width: 8, height: 8, pixels: (0..<64).map { Float($0 % 13) * 10 })
        let zero = Image2D<Float>(width: 8, height: 8, repeating: 0)
        let c = Segmentation.cytoplasmImage(red: red, redScale: scale, green: zero, greenScale: scale)
        XCTAssertTrue(c.pixels.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        XCTAssertTrue(Segmentation.cytoplasmImage(red: zero, redScale: scale, green: zero, greenScale: scale)
            .pixels.allSatisfy { $0 == 0 })
        // Close to the Double path (they differ only by float32 rounding).
        let d = Segmentation.cytoplasmImage(red: red, redScale: .rawDouble, green: zero, greenScale: .rawDouble)
        for (a, b) in zip(c.pixels, d.pixels) { XCTAssertEqual(a, b, accuracy: 1e-6) }
    }
}
