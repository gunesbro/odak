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

    /// Reads a page back as raw samples by drawing into a context that shares the image's colour space.
    private func samples(_ image: CGImage) throws -> [Int] {
        let bytesPerSample = image.bitsPerComponent / 8
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * bytesPerSample)
        let info: CGBitmapInfo = bytesPerSample == 2 ? .byteOrder16Little : []
        try bytes.withUnsafeMutableBytes { raw in
            let ctx = try XCTUnwrap(CGContext(data: raw.baseAddress, width: image.width, height: image.height,
                                              bitsPerComponent: image.bitsPerComponent,
                                              bytesPerRow: image.width * bytesPerSample,
                                              space: try XCTUnwrap(image.colorSpace), bitmapInfo: info.rawValue))
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return (0..<(image.width * image.height)).map { i in
            bytesPerSample == 2 ? Int(bytes[2 * i]) | Int(bytes[2 * i + 1]) << 8 : Int(bytes[i])
        }
    }

    private func plane(_ values: [UInt16], bytesPerSample: Int, bitDepth: Int) -> LIFPlane {
        var bytes = [UInt8]()
        for v in values {
            bytes.append(UInt8(v & 0xFF))
            if bytesPerSample == 2 { bytes.append(UInt8(v >> 8)) }
        }
        let full = Data(repeating: 0xEE, count: 9) + Data(bytes)
        return LIFPlane(width: 2, height: 2, bytesPerSample: bytesPerSample, bitDepth: bitDepth,
                        rowBytes: 2 * bytesPerSample, data: full[9...])
    }

    private func readPages(_ url: URL) throws -> [CGImage] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try (0..<CGImageSourceGetCount(source)).map { try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, $0, nil)) }
    }

    func testRawTIFF16Bit() throws {
        let url = dir.appendingPathComponent("raw.tif")
        try ImageExporter.writeRawTIFF(planes: [plane([0, 1000, 40000, 65535], bytesPerSample: 2, bitDepth: 16),
                                                plane([5, 6, 7, 8], bytesPerSample: 2, bitDepth: 16)],
                                       to: url, description: desc)
        let pages = try readPages(url)
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages[0].bitsPerComponent, 16)
        XCTAssertEqual(try samples(pages[0]), [0, 1000, 40000, 65535])
        XCTAssertEqual(try samples(pages[1]), [5, 6, 7, 8])
        let props = try properties(url)
        let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let xres = try XCTUnwrap((tiff[kCGImagePropertyTIFFXResolution] as? NSNumber)?.doubleValue)
        XCTAssertEqual(xres, 1 / 0.5, accuracy: 1e-6, "tiff: \(tiff)")   // pixels per µm (ImageJ convention)
        let text = try XCTUnwrap(tiff[kCGImagePropertyTIFFImageDescription] as? String)
        XCTAssertTrue(text.contains("unit=micron"))
        XCTAssertTrue(text.contains("channels=2"))
        XCTAssertTrue(text.contains("spacing=1.5"))
        XCTAssertFalse(text.contains("images="))
        XCTAssertFalse(text.contains("slices="))
    }

    func testRawTIFFOmitsSpacingWithoutZStep() throws {
        var d = desc
        d.zStepMicrons = nil
        let url = dir.appendingPathComponent("nz.tif")
        try ImageExporter.writeRawTIFF(planes: [plane([1, 2, 3, 4], bytesPerSample: 1, bitDepth: 8)], to: url, description: d)
        let tiff = try XCTUnwrap(try properties(url)[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let text = try XCTUnwrap(tiff[kCGImagePropertyTIFFImageDescription] as? String)
        XCTAssertFalse(text.contains("spacing"))
    }

    func testRawTIFF8Bit() throws {
        let url = dir.appendingPathComponent("raw8.tif")
        try ImageExporter.writeRawTIFF(planes: [plane([0, 17, 200, 255], bytesPerSample: 1, bitDepth: 8)], to: url,
                                       description: desc)
        let page = try XCTUnwrap(readPages(url).first)
        XCTAssertEqual(page.bitsPerComponent, 8)
        XCTAssertEqual(try samples(page), [0, 17, 200, 255])
    }

    func testRawTIFF12BitIsNotRescaled() throws {
        let url = dir.appendingPathComponent("raw12.tif")
        try ImageExporter.writeRawTIFF(planes: [plane([0, 1, 2048, 4095], bytesPerSample: 2, bitDepth: 12)], to: url,
                                       description: desc)
        let page = try XCTUnwrap(readPages(url).first)
        XCTAssertEqual(page.bitsPerComponent, 16)
        XCTAssertEqual(try samples(page), [0, 1, 2048, 4095])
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
        let nasty = ImageExporter.outputURLs(base: URL(fileURLWithPath: "/tmp/a.jpg"), options: options,
                                             channelNames: ["a\\b", ".hid", "", "GFP", "GFP", "GFP"])
        XCTAssertEqual(nasty.map(\.lastPathComponent),
                       ["a-a-b.jpg", "a-_hid.jpg", "a-channel.jpg", "a-GFP.jpg", "a-GFP-2.jpg", "a-GFP-3.jpg"])
        XCTAssertEqual(ImageExporter.outputURLs(base: URL(fileURLWithPath: "/tmp/a.jpg"), options: ExportOptions(),
                                                channelNames: ["DAPI"]).count, 1)
    }
}
