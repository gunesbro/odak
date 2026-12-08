import XCTest
import SwiftUI
import AppKit
import Metal
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// Renders the main views to PNGs (light and dark, English and Turkish) for a visual check on CI. The files go
/// to `$SNAPSHOT_DIR`, else `$RUNNER_TEMP/snapshots`, else `/tmp/odak-snapshots`; CI uploads the folder as
/// the `ui-snapshots` artifact. Views are hosted in an off-screen window and captured with `cacheDisplay`,
/// which, unlike `ImageRenderer`, also draws AppKit-backed controls (lists, sliders, fields, segmented
/// pickers). The Core Animation canvas layer is not captured, so the canvas overlays are shot over a stub
/// image instead.
final class SnapshotTests: XCTestCase {
    private static let variants: [(lang: String, dark: Bool)] = [("en", false), ("en", true), ("tr", false), ("tr", true)]
    private var dir: URL!
    /// `@AppStorage` for the views under test: a throwaway suite, never `UserDefaults.standard`.
    private var defaultsSuite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-snap-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaultsSuite = "odak-snap-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        ActiveAppearance.begin()
    }

    override func tearDown() {
        ActiveAppearance.end()
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    static var outputDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["SNAPSHOT_DIR"], !path.isEmpty { return URL(fileURLWithPath: path) }
        if let temp = env["RUNNER_TEMP"], !temp.isEmpty {
            return URL(fileURLWithPath: temp).appendingPathComponent("snapshots")
        }
        return URL(fileURLWithPath: "/tmp/odak-snapshots")
    }

    // MARK: Fixtures

    private typealias S = SyntheticLIFFile.Series

    private func sampleFile() throws -> URL {
        let url = dir.appendingPathComponent("20261201_sample experiment.lif")
        try SyntheticLIFFile.write([
            S(name: "rfp gfp lc3", width: 128, height: 128, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "rfp gfp lc3 1", width: 128, height: 128, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "rfp gfp lc3 2", width: 128, height: 128, channels: 3, depth: 1, luts: ["Blue", "Green", "Red"]),
            S(name: "LLC2 ki67 map3", width: 64, height: 64, channels: 3, depth: 1, luts: ["Red", "Green", "Blue"]),
            S(name: "LLC2 ki67 map3 1", width: 64, height: 64, channels: 3, depth: 1, luts: ["Red", "Green", "Blue"]),
            S(name: "wt a549 tim23 pink1 with a rather long experiment name", width: 64, height: 64, channels: 2,
              depth: 3, luts: ["Green", "Red"]),
            S(name: "ko a549 tim23 pink1", width: 16, height: 16, channels: 1, depth: 1, missingBlock: true),
        ], to: url)
        return url
    }

    @MainActor
    private func openModel() throws -> WindowModel {
        let url = try sampleFile()
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-snap-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()), recents: recents,
                                exportStore: ExportSettingsStore(defaults: defaults))
        let done = expectation(description: "open")
        Task { @MainActor in
            await model.load(url)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        XCTAssertNotNil(model.document)
        return model
    }

    @MainActor
    private func closeModel(_ model: WindowModel) {
        let done = expectation(description: "close")
        Task { @MainActor in
            await model.close()
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    /// A synthetic "cells" image for the canvas overlay shots.
    private func stubImage(width: Int = 900, height: Int = 600) -> CGImage {
        var rgb = [Float](repeating: 0, count: width * height * 3)
        let blobs: [(Double, Double, Double, SIMD3<Float>)] = [
            (0.38, 0.42, 60, SIMD3(0.29, 0.48, 1)), (0.63, 0.58, 52, SIMD3(0.29, 0.48, 1)),
            (0.40, 0.45, 150, SIMD3(0.2, 0.8, 0.35)), (0.62, 0.60, 140, SIMD3(0.2, 0.8, 0.35)),
            (0.33, 0.38, 6, SIMD3(1, 0.35, 0.35)), (0.58, 0.50, 7, SIMD3(1, 0.35, 0.35)),
        ]
        for y in 0..<height {
            for x in 0..<width {
                for (bx, by, r, c) in blobs {
                    let dx = Double(x) - bx * Double(width), dy = Double(y) - by * Double(height)
                    let v = Float(exp(-(dx * dx + dy * dy) / (2 * r * r)))
                    let o = (y * width + x) * 3
                    rgb[o] += v * c.x
                    rgb[o + 1] += v * c.y
                    rgb[o + 2] += v * c.z
                }
            }
        }
        return Thumbnailer.makeImage(rgb, width: width, height: height)!
    }

    // MARK: Capture

    /// Hosts `view` off-screen at `size`, lets the run loop settle (tasks, list rows), captures it to
    /// `<name>-<lang>-<light|dark>.png` and returns the bitmaps. Every snapshotted view shows text, so the
    /// English and Turkish bitmaps must differ: that proves the language reaches the view.
    @MainActor
    @discardableResult
    private func snapshot<V: View>(_ name: String, size: CGSize, settle: TimeInterval = 0.4,
                                   @ViewBuilder _ view: () -> V) throws -> [NSBitmapImageRep] {
        _ = NSApplication.shared
        let out = Self.outputDirectory
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var reps: [NSBitmapImageRep] = []
        for variant in Self.variants {
            let appearance = NSAppearance(named: variant.dark ? .darkAqua : .aqua)
            let root = view()
                .localized(L10n(code: variant.lang))
                .defaultAppStorage(defaults)
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.controlActiveState, .key)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.appearance = appearance
            // Only the hosting view is captured (no title bar), so the window stays borderless: a titled window
            // would bridge MainWindow's toolbar out of the picture. It still draws as the active key window.
            let window = SnapshotWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered,
                                        defer: false)
            ActiveAppearance.tag(window)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(settle))
            focusFirstList(in: window)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            hosting.layoutSubtreeIfNeeded()
            hosting.display()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let file = out.appendingPathComponent("\(name)-\(variant.lang)-\(variant.dark ? "dark" : "light").png")
            try png.write(to: file)
            XCTAssertGreaterThan(png.count, 1000, file.lastPathComponent)
            XCTAssertGreaterThan(distinctColours(rep), 3, "\(file.lastPathComponent) looks blank")
            reps.append(rep)
            window.contentView = nil
            window.close()
        }
        for (en, tr) in [(0, 2), (1, 3)] {
            XCTAssertTrue(Self.bitmapsDiffer(reps[en], reps[tr]),
                          "\(name): the en and tr snapshots are identical, so the language did not reach the view")
        }
        return reps
    }

    static func bitmapsDiffer(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.bytesPerPlane == b.bytesPerPlane,
              !a.isPlanar, !b.isPlanar, let pa = a.bitmapData, let pb = b.bitmapData else { return true }
        return memcmp(pa, pb, a.bytesPerPlane) != 0
    }

    /// Fails when anything is drawn in the leftmost `points` of `rep` other than full-width lines (dividers).
    /// Content wider than its fixed frame is centred and so spills into this margin: this catches the clipping
    /// that a too-wide language causes.
    static func assertLeftGutterClear(_ reps: [NSBitmapImageRep], width: CGFloat, points: CGFloat, _ name: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        for (index, rep) in reps.enumerated() {
            let scale = CGFloat(rep.pixelsWide) / width
            let last = Int(points * scale)
            var rowsWithContent = 0
            for y in 0..<rep.pixelsHigh {
                guard let first = rep.colorAt(x: 0, y: y)?.usingColorSpace(.sRGB) else { continue }
                for x in 1..<last {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(c.redComponent - first.redComponent) + abs(c.greenComponent - first.greenComponent)
                        + abs(c.blueComponent - first.blueComponent) > 0.06 {
                        rowsWithContent += 1
                        break
                    }
                }
            }
            XCTAssertEqual(rowsWithContent, 0, "\(name) variant \(index): content in the left margin (clipped layout)",
                           file: file, line: line)
        }
    }

    private func distinctColours(_ rep: NSBitmapImageRep, limit: Int = 16) -> Int {
        var seen = Set<UInt32>()
        let stepX = max(1, rep.pixelsWide / 64), stepY = max(1, rep.pixelsHigh / 64)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let v = UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255)
                seen.insert(v)
                if seen.count >= limit { return seen.count }
            }
        }
        return seen.count
    }

    // MARK: Views

    @MainActor
    func testToolbarTitle() throws {
        try snapshot("toolbar-title", size: CGSize(width: 480, height: 44)) {
            LocalizedToolbarTitle()
        }
    }

    @MainActor
    func testEmptyState() throws {
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-snap-\(UUID().uuidString)")!)
        recents.note(RecentFile(path: "/Users/lab/20261124_lc3 flux.lif", seriesCount: 18, bytes: 141_000_000,
                                opened: Date(timeIntervalSince1970: 1_795_000_000)))
        recents.note(RecentFile(path: "/Users/lab/20261201_sample experiment.lif", seriesCount: 29,
                                bytes: 192_000_000, opened: Date()))
        try snapshot("empty-state", size: CGSize(width: 1000, height: 720)) {
            EmptyStateView(recents: recents)
        }
        try snapshot("empty-state-failure", size: CGSize(width: 1000, height: 420)) {
            FailureEmptyState(recents: RecentFiles(defaults: UserDefaults(suiteName: "odak-snap-\(UUID().uuidString)")!))
        }
    }

    @MainActor
    func testSeriesList() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        let thumbnails = try XCTUnwrap(model.thumbnails)
        try snapshot("series-list", size: CGSize(width: 272, height: 620), settle: 0.8) {
            NavigationStack {
                SeriesList(model: model, document: doc, thumbnails: thumbnails, mcpStatus: .on(port: 7421))
            }
        }
        model.setSelection([0, 1, 5])
        try snapshot("series-list-multi", size: CGSize(width: 272, height: 620), settle: 0.4) {
            NavigationStack {
                SeriesList(model: model, document: doc, thumbnails: thumbnails)
            }
        }
        closeModel(model)
    }

    @MainActor
    func testZBar() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        try snapshot("zbar", size: CGSize(width: 1000, height: 48)) {
            ZBar(document: doc) { _ in }
        }
        doc.setProjection(.max)
        try snapshot("zbar-projection", size: CGSize(width: 1000, height: 48)) {
            ZBar(document: doc) { _ in }
        }
        closeModel(model)
    }

    @MainActor
    func testCanvasOverlays() throws {
        let viewport = ViewportModel()
        let size = CGSize(width: 900, height: 600)
        viewport.setViewSize(size)
        viewport.setImageSize(CGSize(width: 1024, height: 1024))
        let image = stubImage()
        let readout = PixelReadout(x: 512, y: 388, values: [142, 61, 9],
                                   colors: [SIMD3(0.29, 0.48, 1), SIMD3(0.2, 0.82, 0.35), SIMD3(1, 0.35, 0.35)])
        try snapshot("canvas-overlays", size: size) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .overlay(alignment: .topTrailing) { ZoomCapsule(viewport: viewport).padding(12) }
                .overlay(alignment: .bottomTrailing) {
                    ScaleBarOverlay(pixelSizeMicrons: 0.142, viewport: viewport)
                        .padding(.trailing, 28)
                        .padding(.bottom, 26)
                }
                .overlay(alignment: .bottomLeading) { PixelReadoutView(readout: readout).padding(12) }
                .overlay(alignment: .top) { RenderingPill().padding(.top, 12) }
        }
    }

    @MainActor
    func testMainWindowBestEffort() throws {
        let url = try sampleFile()
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-snap-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()), recents: recents,
                                exportStore: ExportSettingsStore(defaults: defaults))
        model.showInspector = true
        // The first series is a 5-slice stack, so the full-width Z bar shows along the bottom.
        try snapshot("main-window", size: CGSize(width: 1280, height: 780), settle: 1.5) {
            MainWindow(fileURL: .constant(url), model: model, recents: recents, coordinator: OpenCoordinator())
        }
        closeModel(model)
        try snapshot("main-window-empty", size: CGSize(width: 1280, height: 780), settle: 0.5) {
            MainWindow(fileURL: .constant(nil), recents: recents, coordinator: OpenCoordinator())
        }
    }
}

