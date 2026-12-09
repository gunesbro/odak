import XCTest
import AppKit
import Metal
import ImageIO
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// The split view in the UI: the window's commands, the export layout choice and the double-click on a tile.
final class SplitViewUITests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-splitui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    @MainActor
    private func openModel() async throws -> WindowModel {
        let url = dir.appendingPathComponent("split.lif")
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "Three", width: 32, height: 24, channels: 3, depth: 3,
                                    luts: ["Blue", "Green", "Red"]),
            SyntheticLIFFile.Series(name: "Other", width: 16, height: 16, channels: 2, depth: 1),
        ], to: url)
        let suite = "odak-splitui-\(UUID().uuidString)"
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let model = WindowModel(viewer: viewer, recents: RecentFiles(defaults: UserDefaults(suiteName: suite)!),
                                exportStore: ExportSettingsStore(defaults: UserDefaults(suiteName: suite)!))
        await model.load(url)
        return model
    }

    func testCommandsAndShortcut() {
        let split = AppCommands.command(CommandID.splitChannels)
        XCTAssertEqual(split?.shortcut?.display, "⌥⌘G")
        XCTAssertEqual(split?.exposure.contains(.mcp), true)
        XCTAssertEqual(split?.exposure.contains(.palette), true)
        XCTAssertEqual(split?.exposure.contains(.menu), true)
        XCTAssertEqual(AppCommands.help(CommandID.splitChannels, L10n(code: "en")), "Split Channels (⌥⌘G)")
        XCTAssertEqual(AppCommands.title(CommandID.splitChannels, L10n(code: "tr")), "Kanalları Ayır")
        for id in [CommandID.splitGrayscale, CommandID.splitMerge, CommandID.splitLabels] {
            XCTAssertNotNil(AppCommands.command(id), id)
        }
        // ⌘K finds it by name, by its MCP name and in Turkish.
        // "split" also finds Split Cell (v1.1 analysis): the full name ranks Split Channels first.
        XCTAssertEqual(AppCommands.registry.search("split channels").first?.id, CommandID.splitChannels)
        XCTAssertTrue(AppCommands.registry.search("split").prefix(3).contains { $0.id == CommandID.splitChannels })
        XCTAssertTrue(AppCommands.registry.search("set_view").contains { $0.id == CommandID.splitChannels })
    }

    @MainActor
    func testWindowTogglesAndDoubleClickOnATile() async throws {
        let model = try await openModel()
        let doc = try XCTUnwrap(model.document)
        model.toggleSplit()
        XCTAssertEqual(doc.viewMode, .split)
        model.toggleSplitMerge()
        XCTAssertFalse(doc.splitShowsMerge)
        model.toggleSplitLabels()
        XCTAssertFalse(doc.splitShowsLabels)
        XCTAssertFalse(doc.canUndo, "split options are not undo steps")

        // Double-click the Ch2 tile: back to the composite with Ch2 solo.
        model.openTile(.channel(1))
        XCTAssertEqual(doc.viewMode, .composite)
        XCTAssertEqual(doc.soloedChannel, 1)
        // The merge tile: the composite as it was (solo unchanged).
        model.toggleSplit()
        model.openTile(.merge)
        XCTAssertEqual(doc.viewMode, .composite)
        XCTAssertEqual(doc.soloedChannel, 1)

        // Multi-select: the split view cannot be toggled.
        model.setSelection([0, 1])
        model.toggleSplit()
        XCTAssertEqual(doc.viewMode, .composite)
        await model.close()
    }

    @MainActor
    func testTheLayoutChangeRefitsTheZoom() {
        let viewport = ViewportModel()
        viewport.setViewSize(CGSize(width: 800, height: 600))
        viewport.setImageSize(CGSize(width: 400, height: 400))
        viewport.zoom(to: 4, anchor: CGPoint(x: 400, y: 300))
        XCTAssertFalse(viewport.isFitting)
        viewport.setLayout(canvas: CGSize(width: 800, height: 600), tile: CGSize(width: 299, height: 299), refit: true)
        XCTAssertTrue(viewport.isFitting)
        XCTAssertEqual(viewport.transform.scale, 299.0 / 400, accuracy: 1e-6)
        XCTAssertEqual(viewport.canvasSize, CGSize(width: 800, height: 600))
        viewport.zoom(to: 2, anchor: CGPoint(x: 100, y: 100))
        viewport.setLayout(canvas: CGSize(width: 800, height: 600), tile: CGSize(width: 299, height: 299), refit: false)
        XCTAssertEqual(viewport.transform.scale, 2, "the same layout keeps the zoom")
    }

    func testExportLayoutPreferences() throws {
        var prefs = ExportPreferences()
        XCTAssertEqual(prefs.layout, .composite)
        prefs.layout = .panel
        XCTAssertTrue(prefs.panel)
        XCTAssertFalse(prefs.separateChannels)
        XCTAssertEqual(prefs.options.channels, .panel)
        prefs.kind = .raw
        XCTAssertEqual(prefs.options.channels, .composite, "raw TIFF ignores the panel")
        prefs.kind = .rendered
        prefs.layout = .separate
        XCTAssertFalse(prefs.panel)
        XCTAssertEqual(prefs.options.channels, .separate)

        // Saved choices round-trip; an older reader sees a panel as Composite (separateChannels false).
        prefs.layout = .panel
        prefs.panelLabels = false
        let data = try JSONEncoder().encode(prefs)
        let back = try JSONDecoder().decode(ExportPreferences.self, from: data)
        XCTAssertEqual(back.layout, .panel)
        XCTAssertFalse(back.panelLabels)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["separateChannels"] as? Bool, false)
        let old = try JSONDecoder().decode(ExportPreferences.self, from: Data(#"{"separateChannels":true}"#.utf8))
        XCTAssertEqual(old.layout, .separate)
        XCTAssertTrue(old.panelLabels)
    }

    @MainActor
    func testPanelExportFromTheWindowUsesTheViewAndTheLanguage() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let model = try await openModel()
        let doc = try XCTUnwrap(model.document)
        doc.viewMode = .split
        doc.splitGrayscale = true
        let style = model.panelStyle(doc, l10n: L10n(code: "tr"))
        XCTAssertTrue(style.grayscale)
        XCTAssertEqual(style.label(.channel(0)), "Kn1")
        XCTAssertEqual(style.label(.merge), "Birleşim")

        var prefs = ExportPreferences()
        prefs.format = .png
        prefs.layout = .panel
        prefs.scaleBar = false
        let ok = await model.export(preferences: prefs, destination: .folder(dir.path), l10n: L10n(code: "en"))
        XCTAssertTrue(ok)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(files[0].contains("_panel"), files[0])
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(dir.appendingPathComponent(files[0]) as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 2 * 32 + 2)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 2 * 24 + 2)
        await model.close()
    }

    /// I-3: the mirrored crosshair marks the centre of the pixel the readout reports (the floored image point).
    @MainActor
    func testMirroredMarkerSitsOnTheReportedPixel() {
        let transform = ViewportTransform(scale: 10, center: CGPoint(x: 8, y: 8))
        let tile = CGSize(width: 160, height: 160)
        // 3.9, 4.2 is pixel (3, 4): its centre 3.5, 4.5, not 4.4, 4.7 (which lies in pixel 4, 4).
        let p = CanvasNSView.markerPoint(CGPoint(x: 3.9, y: 4.2), transform: transform, tileSize: tile)
        let expected = transform.viewPoint(fromImage: CGPoint(x: 3.5, y: 4.5), view: tile)
        XCTAssertEqual(p.x, expected.x, accuracy: 1e-9)
        XCTAssertEqual(p.y, expected.y, accuracy: 1e-9)
        let back = transform.imagePoint(fromView: p, view: tile)
        XCTAssertEqual(Int(back.x.rounded(.down)), 3)
        XCTAssertEqual(Int(back.y.rounded(.down)), 4)
    }
}
