import XCTest
import CoreGraphics
import ImageIO
import LIFKit
import LIFRender

final class ImageExporterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private let desc = ExportDescription(seriesName: "Series-Alpha", objective: "63x", pixelSizeMicrons: 0.5,
                                         zStepMicrons: 1.5, channelNames: ["DAPI", "GFP"])

    private func properties(_ url: URL, index: Int = 0) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
    }

    /// 4x4 image with distinct pixel values.
    private func patternImage() -> CGImage {
        var bytes = [UInt8]()
        for i in 0..<16 { bytes += [UInt8(i * 16), UInt8(255 - i * 16), UInt8(i * 7), 255] }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(width: 4, height: 4, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func testJPEGRoundTrip() throws {
        let url = dir.appendingPathComponent("a.jpg")
        try ImageExporter.writeRendered(ScaleBarTests.whiteImage(size: 32), to: url, format: .jpeg, quality: 0.9,
                                        description: desc)
        let props = try properties(url)
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 32)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 32)
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let text = (tiff?[kCGImagePropertyTIFFImageDescription] as? String)
            ?? (exif?[kCGImagePropertyExifUserComment] as? String) ?? ""
        XCTAssertTrue(text.contains("Series-Alpha"), "description missing: \(text)")
    }

    func testPNGLossless() throws {
        let url = dir.appendingPathComponent("a.png")
        let image = patternImage()
        try ImageExporter.writeRendered(image, to: url, format: .png, quality: 1, description: desc)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let back = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(ScaleBarTests.rgba(back), ScaleBarTests.rgba(image))
    }

    func testRawTIFF16Bit() throws {
        func plane(_ values: [UInt16]) -> LIFPlane {
            var bytes = [UInt8]()
            for v in values { bytes += [UInt8(v & 0xFF), UInt8(v >> 8)] }
            let full = Data(repeating: 0xEE, count: 9) + Data(bytes)
            return LIFPlane(width: 2, height: 2, bytesPerSample: 2, bitDepth: 16, rowBytes: 4, data: full[9...])
        }
        let url = dir.appendingPathComponent("raw.tif")
        try ImageExporter.writeRawTIFF(planes: [plane([0, 1000, 40000, 65535]), plane([5, 6, 7, 8])], to: url,
                                       description: desc)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(first.bitsPerComponent, 16)
        let props = try properties(url)
        let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let xres = try XCTUnwrap((tiff[kCGImagePropertyTIFFXResolution] as? NSNumber)?.doubleValue, "props: \(props)")
        XCTAssertEqual(xres, 1 / 0.5, accuracy: 1e-6, "tiff: \(tiff)")   // pixels per µm (ImageJ convention)
        let text = try XCTUnwrap(tiff[kCGImagePropertyTIFFImageDescription] as? String)
        XCTAssertTrue(text.contains("unit=micron"))
        XCTAssertTrue(text.contains("images=2"))
        XCTAssertTrue(text.contains("spacing=1.5"))
    }

    func testSeparateChannelFilenames() {
        var options = ExportOptions()
        options.channels = .separate
        let urls = ImageExporter.outputURLs(base: URL(fileURLWithPath: "/tmp/a.jpg"), options: options,
                                            channelNames: ["DAPI", "GFP"])
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a-DAPI.jpg", "a-GFP.jpg"])
        let odd = ImageExporter.outputURLs(base: URL(fileURLWithPath: "/tmp/a.jpg"), options: options,
                                           channelNames: ["Ch 1/2: x"])
        XCTAssertEqual(odd.map(\.lastPathComponent), ["a-Ch-1-2--x.jpg"])
        XCTAssertEqual(ImageExporter.outputURLs(base: URL(fileURLWithPath: "/tmp/a.jpg"), options: ExportOptions(),
                                                channelNames: ["DAPI"]).count, 1)
    }
}