extension SnapshotTests {
    // MARK: Task 9b: inspector, export, settings

    @MainActor
    func testInspectorChannels() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.inspectorTab = .channels
        try doc.setChannel(0, min: 12, max: 200, gamma: 1.4)
        try doc.setChannel(2, visible: false)
        try snapshot("inspector-channels", size: CGSize(width: 320, height: 820), settle: 1.2) {
            InspectorView(model: model, document: doc)
        }
        closeModel(model)
    }

    @MainActor
    func testInspectorInfo() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.inspectorTab = .info
        try snapshot("inspector-info", size: CGSize(width: 320, height: 820), settle: 0.6) {
            InspectorView(model: model, document: doc)
        }
        model.inspectorTab = .export
        try snapshot("inspector-export", size: CGSize(width: 320, height: 520), settle: 0.6) {
            InspectorView(model: model, document: doc)
        }
        closeModel(model)
    }

    @MainActor
    func testExportSheet() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        doc.setProjection(.max)
        let image = stubImage(width: 480, height: 480)
        try snapshot("export-sheet", size: CGSize(width: 620, height: 720), settle: 0.6) {
            ExportSheet(model: model, document: doc, exporter: model.exporter, previewImage: image)
        }
        closeModel(model)
    }

    @MainActor
    func testExportDestinationMenu() throws {
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        var menu = DestinationMenuModel()
        for path in ["/Users/lab/Lab meeting 2026-12", "/Users/lab/ki67 analysis", "/Users/lab/Figures — LC3 paper"] {
            menu.note(path)
        }
        store.menu = menu
        try snapshot("export-destination-menu", size: CGSize(width: 300, height: 240)) {
            DestinationMenuPreview(store: store, selection: .sameFolder).padding(10)
        }
    }

    @MainActor
    func testSettings() throws {
        try snapshot("settings-general", size: CGSize(width: 600, height: 520)) {
            GeneralSettings()
        }
        try snapshot("settings-agents", size: CGSize(width: 600, height: 600)) {
            AgentsSettings()
        }
    }

    // MARK: Task 9c

    @MainActor
    func testSettingsExport() throws {
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        var prefs = ExportPreferences()
        prefs.template = NamingTemplate(pattern: "{series}_{mode}")
        store.defaultPreferences = prefs
        try snapshot("settings-export", size: CGSize(width: 600, height: 640)) {
            ExportSettingsTab(store: store)
        }
    }
}

