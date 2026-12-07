import XCTest
import Metal
import CoreGraphics
import LIFKit
@testable import LIFRender

final class CompositeRendererTests: XCTestCase {
    private var renderer: CompositeRenderer!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available on this machine; CompositeRenderer tests need a GPU.")
        }
        renderer = try CompositeRenderer(device: device)
    }

    // MARK: - Helpers

    /// Builds an 8-bit plane whose `data` is a slice with a non-zero `startIndex`, like a real mapped file.
    private func plane8(_ values: [UInt8], width: Int = 2, height: Int = 2) -> LIFPlane {
        let padding = Data(repeating: 0xAB, count: 7)
        let full = padding + Data(values)
        let slice = full[padding.count...]
        return LIFPlane(width: width, height: height, bytesPerSample: 1, bitDepth: 8, rowBytes: width, data: slice)
    }

    /// Builds a little-endian 16-bit plane, also as a non-zero-start slice.
    private func plane16(_ values: [UInt16], bitDepth: Int, width: Int = 2, height: Int = 2) -> LIFPlane {
        var bytes = [UInt8]()
        for v in values { bytes += [UInt8(v & 0xFF), UInt8(v >> 8)] }
        let padding = Data(repeating: 0xCD, count: 5)
        let full = padding + Data(bytes)
        let slice = full[padding.count...]
        return LIFPlane(width: width, height: height, bytesPerSample: 2, bitDepth: bitDepth, rowBytes: width * 2, data: slice)
    }

    private func uniform(_ value: UInt8) -> LIFPlane { plane8([UInt8](repeating: value, count: 4)) }

    /// RGBA bytes of every pixel, row-major.
    private func pixels(_ image: CGImage) -> [[UInt8]] {
        guard let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else {
            XCTFail("CGImage has no readable data provider")
            return []
        }
        var out = [[UInt8]]()
        for y in 0..<image.height {
            for x in 0..<image.width {
                let o = y * image.bytesPerRow + x * 4
                out.append([ptr[o], ptr[o + 1], ptr[o + 2], ptr[o + 3]])
            }
        }
        return out
    }

    // MARK: - Tests

    func testSingleChannelFullScaleIsPureColor() throws {
        let tex = try renderer.upload(uniform(255))
        XCTAssertEqual(tex.pixelFormat, .r8Unorm)
        let image = try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .red, max: 255)],
                                    bitDepth: 8, width: 2, height: 2)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        let px = pixels(image)
        XCTAssertEqual(px.count, 4)
        for p in px { XCTAssertEqual(p, [255, 0, 0, 255]) }
    }

    /// A pixel-interleaved (RGB) channel uploads through a packed copy: the texture holds only its samples.
    func testInterleavedPlaneUploadsItsOwnSamples() throws {
        let rgb: [UInt8] = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120]   // 2x2 pixels of (r, g, b)
        let full = Data([0xAB]) + Data(rgb)
        let green = LIFPlane(width: 2, height: 2, bytesPerSample: 1, bitDepth: 8, rowBytes: 6, pixelStride: 3,
                             data: full[2...])   // channel BytesInc 1, sliced from a non-zero start
        let tex = try renderer.upload(green)
        let image = try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .grey, max: 255)],
                                        bitDepth: 8, width: 2, height: 2)
        let red = pixels(image).map { Int($0[0]) }
        XCTAssertEqual(red.count, 4)
        for (got, want) in zip(red, [20, 50, 80, 110]) { XCTAssertEqual(got, want, accuracy: 1) }
    }

    func testMinMaxStretch() throws {
        let tex = try renderer.upload(plane8([128, 255, 128, 255]))
        let image = try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .grey, max: 255, min: 128)],
                                    bitDepth: 8, width: 2, height: 2)
        let px = pixels(image)
        XCTAssertEqual(px, [[0, 0, 0, 255], [255, 255, 255, 255], [0, 0, 0, 255], [255, 255, 255, 255]])
    }

    func testHiddenChannelContributesNothing() throws {
        let red = try renderer.upload(uniform(255))
        let green = try renderer.upload(uniform(255))
        let image = try renderer.render(textures: [red, green],
                                    settings: [ChannelSettings(lut: .red, max: 255, visible: false),
                                               ChannelSettings(lut: .green, max: 255)],
                                    bitDepth: 8, width: 2, height: 2)
        let px = pixels(image)
        XCTAssertEqual(px.count, 4)
        for p in px { XCTAssertEqual(p, [0, 255, 0, 255]) }
    }

    func testAdditiveClamp() throws {
        let red = try renderer.upload(uniform(255))
        let yellow = try renderer.upload(uniform(255))
        let image = try renderer.render(textures: [red, yellow],
                                    settings: [ChannelSettings(lut: .red, max: 255),
                                               ChannelSettings(lut: .yellow, max: 255)],
                                    bitDepth: 8, width: 2, height: 2)
        let px = pixels(image)
        XCTAssertEqual(px.count, 4)
        for p in px { XCTAssertEqual(p, [255, 255, 0, 255]) }
    }

    func testGamma() throws {
        let tex = try renderer.upload(uniform(64))
        let image = try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .grey, max: 255, gamma: 2)],
                                    bitDepth: 8, width: 2, height: 2)
        let px = pixels(image)
        XCTAssertEqual(px.count, 4)
        for p in px {
            XCTAssertEqual(Int(p[0]), 128, accuracy: 2)
            XCTAssertEqual(Int(p[1]), 128, accuracy: 2)
            XCTAssertEqual(Int(p[2]), 128, accuracy: 2)
            XCTAssertEqual(p[3], 255)
        }
    }

    func testSampleAtMinIsExactlyZeroAtHighGamma() throws {
        // 128 / 255 * 255 is not exactly 128 in float; without rounding the tiny residue is amplified by gamma.
        let tex = try renderer.upload(uniform(128))
        let image = try renderer.render(textures: [tex],
                                    settings: [ChannelSettings(lut: .grey, max: 255, min: 128, gamma: 4)],
                                    bitDepth: 8, width: 2, height: 2)
        for p in pixels(image) { XCTAssertEqual(p[0], 0) }
    }

    func testSixteenBitUsesBitDepthMax() throws {
        let tex = try renderer.upload(plane16([4095, 4095, 4095, 4095], bitDepth: 12))
        XCTAssertEqual(tex.pixelFormat, .r16Unorm)
        let image = try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .grey, max: 4095)],
                                    bitDepth: 12, width: 2, height: 2)
        let px = pixels(image)
        XCTAssertEqual(px.count, 4)
        for p in px { XCTAssertEqual(p, [255, 255, 255, 255]) }
    }

    func testScale2DoublesSize() throws {
        let tex = try renderer.upload(plane8([255, 0, 0, 255]))
        let image = try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .green, max: 255)],
                                    bitDepth: 8, width: 2, height: 2, scale: 2)
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 4)
        // Nearest-neighbour: each source pixel becomes a 2x2 block.
        let px = pixels(image)
        XCTAssertEqual(px.count, 16)
        guard px.count == 16 else { return }
        XCTAssertEqual(px[0 * 4 + 0], [0, 255, 0, 255]) // (0,0) <- src (0,0) = 255
        XCTAssertEqual(px[1 * 4 + 1], [0, 255, 0, 255]) // (1,1) <- src (0,0)
        XCTAssertEqual(px[0 * 4 + 2], [0, 0, 0, 255])   // (2,0) <- src (1,0) = 0
        XCTAssertEqual(px[3 * 4 + 0], [0, 0, 0, 255])   // (0,3) <- src (0,1) = 0
        XCTAssertEqual(px[3 * 4 + 3], [0, 255, 0, 255]) // (3,3) <- src (1,1) = 255
    }

    func testEncodeFailureThrowsInsteadOfReturningGarbage() throws {
        let tex = try renderer.upload(uniform(255))
        renderer.commandBufferProvider = { nil }   // simulate a nil command buffer
        defer { renderer.commandBufferProvider = nil }
        XCTAssertThrowsError(try renderer.render(textures: [tex], settings: [ChannelSettings(lut: .red, max: 255)],
                                                 bitDepth: 8, width: 2, height: 2)) {
            guard case LIFRenderError.encodeFailed = $0 else { return XCTFail("unexpected error \($0)") }
        }
        let target = {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 2, height: 2, mipmapped: false)
            d.usage = [.shaderWrite, .shaderRead]
            return renderer.device.makeTexture(descriptor: d)!
        }()
        XCTAssertThrowsError(try renderer.composite(textures: [tex], settings: [ChannelSettings(lut: .red, max: 255)],
                                                    bitDepth: 8, into: target))
    }

    func testUploadRejectsShortBuffer() throws {
        let short = LIFPlane(width: 4, height: 4, bytesPerSample: 1, bitDepth: 8, rowBytes: 4,
                             data: Data(repeating: 1, count: 15))
        XCTAssertThrowsError(try renderer.upload(short)) {
            guard case LIFRenderError.invalidPlane = $0 else { return XCTFail("unexpected error \($0)") }
        }
        let exact = LIFPlane(width: 4, height: 4, bytesPerSample: 1, bitDepth: 8, rowBytes: 4,
                             data: Data(repeating: 1, count: 16))
        XCTAssertNoThrow(try renderer.upload(exact))
    }

    func testUniformLayoutsMatchShader() throws {
        XCTAssertEqual(MemoryLayout<ChannelUniform>.stride, 32)
        XCTAssertEqual(MemoryLayout<ChannelUniform>.alignment, 16)
        XCTAssertEqual(MemoryLayout<ChannelUniform>.offset(of: \.maxV), 16)
        XCTAssertEqual(MemoryLayout<ChannelUniform>.offset(of: \.visible), 28)
        XCTAssertEqual(MemoryLayout<CompositeParams>.stride, 16)
    }

    func testLUTColorsAndCustomColorOverride() throws {
        XCTAssertEqual(LUTPreset.cyan.rgb, SIMD3<Float>(0, 1, 1))
        XCTAssertEqual(LUTPreset.magenta.rgb, SIMD3<Float>(1, 0, 1))
        XCTAssertEqual(LUTPreset.grey.rgb, SIMD3<Float>(1, 1, 1))
        var s = ChannelSettings(lut: .red, max: 255)
        XCTAssertEqual(s.color, SIMD3<Float>(1, 0, 0))
        s.customColor = SIMD3<Float>(0, 0, 1)
        XCTAssertEqual(s.color, SIMD3<Float>(0, 0, 1))
    }
}
