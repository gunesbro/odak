import XCTest
import Metal
import LIFKit
@testable import LIFRender

final class ProjectionTests: XCTestCase {
    /// One renderer for the whole class: shader compilation costs ~0.6 s.
    /// `nonisolated(unsafe)`: written once by the lazy initialiser; tests only read it.
    nonisolated(unsafe) private static let renderer: CompositeRenderer? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return try? CompositeRenderer(device: device)
    }()

    private var cache: ProjectionCache!
    private var files: [LIFFile] = []

    override func setUpWithError() throws {
        guard let renderer = Self.renderer else {
            throw XCTSkip("No Metal device available on this machine; projection tests need a GPU.")
        }
        cache = ProjectionCache(renderer: renderer)
    }

    override func tearDown() {
        files.forEach { try? FileManager.default.removeItem(at: $0.url) }
        files = []
        super.tearDown()
    }

    private func makeFile(width: Int = 4, height: Int = 3, channels: Int = 1, depth: Int, bits: Int = 8,
                          value: (Int, Int, Int, Int) -> UInt16) throws -> LIFFile {
        let f = try SyntheticLIFFile.make(width: width, height: height, channels: channels, depth: depth,
                                          bits: bits, value: value)
        files.append(f)
        return f
    }

    private func samples8(_ t: MTLTexture) -> [UInt8] {
        XCTAssertEqual(t.pixelFormat, .r8Unorm)
        var out = [UInt8](repeating: 0, count: t.width * t.height)
        t.getBytes(&out, bytesPerRow: t.width, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        return out
    }

    private func samples16(_ t: MTLTexture) -> [UInt16] {
        XCTAssertEqual(t.pixelFormat, .r16Unorm)
        var out = [UInt16](repeating: 0, count: t.width * t.height)
        t.getBytes(&out, bytesPerRow: t.width * 2, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        return out
    }

    func testMaxAcrossZ() throws {
        // Uniform Z values 10, 200, 50 -> 200 everywhere.
        let f = try makeFile(depth: 3) { _, z, _, _ in [10, 200, 50][z] }
        let tex = try cache.maxProjection(file: f, series: 0, channel: 0)
        XCTAssertEqual(tex.width, 4)
        XCTAssertEqual(tex.height, 3)
        XCTAssertEqual(samples8(tex), [UInt8](repeating: 200, count: 12))

        // Per-pixel maxima come from different slices.
        let g = try makeFile(depth: 3) { _, z, x, y in
            if z == 1 && x == 1 && y == 1 { return 200 }
            return [10, 5, 50][z]
        }
        let px = samples8(try cache.maxProjection(file: g, series: 0, channel: 0))
        XCTAssertEqual(px[1 * 4 + 1], 200)
        XCTAssertEqual(px[0], 50)
        XCTAssertEqual(px[11], 50)
    }

    func testCacheReturnsSameTexture() throws {
        let f = try makeFile(depth: 3) { _, z, _, _ in [10, 200, 50][z] }
        let a = try cache.maxProjection(file: f, series: 0, channel: 0)
        let b = try cache.maxProjection(file: f, series: 0, channel: 0)
        XCTAssertEqual(ObjectIdentifier(a), ObjectIdentifier(b))

        cache.invalidate(file: f)
        let c = try cache.maxProjection(file: f, series: 0, channel: 0)
        XCTAssertNotEqual(ObjectIdentifier(a), ObjectIdentifier(c))
        XCTAssertEqual(samples8(c), samples8(a))
    }

    func testProjectionSkipsHiddenChannelsAtCompositeNotAtProjection() throws {
        // Channel 0 peaks at 100, channel 1 at 220.
        let f = try makeFile(channels: 2, depth: 3) { c, z, _, _ in
            c == 0 ? [100, 20, 30][z] : [10, 220, 40][z]
        }
        let p0 = try cache.maxProjection(file: f, series: 0, channel: 0)
        let p1 = try cache.maxProjection(file: f, series: 0, channel: 1)
        XCTAssertNotEqual(ObjectIdentifier(p0), ObjectIdentifier(p1))
        XCTAssertEqual(samples8(p0).first, 100)
        // Projection ignores visibility: the (to-be-hidden) channel is still fully computed.
        XCTAssertEqual(samples8(p1).first, 220)

        var hidden = ChannelSettings(lut: .green, max: 255)
        hidden.visible = false
        let image = try Self.renderer!.render(textures: [p0, p1],
                                          settings: [ChannelSettings(lut: .red, max: 255), hidden],
                                          bitDepth: 8, width: 4, height: 3)
        guard let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else {
            return XCTFail("no pixel data")
        }
        XCTAssertEqual(ptr[0], 100)  // red from channel 0
        XCTAssertEqual(ptr[1], 0)    // hidden green contributes nothing at composite time
    }

    func testChunkedProjectionBeyond64Slices() throws {
        // depth 70 -> two chunks (64 + 6); bright slice sits in the second chunk.
        let f = try makeFile(depth: 70) { _, z, _, _ in z == 66 ? 250 : UInt16(1 + z % 7) }
        XCTAssertEqual(samples8(try cache.maxProjection(file: f, series: 0, channel: 0)),
                       [UInt8](repeating: 250, count: 12))

        // Bright slice in the first chunk must survive the fold too.
        let g = try makeFile(depth: 70) { _, z, _, _ in z == 3 ? 240 : 2 }
        XCTAssertEqual(samples8(try cache.maxProjection(file: g, series: 0, channel: 0)),
                       [UInt8](repeating: 240, count: 12))
    }

    func testChunkBoundaryDepths() throws {
        // Bright slice at the last index for each depth around chunk boundaries (64, 65, 128).
        for depth in [64, 65, 128] {
            let f = try makeFile(depth: depth) { _, z, _, _ in z == depth - 1 ? 199 : 3 }
            XCTAssertEqual(samples8(try cache.maxProjection(file: f, series: 0, channel: 0)),
                           [UInt8](repeating: 199, count: 12), "depth \(depth), bright last slice")
            let g = try makeFile(depth: depth) { _, z, _, _ in z == 63 ? 177 : 3 }
            XCTAssertEqual(samples8(try cache.maxProjection(file: g, series: 0, channel: 0)),
                           [UInt8](repeating: 177, count: 12), "depth \(depth), bright slice 63")
        }
    }

    func testInvalidateDuringComputeDoesNotCacheStaleResult() throws {
        let f = try makeFile(depth: 3) { _, z, _, _ in [10, 200, 50][z] }
        cache.beforeInsertHook = { [cache] in cache!.invalidate(file: f) }
        let first = try cache.maxProjection(file: f, series: 0, channel: 0)
        XCTAssertEqual(samples8(first).first, 200)   // result is still returned
        cache.beforeInsertHook = nil
        let second = try cache.maxProjection(file: f, series: 0, channel: 0)
        XCTAssertNotEqual(ObjectIdentifier(first), ObjectIdentifier(second), "stale entry must not be cached")
        let third = try cache.maxProjection(file: f, series: 0, channel: 0)
        XCTAssertEqual(ObjectIdentifier(second), ObjectIdentifier(third))
    }

    func testEncodeFailureThrows() throws {
        let f = try makeFile(depth: 2) { _, _, _, _ in 1 }
        let renderer = Self.renderer!
        renderer.commandBufferProvider = { nil }
        defer { renderer.commandBufferProvider = nil }
        XCTAssertThrowsError(try cache.maxProjection(file: f, series: 0, channel: 0)) {
            guard case LIFRenderError.encodeFailed = $0 else { return XCTFail("unexpected error \($0)") }
        }
    }

    func testSixteenBitThreeChunks() throws {
        // depth 130 -> chunks 64 + 64 + 2; maximum is in the middle chunk (ping-pong across 3 passes).
        let f = try makeFile(depth: 130, bits: 12) { _, z, _, _ in
            switch z { case 0: return 100; case 70: return 4000; case 129: return 3000; default: return 7 }
        }
        XCTAssertEqual(samples16(try cache.maxProjection(file: f, series: 0, channel: 0)),
                       [UInt16](repeating: 4000, count: 12))
    }

    func testInvalidIndicesThrow() throws {
        let f = try makeFile(depth: 2) { _, _, _, _ in 1 }
        XCTAssertThrowsError(try cache.maxProjection(file: f, series: 3, channel: 0))
        XCTAssertThrowsError(try cache.maxProjection(file: f, series: 0, channel: 5))
    }
}
