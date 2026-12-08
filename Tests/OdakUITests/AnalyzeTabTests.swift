import XCTest
import SwiftUI
import LIFKit
import LIFRender
import LIFAnalysis
import OdakCore
@testable import OdakUI

/// v1.1 Task D1: the Analyze tab's model (roles, parameters, live preview, states), the overlay's geometry and
/// hit-testing, the commands, and the main actor staying free while analysing and preparing the overlay.
final class AnalyzeTabTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-analyze-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "odak-analyze-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: Helpers

    /// A window with `LC3Sample` open and a preset store of its own whose "Test LC3" preset fits the sample's scale.
    @MainActor
    private func open(_ options: LC3Sample.Options = LC3Sample.Options()) async throws -> (WindowModel, OpenDocument) {
        let written = try LC3Sample.write(to: dir.appendingPathComponent("lc3-\(UUID().uuidString).lif"), options)
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("presets-\(UUID().uuidString)"))
        store.save(AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: LC3Sample.spotSizeMicrons),
                                  rThreshConfirmed: true))
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-analyze-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()), recents: recents,
                                exportStore: ExportSettingsStore(defaults: defaults))
        model.analysis.presetStore = store
        await model.load(written.url)
        let doc = try XCTUnwrap(model.document)
        model.analysis.selectPreset("Test LC3")
        if options.depth > 1 { model.setZ(options.sharpSlice) }
        return (model, doc)
    }

    @MainActor
    private func close(_ model: WindowModel) async {
        await model.close()
    }

    /// Waits (polling the main actor) until `condition` holds, up to `seconds`.
    @MainActor
    private func waitUntil(_ what: String, seconds: Double = 30, until condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private func analyzeAndWait(_ model: WindowModel, _ doc: OpenDocument) async throws -> SeriesAnalysis {
        let before = doc.analysisRevision
        XCTAssertNil(model.analysis.blocker, "\(String(describing: model.analysis.blocker))")
        XCTAssertTrue(model.analysis.analyze())
        try await waitUntil("the analysis") { doc.analysisRevision != before && !doc.analysesRunning.contains(0) }
        try await waitUntil("the overlay") { model.analysis.overlay.data?.revision == doc.analysisRevision }
        return try XCTUnwrap(doc.analysis(for: 0))
    }

    // MARK: Roles and parameters

    @MainActor
    func testRolesAreGuessedAndValidated() async throws {
        let (model, doc) = try await open()
        let a = model.analysis
        XCTAssertEqual(a.roles(for: 0), ChannelRoles(nuclei: 0, red: 2, green: 1))
        XCTAssertTrue(a.rolesAreGuessed(0))
        XCTAssertEqual(a.cellMode(for: 0), .nuclei)
        XCTAssertNil(a.blocker)

        a.setRole(.green, channel: nil, series: 0)
        XCTAssertFalse(a.rolesAreGuessed(0))
        XCTAssertEqual(a.blocker, .roles(.missingRole(.green)))
        XCTAssertFalse(a.analyze(), "Analyze is disabled without a GFP channel")
        a.setRole(.green, channel: 2, series: 0)
        XCTAssertEqual(a.blocker, .roles(.duplicateRole(channel: 2)))
        a.setRole(.green, channel: 1, series: 0)
        XCTAssertNil(a.blocker)

        // No nuclear channel: cells are marked by hand; with none marked yet, Analyze waits for them.
        a.setRole(.nuclei, channel: nil, series: 0)
        XCTAssertEqual(a.cellMode(for: 0), .existing)
        XCTAssertEqual(a.blocker, .noCells)
        a.setCellMode(.nuclei, series: 0)
        XCTAssertEqual(a.blocker, .roles(.noNuclearChannel))
        XCTAssertNil(doc.analysis(for: 0))
        await close(model)
    }

    @MainActor
    func testParametersAreValidatedAndParsed() async throws {
        let (model, _) = try await open()
        let a = model.analysis
        XCTAssertEqual(a.text(.spotSize), "0.50")
        XCTAssertEqual(a.text(.sensitivity), "2.0")
        XCTAssertEqual(a.text(.dimCutoff), "1.0")
        XCTAssertEqual(a.text(.ratio), "2.00")
        XCTAssertFalse(a.presetIsEdited)

        a.setText("abc", for: .spotSize)
        XCTAssertEqual(a.parameterProblem, .spotSize)
        XCTAssertEqual(a.blocker, .parameter(.spotSize))
        XCTAssertNil(a.draftParameters)
        a.setText("0", for: .spotSize)
        XCTAssertTrue(a.isInvalid(.spotSize))
        a.setText("0,25", for: .spotSize)
        XCTAssertEqual(a.draftParameters?.spotSizeMicrons, 0.25)
        XCTAssertNil(a.parameterProblem)
        XCTAssertTrue(a.presetIsEdited)
        a.setText("-1", for: .sensitivity)
        XCTAssertEqual(a.parameterProblem, .sensitivity)
        a.setText("2", for: .sensitivity)
        a.setText("-5", for: .dimCutoff)
        XCTAssertNil(a.parameterProblem, "the macro allows mean − n SD")
        a.setText("0", for: .ratio)
        XCTAssertEqual(a.parameterProblem, .ratio)

        XCTAssertEqual(AnalysisParameterField.spotSize.text(0.125), "0.125")
        XCTAssertEqual(AnalysisParameterField.ratio.text(2), "2.00")
        XCTAssertEqual(AnalysisParameterField.parse(" 1,5 "), 1.5)
        XCTAssertNil(AnalysisParameterField.parse("1e400"))

        // Save writes the fields into the preset; Duplicate makes an unconfirmed copy and chooses it.
        a.setText("2.5", for: .ratio)
        a.savePreset()
        XCTAssertEqual(a.preset.puncta.rThresh, 2.5)
        XCTAssertFalse(a.preset.rThreshConfirmed, "a typed threshold needs confirming in the ratio helper")
        XCTAssertFalse(a.presetIsEdited)
        XCTAssertNotNil(a.duplicateProblem("Test LC3"))
        XCTAssertNotNil(a.duplicateProblem("  "))
        XCTAssertTrue(a.duplicatePreset(named: "Test LC3 copy"))
        XCTAssertEqual(a.presetName, "Test LC3 copy")
        XCTAssertEqual(a.preset.puncta.rThresh, 2.5)
        await close(model)
    }

    @MainActor
    func testMaxProjectionDisablesAnalyzeAndHidesTheOverlay() async throws {
        let (model, doc) = try await open()
        _ = try await analyzeAndWait(model, doc)
        XCTAssertEqual(model.analysis.overlay.placement, .shown)
        XCTAssertTrue(model.analysis.overlay.isShown)
        doc.setProjection(.max)
        XCTAssertEqual(model.analysis.blocker, .maxProjection)
        XCTAssertFalse(model.analysis.analyze())
        try await waitUntil("placement") { model.analysis.overlay.placement == .maxProjection }
        XCTAssertFalse(model.analysis.overlay.isShown)
        XCTAssertFalse(AppCommands.analysisIsAvailable(AnalysisCommandID.editCells,
                                                       UICommandTarget(window: model, l10n: L10n(code: "en"))))
        doc.setProjection(.none)
        try await waitUntil("placement") { model.analysis.overlay.placement == .shown }
        model.setZ(0)
        try await waitUntil("placement") { model.analysis.overlay.placement == .otherSlice(1) }
        await close(model)
    }

    // MARK: Running

    /// Analyze runs off the main actor, fills the overlay (off the main actor too) and the sidebar badge; the main
    /// actor's heartbeat holds throughout.
    @MainActor
    func testAnalyzeFillsTheOverlayWithoutBlockingTheMainActor() async throws {
        let (model, doc) = try await open()
        _ = HeavyWorkProbe.drainMainThreadHits()
        let heartbeat = UIHeartbeat()
        heartbeat.start()
        let a = try await analyzeAndWait(model, doc)
        await heartbeat.stop()
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [], "heavy work ran on the main thread")
        XCTAssertTrue(heartbeat.failures.isEmpty, heartbeat.failures.joined(separator: "; "))

        XCTAssertEqual(a.z, 1)
        XCTAssertFalse(a.cells.isEmpty)
        XCTAssertFalse(a.spots.isEmpty)
        let data = try XCTUnwrap(model.analysis.overlay.data)
        XCTAssertEqual(data.cells.count, a.cells.count)
        let counts = a.counts()
        XCTAssertEqual(data.yellowCount, counts.yellow)
        XCTAssertEqual(data.redCount, counts.red)
        XCTAssertEqual(data.blackCount, counts.black)
        XCTAssertEqual(model.analysis.badges.cells, [0: a.cells.count])
        XCTAssertFalse(model.analysis.isStale(0))

        // Hovering a cell's number finds that cell; the background finds none.
        let first = data.cells[0]
        model.analysis.pointerMoved(first.label)
        XCTAssertEqual(model.analysis.hover.cell, 0)
        XCTAssertEqual(model.analysis.hover.pointer.point, first.label)
        model.analysis.pointerMoved(CGPoint(x: 0.5, y: 0.5))
        XCTAssertNil(model.analysis.hover.cell)
        model.analysis.pointerMoved(nil)
        XCTAssertNil(model.analysis.hover.pointer.point)

        // A, the toolbar toggle: hidden overlay, no hover.
        model.toggleAnalysisOverlay()
        XCTAssertFalse(model.analysis.overlay.isShown)
        model.analysis.pointerMoved(first.label)
        XCTAssertNil(model.analysis.hover.cell)
        model.toggleAnalysisOverlay()
        XCTAssertTrue(model.analysis.overlay.isShown)
        await close(model)
    }

    /// Live preview: a threshold change re-classifies (same spots, new classes); spot changes in a row detect again
    /// once, with the last value (latest wins).
    @MainActor
    func testLivePreviewReclassifiesOrDetectsAgainLatestWins() async throws {
        let (model, doc) = try await open()
        let a = model.analysis
        a.liveDelay = .milliseconds(60)
        let first = try await analyzeAndWait(model, doc)

        a.setValue(1.2, for: .ratio)
        try await waitUntil("re-classification") { doc.analysis(for: 0)?.parameters.rThresh == 1.2 }
        XCTAssertEqual(a.lastLiveAction, .reclassify)
        let reclassified = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(reclassified.spots.map { [$0.x, $0.y] }, first.spots.map { [$0.x, $0.y] })
        XCTAssertEqual(reclassified.cells, first.cells)

        let revision = doc.analysisRevision
        for v in [0.55, 0.6, 0.65, 0.7] { a.setValue(v, for: .spotSize) }
        try await waitUntil("detection") {
            doc.analysis(for: 0)?.parameters.spotSizeMicrons == 0.7 && !doc.analysesRunning.contains(0)
        }
        XCTAssertEqual(a.lastLiveAction, .redetect)
        XCTAssertEqual(doc.analysisRevision, revision &+ 1, "one run for the four edits")
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 1.2, "the tuned threshold is kept")
        XCTAssertEqual(doc.analysis(for: 0)?.cells, first.cells, "counted again in the same cells")

        // Live preview off: edits only mark the last run as out of date.
        a.livePreview = false
        a.setValue(3, for: .sensitivity)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.peakNstd, 2)
        XCTAssertTrue(a.isStale(0))
        a.setValue(2, for: .sensitivity)
        XCTAssertFalse(a.isStale(0))
        await close(model)
    }

    /// Cancel stops the run at once; the next Analyze still runs.
    @MainActor
    func testCancelStopsTheRun() async throws {
        let (model, doc) = try await open()
        XCTAssertTrue(model.analysis.analyze())
        XCTAssertTrue(model.analysis.isRunning)
        model.analysis.cancel()
        XCTAssertFalse(model.analysis.isRunning)
        XCTAssertNil(model.analysis.runFraction)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(doc.analysesRunning.contains(0))
        XCTAssertNil(doc.analysis(for: 0))
        XCTAssertNil(model.analysis.runError)
        _ = try await analyzeAndWait(model, doc)
        await close(model)
    }

    /// The AnalysisStates warnings: saturation, and no puncta on an out-of-focus slice (with the sharpest slice).
    @MainActor
    func testStatesWarnings() async throws {
        var options = LC3Sample.Options()
        options.saturatedFraction = 0.02
        let (model, doc) = try await open(options)
        let a = model.analysis
        model.setZ(0)
        a.setValue(1000, for: .sensitivity)
        _ = try await analyzeAndWait(model, doc)
        let warnings = a.warnings(for: 0)
        XCTAssertTrue(warnings.contains(.noPuncta), "\(warnings)")
        XCTAssertTrue(warnings.contains { if case .outOfFocus(_, 1) = $0 { return true }; return false }, "\(warnings)")
        a.dismissWarning(.noPuncta, series: 0)
        XCTAssertFalse(a.warnings(for: 0).contains(.noPuncta))

        model.setZ(1)
        a.setValue(2, for: .sensitivity)
        _ = try await analyzeAndWait(model, doc)
        XCTAssertTrue(a.warnings(for: 0).contains { if case .saturated(2, _) = $0 { return true }; return false },
                      "\(a.warnings(for: 0))")
        await close(model)
    }

    // MARK: Overlay geometry

    /// Two rectangular cells and three spots, built by hand.
    @MainActor
    private func handAnalysis() -> SeriesAnalysis {
        let zero = IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0)
        func rect(_ id: Int, _ x0: Int, _ y0: Int, _ w: Int, _ h: Int) -> CellRecord {
            CellRecord(CellMask(id: id, width: 100, height: 80, bounds: PixelRect(minX: x0, minY: y0, maxX: x0 + w, maxY: y0 + h),
                                localBits: [Bool](repeating: true, count: w * h)), redStatistics: zero)
        }
        let spots = [Spot(x: 12, y: 12, z: 0, cell: 1, red: 10, green: 10, cls: .yellow),
                     Spot(x: 60, y: 40, z: 0, cell: 2, red: 10, green: 1, cls: .red),
                     Spot(x: 62, y: 44, z: 0, cell: 2, red: 1, green: 1, cls: .black)]
        return SeriesAnalysis(series: 0, seriesName: "s", z: 0, depth: 1, width: 100, height: 80, pixelSizeMicrons: 0.5,
                              presetName: "p", parameters: PunctaParameters(), segmentation: SegmentationParameters(),
                              roles: ChannelRoles(nuclei: 0, red: 2, green: 1), cellOrigin: .manual,
                              cells: [rect(1, 10, 10, 20, 10), rect(2, 50, 30, 30, 30)], spots: spots,
                              dogStandardDeviation: 1, prominence: 2)
    }

    @MainActor
    func testOverlayDataHitTestingAndOutlines() throws {
        let data = try XCTUnwrap(AnalysisOverlayData.build(handAnalysis(), revision: 7))
        XCTAssertEqual(data.cells.map(\.id), [1, 2])
        XCTAssertEqual(data.cells[0].yellow, 1)
        XCTAssertEqual(data.cells[1].red, 1)
        XCTAssertEqual(data.cells[1].black, 1)
        XCTAssertEqual(data.cells[1].ratio, 0)
        XCTAssertNil(data.cells[0].ratio, "no red-only puncta: —")
        XCTAssertEqual(data.cells[0].areaMicrons2, 200 * 0.25, accuracy: 1e-9)
        XCTAssertEqual(data.yellow, [CGPoint(x: 12.5, y: 12.5)])
        XCTAssertEqual(data.red, [CGPoint(x: 60.5, y: 40.5)])
        // Hit-testing: the pixel spans of each row (edges inclusive at the start, exclusive at the end).
        XCTAssertEqual(data.cellIndex(at: CGPoint(x: 10, y: 10)), 0)
        XCTAssertEqual(data.cellIndex(at: CGPoint(x: 29.99, y: 19.99)), 0)
        XCTAssertNil(data.cellIndex(at: CGPoint(x: 30, y: 15)))
        XCTAssertEqual(data.cellIndex(at: CGPoint(x: 79.5, y: 59.5)), 1)
        XCTAssertNil(data.cellIndex(at: CGPoint(x: 40, y: 15)))
        XCTAssertNil(data.cellIndex(at: CGPoint(x: -1, y: 15)))
        XCTAssertNil(data.cellIndex(at: CGPoint(x: 10, y: 500)))
        XCTAssertNil(data.cellIndex(at: CGPoint(x: CGFloat.nan, y: 1)))
        // Labels sit in their cells; outlines follow the pixel edges' midpoints (within half a pixel of the box).
        XCTAssertEqual(data.cells[0].label, CGPoint(x: 20, y: 15))
        let box = data.outlines[0].boundingBoxOfPath
        XCTAssertEqual(box.minX, 10, accuracy: 0.51)
        XCTAssertEqual(box.maxX, 30, accuracy: 0.51)
        XCTAssertEqual(box.minY, 10, accuracy: 0.51)
        XCTAssertEqual(box.maxY, 20, accuracy: 0.51)
        XCTAssertEqual(data.allOutlines.boundingBoxOfPath.maxX, 80, accuracy: 0.51)
    }

    @MainActor
    func testOverlayTransformMatchesTheCanvasAndMarkersAreBatched() {
        let view = CGSize(width: 400, height: 300)
        let image = CGSize(width: 100, height: 80)
        for t in [ViewportTransform.fit(image: image, in: view), ViewportTransform(scale: 3.7, center: CGPoint(x: 20, y: 61)),
                  ViewportTransform(scale: 0.25, center: CGPoint(x: 50, y: 40))] {
            let m = AnalysisOverlayGeometry.transform(t, view: view)
            // The image's corners land where the canvas layer puts them (AppKit y-up frame, flipped).
            let frame = t.imageFrame(image: image, view: view)
            let topLeft = CGPoint(x: 0, y: 0).applying(m), bottomRight = CGPoint(x: 100, y: 80).applying(m)
            XCTAssertEqual(topLeft.x, frame.minX, accuracy: 1e-9)
            XCTAssertEqual(topLeft.y, view.height - frame.maxY, accuracy: 1e-9)
            XCTAssertEqual(bottomRight.x, frame.maxX, accuracy: 1e-9)
            XCTAssertEqual(bottomRight.y, view.height - frame.minY, accuracy: 1e-9)
            // And back: points (not backing pixels) in, image pixels out, whatever the screen's scale factor.
            for p in [CGPoint(x: 13, y: 7), CGPoint(x: 333.5, y: 250.25)] {
                let q = AnalysisOverlayGeometry.imagePoint(p, transform: t, view: view)
                let back = q.applying(m)
                XCTAssertEqual(back.x, p.x, accuracy: 1e-9)
                XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
                for backing in [1.0, 2.0, 3.0] {
                    let pixel = CGPoint(x: p.x * backing, y: p.y * backing)
                    let fromPixel = AnalysisOverlayGeometry.imagePoint(CGPoint(x: pixel.x / backing, y: pixel.y / backing),
                                                                       transform: t, view: view)
                    XCTAssertEqual(fromPixel.x, q.x, accuracy: 1e-9)
                    XCTAssertEqual(fromPixel.y, q.y, accuracy: 1e-9)
                }
            }
        }
        XCTAssertEqual(AnalysisOverlayGeometry.markerRadius(scale: 0.01), 3.5)
        XCTAssertEqual(AnalysisOverlayGeometry.markerRadius(scale: 1), 7)
        XCTAssertEqual(AnalysisOverlayGeometry.markerRadius(scale: 40), 9)

        // 10 000 markers: one path, with only the visible ones in it.
        let points = (0..<10_000).map { CGPoint(x: Double($0 % 100) + 0.5, y: Double($0 / 100) + 0.5) }
        let t = ViewportTransform(scale: 4, center: CGPoint(x: 50, y: 50))
        let m = AnalysisOverlayGeometry.transform(t, view: view)
        let visible = CGRect(origin: .zero, size: view)
        let rings = AnalysisOverlayGeometry.rings(points, transform: m, radius: 7, visible: visible)
        var ellipses = 0
        rings.applyWithBlock { if $0.pointee.type == .moveToPoint { ellipses += 1 } }
        // 400 × 300 points at 4 points per pixel: about 100 × 75 pixels (plus the margin), not all 10 000.
        XCTAssertGreaterThan(ellipses, 100 * 75 / 2)
        XCTAssertLessThan(ellipses, 10_000)
        XCTAssertTrue(rings.boundingBoxOfPath.insetBy(dx: -1, dy: -1).intersects(visible))
        let crosses = AnalysisOverlayGeometry.crosses([CGPoint(x: 50, y: 50)], transform: m, radius: 6, visible: visible)
        XCTAssertEqual(crosses.boundingBoxOfPath.width, 7.8, accuracy: 1e-9)
        XCTAssertTrue(AnalysisOverlayGeometry.rings(points, transform: m, radius: 7,
                                                    visible: CGRect(x: -1e5, y: -1e5, width: 1, height: 1)).isEmpty)
        XCTAssertEqual(AnalysisOverlayGeometry.labelPill(7, center: .zero).width, 16)
        XCTAssertEqual(AnalysisOverlayGeometry.labelPill(12, center: .zero).width, 23)
    }

    // MARK: Commands and strings

    @MainActor
    func testCommandsAreRegisteredAndBound() {
        let analyze = AppCommands.command(AnalysisCommandID.analyze)
        XCTAssertEqual(analyze?.shortcut, .command("a", [.option]))
        XCTAssertEqual(AppCommands.command(AnalysisCommandID.toggleOverlay)?.shortcut, .viewport(.character("a")))
        XCTAssertNotNil(AppCommands.command(AnalysisCommandID.editCells))
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 0, characters: "a", flags: []), .toggleAnalysisOverlay)
        XCTAssertNil(CanvasKey.plainKey(keyCode: 0, characters: "a", flags: .command))
        XCTAssertFalse(AppCommands.analysisIsAvailable(AnalysisCommandID.analyze, nil))
        let tr = L10n(code: "tr"), en = L10n(code: "en")
        XCTAssertEqual(tr["Analyze"], "Analiz")
        XCTAssertEqual(tr["Analyze (button)"], "Analiz Et")
        XCTAssertEqual(en["Analyze (button)"], "Analyze")
        XCTAssertEqual(tr["Cells (count)"], "Hücre")
        XCTAssertEqual(tr["Cancel"], "Vazgeç", "the main catalog still comes first")
        XCTAssertEqual(AppCommands.help(AnalysisCommandID.toggleOverlay, en), "Show Analysis Overlay (A)")
        XCTAssertEqual(AnalysisText.percent(3.2, l10n: tr), "%3,2")
        XCTAssertEqual(AnalysisText.percent(3.2, l10n: en), "3.2 %")
        XCTAssertEqual(AnalysisText.ratio(nil, l10n: en), "—")
    }
}

/// Ticks on the main actor every 5 ms; fails when a gap of 250 ms or more shows the main actor was blocked (the
/// same rule as OdakCoreTests' `MainActorGapCheck`).
@MainActor
final class UIHeartbeat {
    private var gaps: [TimeInterval] = []
    private var last: TimeInterval = 0
    private var task: Task<Void, Never>?

    func start() {
        last = ProcessInfo.processInfo.systemUptime
        task = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
                let now = ProcessInfo.processInfo.systemUptime
                self.gaps.append(now - self.last)
                self.last = now
            }
        }
    }

    func stop() async {
        task?.cancel()
        await task?.value
    }

    var failures: [String] {
        let gaps = Array(self.gaps.dropFirst())
        guard gaps.count > 5 else { return ["heartbeat ticked only \(gaps.count) times"] }
        let maxGap = gaps.max() ?? 0
        return maxGap >= 0.250 ? [String(format: "main actor was blocked for %.1f ms", maxGap * 1000)] : []
    }
}
