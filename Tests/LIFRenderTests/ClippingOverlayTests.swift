import XCTest
import Metal
import CoreGraphics
import LIFKit
@testable import LIFRender

/// The clipping overlay is painted by the compositing kernel, and its counts come from the same comparisons.
final class ClippingOverlayTests: XCTestCase {
    private var renderer: CompositeRenderer!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available on this machine; clipping overlay tests need a GPU.")
        }
        renderer = try CompositeRenderer(device: device)
    }

    private func plane8(_ values: [UInt8], width: Int, height: Int) -> LIFPlane {
        LIFPlane(width: width, height: height, bytesPerSample: 1, bitDepth: 8, rowBytes: width, data: Data(values))
    }

    private func pixels(_ image: CGImage) -> [[Int]] {
        guard let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else {
            XCTFail("CGImage has no readable data provider")
            return []
        }
        var out = [[Int]]()
        for y in 0..<image.height {
            for x in 0..<image.width {
                let o = y * image.bytesPerRow + x * 4
                out.append([Int(ptr[o]), Int(ptr[o + 1]), Int(ptr[o + 2])])
            }
        }
        return out
    }

    /// 8-bit samples 0, 128, 255 with min 10 and max 200: below min is blue, inside the range is the composite,
    /// at or above max is red.
    func testClippingOverlayColours() throws {
        let tex = try renderer.upload(plane8([0, 128, 255], width: 3, height: 1))
        let settings = [ChannelSettings(lut: .grey, max: 200, min: 10)]
        let output = try renderer.renderComposite(textures: [tex], settings: settings, bitDepth: 8, width: 3, height: 1,
                                                  options: RenderOptions(clippingOverlay: true))
        let px = pixels(output.image)
        XCTAssertEqual(px[0], [0, 0, 255])
        // (128 - 10) / 190 · 255 ≈ 158.4: the plain grey composite.
        for c in 0..<3 { XCTAssertEqual(Double(px[1][c]), 158.4, accuracy: 1.0) }
        XCTAssertEqual(px[2], [255, 0, 0])

        let counts = try XCTUnwrap(output.clipping)
        XCTAssertEqual(counts.below, [1])
        XCTAssertEqual(counts.atOrAbove, [1])
        XCTAssertEqual(counts.paintedBelow, 1)
        XCTAssertEqual(counts.paintedAtOrAbove, 1)
        XCTAssertEqual(counts.pixels, 3)
    }

    func testOverlayOffIsPlainComposite() throws {
        let tex = try renderer.upload(plane8([0, 128, 255], width: 3, height: 1))
        let settings = [ChannelSettings(lut: .grey, max: 200, min: 10)]
        let off = try renderer.renderComposite(textures: [tex], settings: settings, bitDepth: 8, width: 3, height: 1)
        XCTAssertNil(off.clipping)
        let px = pixels(off.image)
        XCTAssertEqual(px[0], [0, 0, 0])
        XCTAssertEqual(px[2], [255, 255, 255])
        let plain = try renderer.render(textures: [tex], settings: settings, bitDepth: 8, width: 3, height: 1)
        XCTAssertEqual(pixels(plain), px)
    }

    /// The thresholds match the counts exactly: a sample equal to min is not below it; equal to max is clipped.
    /// Hidden channels are neither painted nor counted; red wins over blue.
    func testThresholdsHiddenChannelsAndPrecedence() throws {
        let a = try renderer.upload(plane8([10, 9, 200, 199], width: 2, height: 2))
        let b = try renderer.upload(plane8([0, 0, 0, 255], width: 2, height: 2))
        let settingsA = ChannelSettings(lut: .green, max: 200, min: 10)
        var settingsB = ChannelSettings(lut: .magenta, max: 250, min: 5)
        let on = RenderOptions(clippingOverlay: true)

        settingsB.visible = false
        var output = try renderer.renderComposite(textures: [a, b], settings: [settingsA, settingsB], bitDepth: 8,
                                                  width: 2, height: 2, options: on)
        var px = pixels(output.image)
        XCTAssertEqual(px[0], [0, 0, 0], "a sample at min is black, not clipped")
        XCTAssertEqual(px[1], [0, 0, 255])
        XCTAssertEqual(px[2], [255, 0, 0], "a sample at max is clipped")
        XCTAssertNotEqual(px[3], [255, 0, 0])
        var counts = try XCTUnwrap(output.clipping)
        XCTAssertEqual(counts.below, [1, 0])
        XCTAssertEqual(counts.atOrAbove, [1, 0])

        settingsB.visible = true
        output = try renderer.renderComposite(textures: [a, b], settings: [settingsA, settingsB], bitDepth: 8,
                                              width: 2, height: 2, options: on)
        px = pixels(output.image)
        counts = try XCTUnwrap(output.clipping)
        XCTAssertEqual(counts.below, [1, 3])
        XCTAssertEqual(counts.atOrAbove, [1, 1])
        XCTAssertEqual(px, [[0, 0, 255], [0, 0, 255], [255, 0, 0], [255, 0, 0]], "red wins over blue")
        XCTAssertEqual(counts.paintedBelow, 2)
        XCTAssertEqual(counts.paintedAtOrAbove, 2)
    }

    /// Larger than one SIMD group and threadgroup, with a ragged edge: the reductions still count every pixel once.
    func testCountsOnALargeRaggedPlane() throws {
        let width = 333, height = 77
        var values = [UInt8](repeating: 100, count: width * height)
        var low = 0, high = 0
        for i in values.indices {
            if i % 7 == 0 { values[i] = 2; low += 1 } else if i % 11 == 0 { values[i] = 250; high += 1 }
        }
        let tex = try renderer.upload(plane8(values, width: width, height: height))
        let settings = [ChannelSettings(lut: .grey, max: 240, min: 5)]
        let one = try renderer.renderComposite(textures: [tex], settings: settings, bitDepth: 8, width: width,
                                               height: height, options: RenderOptions(clippingOverlay: true))
        let counts = try XCTUnwrap(one.clipping)
        XCTAssertEqual(counts.below, [low])
        XCTAssertEqual(counts.atOrAbove, [high])
        XCTAssertEqual(counts.paintedBelow, low)
        XCTAssertEqual(counts.paintedAtOrAbove, high)
        XCTAssertEqual(counts.pixels, width * height)

        let two = try renderer.renderComposite(textures: [tex], settings: settings, bitDepth: 8, width: width,
                                               height: height, scale: 2, options: RenderOptions(clippingOverlay: true))
        let doubled = try XCTUnwrap(two.clipping)
        XCTAssertEqual(doubled.below, [4 * low], "a 2× render counts output pixels")
        XCTAssertEqual(doubled.pixels, 4 * width * height)
    }

    func testCompositeIntoTargetReturnsCountsOnlyWithTheOverlay() throws {
        let tex = try renderer.upload(plane8([0, 255, 100, 100], width: 2, height: 2))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 2, height: 2, mipmapped: false)
        d.usage = [.shaderWrite, .shaderRead]
        let target = try XCTUnwrap(renderer.device.makeTexture(descriptor: d))
        let settings = [ChannelSettings(lut: .red, max: 200, min: 10)]
        XCTAssertNil(try renderer.composite(textures: [tex], settings: settings, bitDepth: 8, into: target))
        let counts = try XCTUnwrap(try renderer.composite(textures: [tex], settings: settings, bitDepth: 8, into: target,
                                                          options: RenderOptions(clippingOverlay: true)))
        XCTAssertEqual(counts.below, [1])
        XCTAssertEqual(counts.atOrAbove, [1])
    }
}
