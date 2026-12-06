import XCTest
import CoreGraphics
import LIFRender

final class ScaleBarTests: XCTestCase {
    func testNiceLength() {
        XCTAssertEqual(ScaleBar.niceLengthMicrons(imageWidthMicrons: 145.3), 20, accuracy: 1e-9)
        XCTAssertEqual(ScaleBar.niceLengthMicrons(imageWidthMicrons: 387.5), 50, accuracy: 1e-9)
        XCTAssertEqual(ScaleBar.niceLengthMicrons(imageWidthMicrons: 1000), 100, accuracy: 1e-9)
    }

    static func whiteImage(size: Int, grey: CGFloat = 1) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: grey, green: grey, blue: grey, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()!
    }

    /// RGBA bytes, top row first.
    static func rgba(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    func testScaleBarDrawsBottomRight() {
        let source = Self.whiteImage(size: 256, grey: 0.5)
        let out = ScaleBar.draw(on: source, pixelSizeMicrons: 1)
        XCTAssertEqual(out.width, 256)
        XCTAssertEqual(out.height, 256)
        let before = Self.rgba(source), after = Self.rgba(out)
        func isBlack(_ px: [UInt8], x: Int, y: Int) -> Bool { px[(y * 256 + x) * 4] < 64 }

        var dark = 0
        for y in 224..<256 { for x in 192..<256 where isBlack(after, x: x, y: y) { dark += 1 } }
        XCTAssertGreaterThan(dark, 0, "outline pixels expected in the bottom-right 64x32 region")

        for y in 0..<128 { for x in 0..<128 {
            XCTAssertEqual(after[(y * 256 + x) * 4], before[(y * 256 + x) * 4])
        } }
        // Bar interior (50 px wide, 2 px thick, 6 px margin) is white on the mid-grey background.
        XCTAssertTrue((248...249).contains { after[($0 * 256 + 225) * 4] == 255 }, "white bar pixel expected")
        // The input image is untouched (still all white at the bar location).
        XCTAssertEqual(Self.rgba(source)[(249 * 256 + 225) * 4], 128, accuracy: 1)
    }
}
