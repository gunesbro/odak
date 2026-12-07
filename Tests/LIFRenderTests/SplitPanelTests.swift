import XCTest
import CoreGraphics
@testable import LIFRender

/// The split view's pure rules: which tiles, the grid, tile frames and the panel montage.
final class SplitPanelTests: XCTestCase {
    func testGridRule() {
        let expected: [Int: (Int, Int)] = [
            0: (0, 0), 1: (1, 1), 2: (2, 1), 3: (3, 1), 4: (2, 2), 5: (3, 2), 6: (3, 2), 7: (3, 3), 8: (3, 3),
            9: (3, 3), 10: (4, 3), 12: (4, 3), 13: (4, 4), 16: (4, 4), 17: (5, 4), 26: (6, 5),
        ]
        for (n, (columns, rows)) in expected {
            let d = SplitGrid.dimensions(count: n)
            XCTAssertEqual(d.columns, columns, "columns for \(n)")
            XCTAssertEqual(d.rows, rows, "rows for \(n)")
            if n > 0 { XCTAssertGreaterThanOrEqual(d.columns * d.rows, n) }
        }
    }

    func testTilesAreVisibleChannelsThenMerge() {
        XCTAssertEqual(SplitGrid.tiles(visible: [0, 1, 2], merge: true), [.channel(0), .channel(1), .channel(2), .merge])
        XCTAssertEqual(SplitGrid.tiles(visible: [0, 2], merge: false), [.channel(0), .channel(2)])
        XCTAssertEqual(SplitGrid.tiles(visible: [1], merge: true), [.channel(1)], "a merge of one channel repeats it")
        XCTAssertEqual(SplitGrid.tiles(visible: [], merge: true), [])
        XCTAssertEqual(SplitGrid.tiles(visible: Array(0..<9), merge: true).count, 10)
    }

    func testFramesKeepTheImageShapeAndAreCentred() {
        let frames = SplitGrid.frames(count: 4, in: CGSize(width: 1000, height: 600), gutter: 2, aspect: 1)
        XCTAssertEqual(frames.count, 4)
        // 2 × 2 squares limited by the height: (600 − 2) / 2 = 299.
        XCTAssertTrue(frames.allSatisfy { $0.width == 299 && $0.height == 299 })
        XCTAssertEqual(frames[1].minX - frames[0].maxX, 2, "2-point gutter")
        XCTAssertEqual(frames[2].minY - frames[0].maxY, 2)
        let gridWidth = frames[1].maxX - frames[0].minX
        XCTAssertEqual(frames[0].minX, ((1000 - gridWidth) / 2).rounded(.down), "centred")
        // Row-major order, top row first.
        XCTAssertLessThan(frames[0].minY, frames[2].minY)
        XCTAssertLessThan(frames[0].minX, frames[1].minX)
        XCTAssertEqual(SplitGrid.tileIndex(at: CGPoint(x: frames[3].midX, y: frames[3].midY), frames: frames), 3)
        XCTAssertNil(SplitGrid.tileIndex(at: CGPoint(x: frames[0].maxX + 1, y: frames[0].midY), frames: frames),
                     "a gutter is no tile")
    }

    func testFramesFillWithoutAspectAndSurviveTinySizes() {
        let fill = SplitGrid.frames(count: 3, in: CGSize(width: 302, height: 100), gutter: 2)
        XCTAssertEqual(fill.map(\.width), [99, 99, 99])
        XCTAssertEqual(fill.map(\.height), [100, 100, 100])
        let tiny = SplitGrid.frames(count: 9, in: CGSize(width: 3, height: 3), gutter: 2, aspect: 1.5)
        XCTAssertEqual(tiny.count, 9)
        XCTAssertTrue(tiny.allSatisfy { $0.width >= 0 && $0.height >= 0 && $0.minX >= 0 && $0.minY >= 0 })
        XCTAssertEqual(SplitGrid.frames(count: 0, in: CGSize(width: 100, height: 100), gutter: 2), [])
        // 8 channels + merge: 3 × 3 of the image's shape.
        let nine = SplitGrid.frames(count: 9, in: CGSize(width: 900, height: 600), gutter: 2, aspect: 2)
        XCTAssertTrue(nine.allSatisfy { abs($0.width / $0.height - 2) < 0.05 })
    }