/// The toolbar title as an open document shows it, formatted in the current language ("40x/1,30" in Turkish).
private struct LocalizedToolbarTitle: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        ToolbarTitle(title: "rfp gfp lc3",
                     subtitle: ViewerFormat.subtitle(fileName: "20261201_sample experiment.lif",
                                                     metadata: LIFMetadata(magnification: 40, numericalAperture: 1.3,
                                                                           systemType: "TCS SP8"),
                                                     locale: l10n.locale))
    }
}

/// The empty state with a failed open, worded in the current language.
private struct FailureEmptyState: View {
    let recents: RecentFiles
    @Environment(\.l10n) private var l10n

    var body: some View {
        EmptyStateView(recents: recents, isDropTargeted: true,
                       failure: ("notes.lif", UserFacingError.notALIF.message(l10n)))
    }
}

/// The "Rendering…" pill in the current language.
private struct RenderingPill: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        StatusPill(text: l10n["Rendering…"], detail: l10n["You can work while the rest loads"])
    }
}

extension SnapshotTests {
    // MARK: Task 14: clipping overlay and solo (ClippingSolo board)

    @MainActor
    func testClippingAndSolo() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.inspectorTab = .channels
        try doc.setChannel(1, min: 12, max: 120, gamma: 1.2)
        doc.soloChannel(1)
        doc.clippingOverlay = true
        let stats = ClippingStats(below: 0.021, atOrAbove: 0.004,
                                  channels: [1: ClippingStats.Channel(below: 0.021, atOrAbove: 0.004)])
        model.clipping.update(stats)
        try snapshot("clipping-solo-inspector", size: CGSize(width: 320, height: 620), settle: 1.0) {
            InspectorView(model: model, document: doc)
        }
        let size = CGSize(width: 900, height: 300)
        let image = stubImage(width: 900, height: 300)
        try snapshot("clipping-solo-canvas", size: size) {
            Image(decorative: image, scale: 1)
                .resizable()
                .overlay(alignment: .topLeading) {
                    CanvasStatusChips(document: doc, clipping: model.clipping) {}.padding(12)
                }
        }
        closeModel(model)
    }
}

