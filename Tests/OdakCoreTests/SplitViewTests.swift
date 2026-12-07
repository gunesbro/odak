import XCTest
import CoreGraphics
import ImageIO
import Metal
import LIFKit
import LIFMCP
import LIFRender
@testable import OdakCore

/// The split-channel view in the core: view-mode state (display only, never undoable), the tiles it renders from
/// the cached planes, the "Panel (as shown)" export and MCP `set_view_mode` / `get_state`.
final class SplitViewTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-split-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias S = SyntheticLIFFile.Series

    /// Series 0: 40x30, 3 channels (Blue, Green, Red), depth 3. Series 1: 16x16, 9 channels, depth 1.
    private func sampleFile() throws -> URL {
        let url = dir.appendingPathComponent("split.lif")
        try SyntheticLIFFile.write([
            S(name: "Three", width: 40, height: 30, channels: 3, depth: 3, luts: ["Blue", "Green", "Red"]),
            S(name: "Nine", width: 16, height: 16, channels: 9, depth: 1),
        ], to: url)
        return url
    }

    @MainActor
    private func open() async throws -> (ViewerState, OpenDocument) {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: try sampleFile())
        return (viewer, doc)
    }

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available on this machine; rendering tests need a GPU.")
        }
    }

    private func pixelSize(_ url: URL) throws -> (Int, Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (props[kCGImagePropertyPixelWidth] as? Int ?? -1, props[kCGImagePropertyPixelHeight] as? Int ?? -1)
    }

    // MARK: - State

    @MainActor
    func testViewModeIsDisplayStateAndNeverUndoable() async throws {
        let (_, doc) = try await open()
        XCTAssertEqual(doc.viewMode, .composite)
        XCTAssertFalse(doc.splitGrayscale)
        XCTAssertTrue(doc.splitShowsMerge, "the merge tile is on by default")
        XCTAssertTrue(doc.splitShowsLabels)
        let before = doc.revision
        doc.viewMode = .split
        XCTAssertGreaterThan(doc.revision, before, "switching modes re-renders")
        let afterMode = doc.revision
        doc.splitGrayscale = true
        doc.splitShowsMerge = false
        XCTAssertGreaterThan(doc.revision, afterMode)
        let afterOptions = doc.revision
        doc.splitShowsLabels = false
        XCTAssertEqual(doc.revision, afterOptions, "labels are drawn by the view: no re-render")
        XCTAssertFalse(doc.canUndo, "view mode and split options are not undo steps")
        XCTAssertNil(doc.undo())
        XCTAssertEqual(doc.viewMode, .split)

        // An undoable change in split mode undoes without leaving the split view.
        try doc.setChannel(0, visible: false)
        XCTAssertTrue(doc.canUndo)
        doc.undo()
        XCTAssertEqual(doc.viewMode, .split)
        XCTAssertTrue(doc.currentSettings[0].visible)
    }

    @MainActor
    func testTilesFollowVisibilityAndMerge() async throws {
        let (_, doc) = try await open()
        XCTAssertEqual(doc.splitTiles, [.channel(0), .channel(1), .channel(2), .merge])
        try doc.setChannel(1, visible: false)
        XCTAssertEqual(doc.splitTiles, [.channel(0), .channel(2), .merge], "unchecked channels leave the grid")
        try doc.setChannel(2, visible: false)
        XCTAssertEqual(doc.splitTiles, [.channel(0)], "one visible channel: no merge tile")
        try doc.setChannel(0, visible: false)
        XCTAssertEqual(doc.splitTiles, [], "all hidden: empty grid")
        try doc.setChannel(0, visible: true)
        try doc.setChannel(2, visible: true)
        doc.splitShowsMerge = false
        XCTAssertEqual(doc.splitTiles, [.channel(0), .channel(2)])
        try doc.selectSeries(1)
        doc.splitShowsMerge = true
        XCTAssertEqual(doc.splitTiles.count, 10, "9 channels + merge")
        XCTAssertEqual(SplitGrid.dimensions(count: doc.splitTiles.count).columns, 4)
        let style = doc.panelStyle()
        XCTAssertEqual(style.label(.channel(8)), "Ch9")
        XCTAssertEqual(style.label(.merge), "Merge")
    }

    // MARK: - Rendering

    @MainActor
    func testSplitRendersOneTilePerVisibleChannelFromCachedPlanes() async throws {
        try requireMetal()
        let (viewer, doc) = try await open()
        let composite = try await render(doc)
        XCTAssertTrue(composite.tiles.isEmpty)
        let keys = await viewer.renderService.cachedTextureKeys()
        XCTAssertEqual(keys.count, 3)

        doc.viewMode = .split
        let split = try await render(doc)
        XCTAssertEqual(split.tiles.map(\.tile), [.channel(0), .channel(1), .channel(2), .merge])
        XCTAssertTrue(split.tiles.allSatisfy { $0.image.width == 40 && $0.image.height == 30 })
        let after = await viewer.renderService.cachedTextureKeys()
        XCTAssertEqual(after, keys, "the split view reuses the cached planes: no extra plane reads")

        // Another Z: the tiles of the newest revision.
        try doc.setZ(2)
        let moved = try await render(doc)
        XCTAssertEqual(moved.revision, doc.revision)
        XCTAssertEqual(moved.tiles.count, 4)

        // Grayscale: a channel tile's colour is grey (R = G = B), the merge keeps colour.
        doc.splitGrayscale = true
        let grey = try await render(doc)
        let red = try XCTUnwrap(grey.tiles.first { $0.tile == .channel(2) })
        let px = try pixel(red.image, x: 20, y: 15)
        XCTAssertEqual(px.0, px.1)
        XCTAssertEqual(px.1, px.2)
        doc.splitGrayscale = false
        let colouredTiles = try await render(doc).tiles
        let coloured = try XCTUnwrap(colouredTiles.first { $0.tile == .channel(2) })
        let pc = try pixel(coloured.image, x: 20, y: 15)
        XCTAssertGreaterThan(pc.0, pc.1, "Red LUT: red only")

        // Clipping overlay per tile.
        doc.clippingOverlay = true
        let clipped = try await render(doc)
        XCTAssertTrue(clipped.tiles.allSatisfy { $0.clipping != nil })
        XCTAssertNotNil(clipped.clipping)

        // All hidden: a black composite and no tiles.
        for c in 0..<3 { try doc.setChannel(c, visible: false) }
        let empty = try await render(doc)
        XCTAssertTrue(empty.tiles.isEmpty)
    }

    @MainActor
    private func render(_ doc: OpenDocument) async throws -> RenderResult {
        let result = await doc.requestRender()
        return try XCTUnwrap(result)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> (Int, Int, Int) {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(ctx.data).bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
        let o = (y * image.width + x) * 4
        return (Int(bytes[o]), Int(bytes[o + 1]), Int(bytes[o + 2]))
    }

    // MARK: - Panel export

    @MainActor
    func testPanelExportIsOneMontageWithGutters() async throws {
        try requireMetal()
        let (_, doc) = try await open()
        let options = ExportOptions(format: .png, scaleBar: true, channels: .panel,
                                    panel: PanelStyle(grayscale: true, merge: true, labels: true))
        let urls = try await doc.export(to: dir.appendingPathComponent("panel.png"), options: options)
        XCTAssertEqual(urls.count, 1)
        // 4 tiles in 2 × 2 of 40x30 with a 2 px gutter.
        let (w, h) = try pixelSize(urls[0])
        XCTAssertEqual(w, 2 * 40 + 2)
        XCTAssertEqual(h, 2 * 30 + 2)

        var twice = options
        twice.scale = 2
        twice.panel.merge = false
        let scaled = try await doc.export(to: dir.appendingPathComponent("panel2.png"), options: twice)
        let (w2, h2) = try pixelSize(scaled[0])
        XCTAssertEqual(w2, 3 * 80 + 2 * 4, "three tiles in a row, 4 px gutters at 2×")
        XCTAssertEqual(h2, 60)

        // The panel is independent of the view mode, and raw TIFF ignores it.
        let raw = try await doc.export(to: dir.appendingPathComponent("raw.tif"),
                                       options: ExportOptions(format: .tiffRaw, channels: .composite))
        XCTAssertEqual(try pixelSize(raw[0]).0, 40)
    }

    func testPanelFileNames() {
        let names = ExportPlacement.names(template: NamingTemplate(), series: "Three", channels: ["Ch1", "Ch2"],
                                          separate: false, panel: true, mode: "z02", date: Date(),
                                          fileExtension: "png")
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names[0].hasSuffix("_panel"), names[0])
    }

    func testPanelOptionsDecodeFromOlderAndNewerJSON() throws {
        let old = Data(#"{"format":"png","channels":{"composite":{}}}"#.utf8)
        let decoded = try JSONDecoder().decode(ExportOptions.self, from: old)
        XCTAssertEqual(decoded.panel, PanelStyle())
        var panel = ExportOptions(format: .png, channels: .panel)
        panel.panel.grayscale = true
        let round = try JSONDecoder().decode(ExportOptions.self, from: JSONEncoder().encode(panel))
        XCTAssertEqual(round, panel)
    }

    // MARK: - MCP

    @MainActor
    func testSetViewModeAndGetState() async throws {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let host = ViewerMCPHost(viewer: viewer)
        XCTAssertTrue(host.tools.contains { $0.name == "set_view_mode" })
        _ = try await host.call(tool: "open_file", arguments: ["path": .string(try sampleFile().path)])

        func state() async throws -> JSONValue {
            let r = try await host.call(tool: "get_state", arguments: [:])
            guard case .text(let t) = r.content[0] else { throw XCTSkip("no text") }
            return try JSONValue(parsing: Data(t.utf8))
        }
        var s = try await state()
        XCTAssertEqual(s["view_mode"], "composite")
        XCTAssertEqual(s["split_merge"], true)
        XCTAssertEqual(s["split_grayscale"], false)

        let r = try await host.call(tool: "set_view_mode", arguments: ["mode": "split", "grayscale": true])
        XCTAssertFalse(r.isError)
        guard case .text(let summary) = r.content[0] else { return XCTFail("no summary") }
        XCTAssertTrue(summary.contains("2 × 2"), summary)
        s = try await state()
        XCTAssertEqual(s["view_mode"], "split")
        XCTAssertEqual(s["split_grayscale"], true)
        XCTAssertEqual(s["split_tiles"], [0, 1, 2, "merge"])
        XCTAssertEqual(s["can_undo"], false, "not an undo step")

        _ = try await host.call(tool: "set_view_mode", arguments: ["mode": "split", "merge": false])
        s = try await state()
        XCTAssertEqual(s["split_tiles"], [0, 1, 2])

        do {
            _ = try await host.call(tool: "set_view_mode", arguments: ["mode": "grid"])
            XCTFail("a bad mode is invalid params")
        } catch let error as MCPError {
            XCTAssertEqual(error.code, -32602)
        }
        do {
            _ = try await host.call(tool: "set_view_mode", arguments: [:])
            XCTFail("mode is required")
        } catch let error as MCPError {
            XCTAssertEqual(error.code, -32602)
        }
        _ = try await host.call(tool: "set_view_mode", arguments: ["mode": "composite"])
        s = try await state()
        XCTAssertEqual(s["view_mode"], "composite")
    }

    @MainActor
    func testExportImagePanelOverMCP() async throws {
        try requireMetal()
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let host = ViewerMCPHost(viewer: viewer)
        _ = try await host.call(tool: "open_file", arguments: ["path": .string(try sampleFile().path)])
        _ = try await host.call(tool: "set_view_mode", arguments: ["mode": "split", "merge": false])
        let target = dir.appendingPathComponent("mcp-panel.png")
        let r = try await host.call(tool: "export_image", arguments: ["path": .string(target.path), "format": "png",
                                                                       "channels": "panel"])
        XCTAssertFalse(r.isError)
        let (w, h) = try pixelSize(target)
        XCTAssertEqual(w, 3 * 40 + 2 * 2, "merge off in the view: three tiles")
        XCTAssertEqual(h, 30)
    }

    // MARK: - Fix round 1

    /// I-1: MCP `export_batch` with `channels: "panel"` honours the document's Grayscale, Merge and Labels.
    @MainActor
    func testExportBatchPanelHonoursTheView() async throws {
        try requireMetal()
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let host = ViewerMCPHost(viewer: viewer)
        _ = try await host.call(tool: "open_file", arguments: ["path": .string(try sampleFile().path)])
        _ = try await host.call(tool: "set_view_mode", arguments: ["mode": "split", "merge": false,
                                                                    "grayscale": true])
        let out = dir.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let r = try await host.call(tool: "export_batch", arguments: [
            "series": [0], "destination": .string(out.path), "format": "png", "channels": "panel",
            "z_mode": "current_slice", "scale_bar": false,
        ])
        XCTAssertFalse(r.isError)
        let record = try XCTUnwrap(viewer.jobs.current)
        XCTAssertEqual(record.spec.options.panel.merge, false)
        XCTAssertEqual(record.spec.options.panel.grayscale, true)
        await record.job.wait()
        let files = try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(files.count, 1)
        let (w, h) = try pixelSize(out.appendingPathComponent(files[0]))
        XCTAssertEqual(w, 3 * 40 + 2 * 2, "merge off in the view: three tiles, no merge tile")
        XCTAssertEqual(h, 30)
    }

    /// I-2: `get_snapshot` without a window in Split never composites at full resolution: every tile goes into a
    /// target of about max_px / columns.
    @MainActor
    func testSplitPreviewNeverRendersFullResolution() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("big.lif")
        try SyntheticLIFFile.write([S(name: "Big", width: 1024, height: 768, channels: 3, depth: 2)], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: url)
        doc.viewMode = .split
        _ = await viewer.renderService.drainTargetSides()
        let preview = try await doc.renderPreview(maxPixels: 256)
        let sides = await viewer.renderService.drainTargetSides()
        XCTAssertEqual(sides.count, 4, "three channel tiles and the merge")
        XCTAssertLessThanOrEqual(sides.max() ?? .max, 127, "2 × 2: each tile at most (256 − 2) / 2 px")
        XCTAssertEqual(preview.tiles.count, 4)
        XCTAssertLessThanOrEqual(max(preview.image.width, preview.image.height), 256)
        // The live view still renders full-resolution tiles (needed for zoom).
        _ = await doc.requestRender()
        let live = await viewer.renderService.drainTargetSides()
        XCTAssertEqual(live, [1024, 1024, 1024, 1024])
    }
}