    func testPanelStyleLabelsAndTolerantDecoding() throws {
        let style = PanelStyle(channelLabels: ["Kn1", "Kn2"], mergeLabel: "Birleşim")
        XCTAssertEqual(style.label(.channel(1)), "Kn2")
        XCTAssertEqual(style.label(.channel(4)), "Ch5", "missing labels fall back to Ch<n>")
        XCTAssertEqual(style.label(.merge), "Birleşim")
        let partial = try JSONDecoder().decode(PanelStyle.self, from: Data(#"{"grayscale":true,"future":1}"#.utf8))
        XCTAssertTrue(partial.grayscale)
        XCTAssertTrue(partial.merge)
        XCTAssertTrue(partial.labels)
    }

    private func solid(_ w: Int, _ h: Int, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let ctx = try XCTUnwrap(CGContext(data: raw.baseAddress, width: image.width, height: image.height,
                                              bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    func testPanelMontageSizeGuttersAndPlacement() throws {
        let tiles = try [(1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0), (0.5, 0.5, 0.5)].map { c in
            PanelTile(image: try solid(100, 50, c.0, c.1, c.2), label: "", swatches: [])
        }
        XCTAssertEqual(PanelComposer.size(count: 4, tile: CGSize(width: 100, height: 50), gutter: 2),
                       CGSize(width: 202, height: 102))
        let montage = try XCTUnwrap(PanelComposer.compose(tiles, gutter: 2, labels: false, scaleBarPixelSize: nil))
        XCTAssertEqual(montage.width, 202)
        XCTAssertEqual(montage.height, 102)
        let px = try rgba(montage)
        func at(_ x: Int, _ y: Int) -> [UInt8] { let o = (y * 202 + x) * 4; return Array(px[o..<o + 3]) }
        func near(_ a: [UInt8], _ b: [Int], _ message: String) {
            XCTAssertTrue(zip(a, b).allSatisfy { abs(Int($0) - $1) <= 8 }, "\(message): \(a) vs \(b)")
        }
        near(at(10, 10), [255, 0, 0], "first tile top left")
        near(at(150, 10), [0, 255, 0], "second tile top right")
        near(at(10, 90), [0, 0, 255], "third tile bottom left")
        near(at(100, 10), [255, 255, 255], "white gutter between columns")
        near(at(10, 50), [255, 255, 255], "white gutter between rows")
    }

    func testPanelLabelsAndScaleBarAreDrawn() throws {
        let tiles = try (0..<2).map { _ in PanelTile(image: try solid(200, 200, 0, 0, 0), label: "Ch1",
                                                      swatches: [SIMD3(1, 0, 0)]) }
        let plain = try rgba(XCTUnwrap(PanelComposer.compose(tiles, gutter: 2, labels: false, scaleBarPixelSize: nil)))
        let labelled = try rgba(XCTUnwrap(PanelComposer.compose(tiles, gutter: 2, labels: true, scaleBarPixelSize: nil)))
        let barred = try rgba(XCTUnwrap(PanelComposer.compose(tiles, gutter: 2, labels: false, scaleBarPixelSize: 0.1)))
        XCTAssertNotEqual(plain, labelled, "labels drawn")
        // The scale bar is in the last tile only (bottom right of the second column).
        func whiteInRegion(_ px: [UInt8], x: Range<Int>, y: Range<Int>) -> Bool {
            y.contains { yy in x.contains { xx in px[(yy * 402 + xx) * 4] > 200 } }
        }
        XCTAssertFalse(whiteInRegion(barred, x: 100..<200, y: 150..<200), "no bar in the first tile")
        XCTAssertTrue(whiteInRegion(barred, x: 302..<402, y: 150..<200), "bar in the last tile")
    }
}