extension SnapshotTests {
    // MARK: Task 17: batch export (BatchSelect, BatchExport, BatchDone boards)

    @MainActor
    func testBatchExport() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.setSelection([0, 1, 2, 5])
        let thumbnails = try XCTUnwrap(model.thumbnails)
        try snapshot("batch-select-grid", size: CGSize(width: 900, height: 560), settle: 1.0) {
            SelectionGrid(model: model, document: doc, thumbnails: thumbnails)
        }
        let sheet = try snapshot("batch-export-sheet", size: CGSize(width: 820, height: 760), settle: 0.8) {
            BatchExportSheet(window: model, document: doc)
        }
        Self.assertLeftGutterClear(sheet, width: 820, points: 16, "batch-export-sheet")

        guard MTLCreateSystemDefaultDevice() != nil else { return closeModel(model) }
        let out = dir.appendingPathComponent("Figures — LC3 paper", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let items = [0, 1, 6, 2].map { BatchItem(file: doc.file.url, series: $0) }
        let record = model.viewer.startBatch(BatchJobSpec(items: items, options: ExportOptions(),
                                                          settingsSource: .perSeries, destination: .folder(out),
                                                          template: NamingTemplate(), conflict: .addNumber,
                                                          zMode: .maxProjection))
        let done = expectation(description: "batch")
        Task { @MainActor in
            await record.waitUntilFinished()
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        let popover = try snapshot("batch-done", size: CGSize(width: 380, height: 360)) {
            BatchProgressView(record: record, viewer: model.viewer) {}
        }
        Self.assertLeftGutterClear(popover, width: 380, points: 10, "batch-done")
        closeModel(model)
    }
}

extension SnapshotTests {
    // MARK: v1.1 Task B: split-channel view (SplitView board)

