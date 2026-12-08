import XCTest
import CoreGraphics
import Metal
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// Logic behind the views: localization, formatting, viewport math, thumbnails and the window model.
final class LogicTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias S = SyntheticLIFFile.Series

    /// Four series in two experiments plus an unreadable one.
    private func sampleFile() throws -> URL {
        let url = dir.appendingPathComponent("sample.lif")
        try SyntheticLIFFile.write([
            S(name: "rfp gfp lc3", width: 64, height: 48, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "rfp gfp lc3 1", width: 64, height: 48, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "LLC2 ki67 map3", width: 32, height: 32, channels: 2, depth: 1, luts: ["Green", "Red"]),
            S(name: "broken", width: 16, height: 16, channels: 1, depth: 1, missingBlock: true),
        ], to: url)
        return url
    }

    // MARK: Localization

    func testL10nReturnsTurkishForTr() {
        let tr = L10n(code: "tr")
        XCTAssertEqual(tr["Open…"], "Aç…")
        XCTAssertEqual(tr["Z slice"], "Z kesiti")
        XCTAssertEqual(tr.format("%lld series", 29), "29 seri")
        XCTAssertEqual(tr.format("%lld of %lld selected", 6, 29), "Seçili: 6 / 29")
        let en = L10n(code: "en")
        XCTAssertEqual(en["Open…"], "Open…")
        XCTAssertEqual(en.format("%lld series", 29), "29 series")
        XCTAssertEqual(L10n(code: "tr")["A key that does not exist"], "A key that does not exist")
        print("L10n uses compiled .lproj tables: \(tr.usesCompiledTable)")
    }

    func testLanguageResolution() {
        XCTAssertEqual(AppLanguage.en.resolved(preferred: ["tr-TR"]), "en")
        XCTAssertEqual(AppLanguage.tr.resolved(preferred: ["en-US"]), "tr")
        XCTAssertEqual(AppLanguage.system.resolved(preferred: ["tr-TR", "en-US"]), "tr")
        XCTAssertEqual(AppLanguage.system.resolved(preferred: ["de-DE"]), "en")
        XCTAssertEqual(AppLanguage(rawValue: "tr"), .tr)
    }

    /// Every `l10n["…"]` / `l10n.format("…")` literal in OdakUI has a Turkish translation in the catalog.
    func testEveryUIStringHasATurkishTranslation() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/OdakUI").standardizedFileURL
        // Every String Catalog of the module (Localizable first; Analyze.xcstrings, … add their keys).
        var strings: [String: Any] = [:]
        let resources = sources.appendingPathComponent("Resources")
        let catalogs = try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "xcstrings" }
            .sorted { ($0.lastPathComponent == "Localizable.xcstrings" ? "" : $0.lastPathComponent)
                < ($1.lastPathComponent == "Localizable.xcstrings" ? "" : $1.lastPathComponent) }
        for catalogURL in catalogs {
            let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
            XCTAssertEqual(catalog["sourceLanguage"] as? String, "en")
            let entries = try XCTUnwrap(catalog["strings"] as? [String: Any])
            strings.merge(entries) { first, _ in first }
        }
        let pattern = try NSRegularExpression(pattern: #"l10n(?:\.format)?[\(\[]"((?:[^"\\]|\\.)*)""#)
        var keys = Set<String>()
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                keys.insert(String(text[Range(match.range(at: 1), in: text)!]))
            }
        }
        XCTAssertGreaterThan(keys.count, 50)
        let tr = L10n(code: "tr")
        for key in keys.sorted() {
            let entry = strings[key] as? [String: Any]
            let value = ((entry?["localizations"] as? [String: Any])?["tr"] as? [String: Any])
                .flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
            XCTAssertNotNil(value, "missing Turkish for “\(key)”")
            if let value { XCTAssertEqual(tr[key], value, "bundle lookup for “\(key)”") }
        }
    }

    // MARK: Formatting

    func testZBarLabels() throws {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(ViewerFormat.zPosition(index: 2, stepMicrons: 3.65, locale: en.locale), "z = 7.30 µm")
        XCTAssertEqual(ViewerFormat.zPosition(index: 2, stepMicrons: 3.65, locale: tr.locale), "z = 7,30 µm")
        XCTAssertNil(ViewerFormat.zPosition(index: 2, stepMicrons: nil, locale: en.locale))
        XCTAssertEqual(ViewerFormat.sliceTotal(depth: 5), "/ 5")

        let file = try LIFFile(url: try sampleFile())
        let stack = file.series[0]
        let step = try XCTUnwrap(stack.zStepMicrons.map(abs))
        XCTAssertEqual(ViewerFormat.zInfo(stack, l10n: en),
                       "Step \(ViewerFormat.microns(step, locale: en.locale)) · 64 × 48 · 8 bit")
        XCTAssertTrue(ViewerFormat.zInfo(stack, l10n: tr).hasPrefix("Adım "))
        XCTAssertEqual(ViewerFormat.dims(stack, l10n: en), "64 × 48 · 5 slices · 3 ch")
        XCTAssertEqual(ViewerFormat.dims(stack, l10n: tr), "64 × 48 · 5 kesit · 3 kn")
        XCTAssertEqual(ViewerFormat.dims(file.series[2], l10n: en), "32 × 32 · 2 ch")
    }

    func testOtherFormats() {
        XCTAssertEqual(ViewerFormat.zoomPercent(0.75, locale: Locale(identifier: "en")), "75%")
        XCTAssertEqual(ViewerFormat.zoomPercent(0.75, locale: Locale(identifier: "tr")), "%75")
        XCTAssertEqual(ViewerFormat.scaleBarLabel(20, locale: Locale(identifier: "en")), "20 µm")
        XCTAssertEqual(ViewerFormat.scaleBarLabel(0.5, locale: Locale(identifier: "en")), "0.5 µm")
        let meta = LIFMetadata(magnification: 40, numericalAperture: 1.3, systemType: "TCS SP8")
        XCTAssertEqual(ViewerFormat.subtitle(fileName: "a.lif", metadata: meta, locale: Locale(identifier: "en")),
                       "a.lif · TCS SP8 · 40x/1.30")
        XCTAssertEqual(ViewerFormat.subtitle(fileName: "a.lif", metadata: LIFMetadata(), locale: Locale(identifier: "en")),
                       "a.lif")
    }

    // MARK: Viewport

    func testFitCentresTheWholeImage() {
        let t = ViewportTransform.fit(image: CGSize(width: 1000, height: 500), in: CGSize(width: 500, height: 500))
        XCTAssertEqual(t.scale, 0.5, accuracy: 1e-9)
        let frame = t.imageFrame(image: CGSize(width: 1000, height: 500), view: CGSize(width: 500, height: 500))
        XCTAssertEqual(frame.minX, 0, accuracy: 1e-9)
        XCTAssertEqual(frame.width, 500, accuracy: 1e-9)
        XCTAssertEqual(frame.midY, 250, accuracy: 1e-9)
    }

    func testZoomKeepsTheAnchorFixedAndPanMovesTheImage() {
        let image = CGSize(width: 1024, height: 1024), view = CGSize(width: 800, height: 600)
        let start = ViewportTransform.fit(image: image, in: view)
        let anchor = CGPoint(x: 300, y: 420)
        let before = start.imagePoint(fromView: anchor, view: view)
        let zoomed = start.zoomed(to: start.scale * 3, anchor: anchor, view: view, image: image)
        let after = zoomed.imagePoint(fromView: anchor, view: view)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-6)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-6)
        // Round trip view → image → view.
        let back = zoomed.viewPoint(fromImage: after, view: view)
        XCTAssertEqual(back.x, anchor.x, accuracy: 1e-6)

        // Dragging right and up moves the image right and up on screen.
        let frame0 = zoomed.imageFrame(image: image, view: view)
        let panned = zoomed.panned(by: CGSize(width: 40, height: 25), image: image)
        let frame1 = panned.imageFrame(image: image, view: view)
        XCTAssertEqual(frame1.minX - frame0.minX, 40, accuracy: 1e-6)
        XCTAssertEqual(frame1.minY - frame0.minY, 25, accuracy: 1e-6)

        // Panning far away keeps the view centre over the image.
        let far = zoomed.panned(by: CGSize(width: 1e6, height: 1e6), image: image)
        XCTAssertEqual(far.center.x, 0)
        XCTAssertEqual(far.center.y, 1024)
        XCTAssertEqual(ViewportTransform.clampScale(1e9), ViewportTransform.maxScale)
    }

    @MainActor
    func testViewportModelRefitsOnResizeOnlyWhileFitting() {
        let model = ViewportModel()
        model.setViewSize(CGSize(width: 400, height: 400))
        model.setImageSize(CGSize(width: 200, height: 100))
        XCTAssertTrue(model.isFitting)
        XCTAssertEqual(model.transform.scale, 2, accuracy: 1e-9)
        model.setViewSize(CGSize(width: 800, height: 800))
        XCTAssertEqual(model.transform.scale, 4, accuracy: 1e-9)
        model.zoomIn()
        XCTAssertFalse(model.isFitting)
        XCTAssertEqual(model.transform.scale, 8, accuracy: 1e-9)
        model.setViewSize(CGSize(width: 400, height: 400))
        XCTAssertEqual(model.transform.scale, 8, accuracy: 1e-9, "a manual zoom survives a resize")
        model.actualSize()
        XCTAssertEqual(model.transform.scale, 1, accuracy: 1e-9)
        model.zoomToFit()
        XCTAssertEqual(model.transform.scale, 2, accuracy: 1e-9)
    }

    // MARK: Thumbnails and readout

    func testThumbnailIsSmallAndColouredAndUnreadableGivesNil() throws {
        let file = try LIFFile(url: try sampleFile())
        let ref = FileRef(file: file)
        let image = try XCTUnwrap(try Thumbnailer.render(ref, series: 0, settings: nil))
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(image.height, 48)
        XCTAssertNil(try Thumbnailer.render(ref, series: 3, settings: nil))

        var hidden = Thumbnailer.defaultSettings(for: file.series[0])
        for i in hidden.indices { hidden[i].visible = false }
        let black = try XCTUnwrap(try Thumbnailer.render(ref, series: 0, settings: hidden))
        XCTAssertEqual(maxByte(black), 0, "no visible channel draws black")
        XCTAssertGreaterThan(maxByte(image), 0)
    }

    func testPixelSamplerReadsRawValuesAndProjection() throws {
        let file = try LIFFile(url: try sampleFile())
        let ref = FileRef(file: file)
        let values = try PixelSampler.values(ref, series: 0, z: 2, t: 0, maxProjection: false, x: 3, y: 4)
        XCTAssertEqual(values, (0..<3).map { SyntheticLIFFile.value(c: $0, z: 2, x: 3, y: 4, bits: 8) })
        let peaks = try PixelSampler.values(ref, series: 0, z: 2, t: 0, maxProjection: true, x: 3, y: 4)
        XCTAssertEqual(peaks, (0..<3).map { c in (0..<5).map { SyntheticLIFFile.value(c: c, z: $0, x: 3, y: 4, bits: 8) }.max()! })
    }

    private func maxByte(_ image: CGImage) -> UInt8 {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        return data.enumerated().filter { $0.offset % 4 != 3 }.map(\.element).max() ?? 0
    }

    // MARK: Window model

    @MainActor
    func testSelectionHistoryAndMultiSelect() async throws {
        let viewer = ViewerState(renderService: RenderService())
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-ui-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: viewer, recents: recents)
        await model.load(try sampleFile())
        XCTAssertEqual(model.phase, .open)
        let doc = try XCTUnwrap(model.document)
        XCTAssertEqual(model.selection, [0])
        XCTAssertEqual(recents.items.first?.seriesCount, 4)

        model.setSelection([2])
        XCTAssertEqual(doc.selectedSeries, 2)
        model.setSelection([1])
        XCTAssertEqual(model.backStack, [0, 2])
        model.goBack()
        XCTAssertEqual(doc.selectedSeries, 2)
        XCTAssertEqual(model.selection, [2])
        XCTAssertTrue(model.canGoForward)
        model.goForward()
        XCTAssertEqual(doc.selectedSeries, 1)

        model.setSelection([3])   // unreadable only: falls back to the shown series
        XCTAssertEqual(model.selection, [1])
        model.setSelection([0, 1, 3])
        XCTAssertEqual(model.selection, [0, 1], "unreadable series are not selectable")
        XCTAssertTrue(model.isMultiSelect)
        XCTAssertEqual(doc.selectedSeries, 1, "multi-select keeps the shown series")
        model.stepZ(by: 1)
        XCTAssertEqual(doc.z, 2, "Z does not move in multi-select")

        model.setSelection([0])
        model.stepZ(by: 10)
        XCTAssertEqual(doc.z, 4, "clamped to the last slice")
        model.toggleProjection()
        XCTAssertEqual(doc.projection, .max)
        model.toggleChannel(1)
        XCTAssertFalse(doc.currentSettings[1].visible)

        await model.close()
        XCTAssertNil(model.document)
        XCTAssertNil(model.canvas.image)
        XCTAssertTrue(viewer.documents.isEmpty)
        XCTAssertEqual(model.phase, .empty)
    }

    @MainActor
    func testOpeningANonLIFFails() async throws {
        let url = dir.appendingPathComponent("notes.lif")
        try Data("hello".utf8).write(to: url)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()),
                                recents: RecentFiles(defaults: UserDefaults(suiteName: "odak-ui-\(UUID().uuidString)")!))
        await model.load(url)
        XCTAssertEqual(model.phase, .failed(url, .notALIF))
        model.dismissFailure()
        XCTAssertEqual(model.phase, .empty)
    }

    @MainActor
    func testRenderLoopDeliversAnImageAndFollowsZ() async throws {
        guard MTLCreateSystemDefaultDeviceAvailable() else { throw XCTSkip("No Metal device") }
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()),
                                recents: RecentFiles(defaults: UserDefaults(suiteName: "odak-ui-\(UUID().uuidString)")!))
        await model.load(try sampleFile())
        let doc = try XCTUnwrap(model.document)
        let rendered = await waitUntil { model.canvas.image != nil }
        XCTAssertTrue(rendered)
        XCTAssertEqual(model.canvas.image?.width, 64)
        let first = model.canvas.image
        model.stepZ(by: 1)
        let followed = await waitUntil { model.canvas.image !== first }
        XCTAssertTrue(followed)
        XCTAssertNil(model.canvas.failure)
        XCTAssertEqual(model.viewport.imageSize, CGSize(width: 64, height: 48))
        _ = doc
        await model.close()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    func testRecentFilesKeepNewestFirstAndLimit() async throws {
        let suite = "odak-ui-\(UUID().uuidString)"
        await MainActor.run {
            let recents = RecentFiles(defaults: UserDefaults(suiteName: suite)!)
            for i in 0..<12 {
                recents.note(RecentFile(path: "/tmp/\(i).lif", seriesCount: i, bytes: 0, opened: Date()))
            }
            recents.note(RecentFile(path: "/tmp/5.lif", seriesCount: 5, bytes: 0, opened: Date()))
            XCTAssertEqual(recents.items.count, RecentFiles.limit)
            XCTAssertEqual(recents.items.first?.path, "/tmp/5.lif")
            let reloaded = RecentFiles(defaults: UserDefaults(suiteName: suite)!)
            XCTAssertEqual(reloaded.items, recents.items)
            recents.clear()
            XCTAssertTrue(recents.items.isEmpty)
        }
    }

    func testOpenCoordinatorRecognisesLIF() {
        XCTAssertTrue(OpenCoordinator.isLIF(URL(fileURLWithPath: "/a/b.LIF")))
        XCTAssertFalse(OpenCoordinator.isLIF(URL(fileURLWithPath: "/a/b.tif")))
        XCTAssertFalse(OpenCoordinator.isLIF(URL(string: "https://example.com/a.lif")!))
    }
}

private func MTLCreateSystemDefaultDeviceAvailable() -> Bool {
    MTLCreateSystemDefaultDevice() != nil
}