    /// The split view's bands and overlays over the real rendered tiles (`cacheDisplay` cannot draw the canvas's
    /// layers, so the tiles are drawn by SwiftUI at the frames the canvas uses).
    private struct SplitStandIn: View {
        let model: WindowModel
        let document: OpenDocument
        let tiles: [TileImage]

        var body: some View {
            VStack(spacing: 0) {
                SplitTopBand(model: model, document: document, tileCount: tiles.count)
                GeometryReader { geometry in
                    let first = tiles[0].image
                    let frames = SplitGrid.frames(count: tiles.count, in: geometry.size, gutter: SplitGrid.gutter,
                                                  aspect: CGFloat(first.width) / CGFloat(first.height))
                    let grid = frames.dropFirst().reduce(frames[0]) { $0.union($1) }
                    ZStack(alignment: .topLeading) {
                        Color.black
                        Rectangle().fill(Color(cgColor: SplitGrid.gutterColor))
                            .frame(width: grid.width, height: grid.height).offset(x: grid.minX, y: grid.minY)
                        ForEach(Array(zip(tiles, frames).enumerated()), id: \.offset) { _, pair in
                            Image(decorative: pair.0.image, scale: 1).resizable().interpolation(.none)
                                .frame(width: pair.1.width, height: pair.1.height)
                                .offset(x: pair.1.minX, y: pair.1.minY)
                        }
                        SplitTileOverlay(document: document, viewport: model.viewport, tiles: tiles.map(\.tile),
                                         imageSize: CGSize(width: first.width, height: first.height),
                                         pixelSizeMicrons: 0.142, showScaleBar: true)
                    }
                }
                SplitBottomBand(document: document, probe: model.probe)
            }
            .background(Color.black)
        }
    }

    @MainActor
    private func splitTiles(_ model: WindowModel, count: Int) throws -> [TileImage] {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, model.canvas.tiles.count != count || model.canvas.imageRevision != model.document?.revision {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(model.canvas.tiles.count, count)
        return model.canvas.tiles
    }

    /// Three channels and the merge in 2 × 2 (`split-2x2-<lang>-dark` among the variants).
    @MainActor
    func testSplitView2x2() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.toggleSplit()
        let tiles = try splitTiles(model, count: 4)
        XCTAssertEqual(tiles.map(\.tile), [.channel(0), .channel(1), .channel(2), .merge])
        let size = CGSize(width: 900, height: 600)
        model.viewport.setImageSize(CGSize(width: 128, height: 128))
        let tileSide = SplitGrid.frames(count: 4, in: CGSize(width: 900, height: 516), gutter: 2, aspect: 1)[0].size
        model.viewport.setLayout(canvas: CGSize(width: 900, height: 516), tile: tileSide, refit: true)
        try snapshot("split-2x2", size: size, settle: 0.6) {
            SplitStandIn(model: model, document: doc, tiles: tiles)
        }
        closeModel(model)
    }

    /// Grayscale single channels, the merge in colour, merge kept (`split-grayscale-<lang>-light`).
    @MainActor
    func testSplitViewGrayscale() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.toggleSplitGrayscale()
        XCTAssertEqual(doc.viewMode, .split, "Grayscale from the composite switches to the split view")
        try doc.setChannel(0, visible: false)
        let tiles = try splitTiles(model, count: 3)
        XCTAssertEqual(tiles.map(\.tile), [.channel(1), .channel(2), .merge])
        let size = CGSize(width: 900, height: 420)
        model.viewport.setImageSize(CGSize(width: 128, height: 128))
        let tileSide = SplitGrid.frames(count: 3, in: CGSize(width: 900, height: 336), gutter: 2, aspect: 1)[0].size
        model.viewport.setLayout(canvas: CGSize(width: 900, height: 336), tile: tileSide, refit: true)
        try snapshot("split-grayscale", size: size, settle: 0.6) {
            SplitStandIn(model: model, document: doc, tiles: tiles)
        }
        closeModel(model)
    }

    /// Every channel hidden: the centred message instead of a grid.
    @MainActor
    func testSplitViewEmpty() throws {
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.toggleSplit()
        for c in 0..<3 { try doc.setChannel(c, visible: false) }
        XCTAssertTrue(doc.splitTiles.isEmpty)
        try snapshot("split-empty", size: CGSize(width: 600, height: 360)) {
            VStack(spacing: 0) {
                SplitTopBand(model: model, document: doc, tileCount: 0)
                SplitEmptyMessage()
                SplitBottomBand(document: doc, probe: model.probe)
            }
            .background(Color.black)
        }
        closeModel(model)
    }

    /// The export sheet with "Panel (as shown)" (SplitViewExport board).
    @MainActor
    func testExportSheetPanel() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let model = try openModel()
        let doc = try XCTUnwrap(model.document)
        model.toggleSplit()
        _ = try? splitTiles(model, count: 4)
        try snapshot("export-sheet-panel", size: CGSize(width: 620, height: 760), settle: 0.8) {
            ExportSheet(model: model, document: doc, exporter: model.exporter)
        }
        closeModel(model)
    }
}
