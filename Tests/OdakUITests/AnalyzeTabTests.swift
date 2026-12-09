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
    private func open(_ options: LC3Sample.Options = LC3Sample.Options(),
                      more: [LC3Sample.Options] = []) async throws -> (WindowModel, OpenDocument) {
        let url = dir.appendingPathComponent("lc3-\(UUID().uuidString).lif")
        let written = try LC3Sample.write(to: url, series: [options] + more)[0]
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

        // Live preview off: edits only tag the last run as made with other parameters (owner ruling R4).
        a.livePreview = false
        a.setValue(3, for: .sensitivity)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.peakNstd, 2)
        XCTAssertTrue(a.parametersDiffer(0))
        XCTAssertFalse(a.isStale(0), "\"Out of date\" is for roles and slices")
        a.setValue(2, for: .sensitivity)
        XCTAssertFalse(a.parametersDiffer(0))
        await close(model)
    }

    /// A larger sample, so a run lasts long enough to act on it mid-way.
    private static var slow: LC3Sample.Options {
        var o = LC3Sample.Options()
        o.side = 480
        o.cells = 16
        return o
    }

    /// Cancel before the run starts, and mid-run: no result lands and nothing is left running; the next Analyze
    /// still runs.
    @MainActor
    func testCancelStopsTheRun() async throws {
        let (model, doc) = try await open(Self.slow)
        let a = model.analysis
        XCTAssertTrue(a.analyze())
        XCTAssertTrue(a.isRunning(0))
        a.cancel()
        XCTAssertFalse(a.isRunning(0))
        XCTAssertNil(a.currentRun)

        XCTAssertTrue(a.analyze())
        try await waitUntil("the run to start") { doc.analysesRunning.contains(0) }
        XCTAssertNotNil(a.currentRun)
        a.cancel()
        XCTAssertFalse(a.isRunning(0))
        try await waitUntil("the service to stop", seconds: 60) {
            !doc.analysesRunning.contains(0)
        }
        let service = doc.analysisService, key = doc.analysisKey(0)
        var serviceRunning = true
        for _ in 0..<3000 where serviceRunning {
            serviceRunning = await service.isRunning(key)
            if serviceRunning { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertFalse(serviceRunning)
        await Task.yield()
        XCTAssertNil(doc.analysis(for: 0), "a cancelled run leaves no result")
        XCTAssertNil(a.currentFailure)
        _ = try await analyzeAndWait(model, doc)
        await close(model)
    }

    /// Switching series mid-run: the other series' tab is idle (no progress, no Cancel); back on the running series,
    /// Cancel stops that run.
    @MainActor
    func testRunStateIsPerSeries() async throws {
        let (model, doc) = try await open(Self.slow, more: [LC3Sample.Options()])
        let a = model.analysis
        XCTAssertTrue(a.analyze())
        try await waitUntil("the run to start") { doc.analysesRunning.contains(0) }
        model.setSelection([1])
        XCTAssertEqual(doc.selectedSeries, 1)
        XCTAssertFalse(a.isRunning(1), "series 1 is idle")
        XCTAssertNil(a.currentRun, "no progress for series 1")
        XCTAssertNil(a.blocker, "Analyze is offered on series 1")
        model.setSelection([0])
        XCTAssertTrue(a.isRunning(0))
        XCTAssertNotNil(a.currentRun)
        a.cancel()
        XCTAssertFalse(a.isRunning(0))
        try await waitUntil("the run to stop") { !doc.analysesRunning.contains(0) }
        XCTAssertNil(doc.analysis(for: 0))
        await close(model)
    }

    /// Live preview during an explicit Analyze restarts *that* job (its slice) with the new spot size, never the old
    /// analysis' job (Review Focus 3: latest intent wins).
    @MainActor
    func testLivePreviewKeepsTheExplicitRunsJob() async throws {
        let (model, doc) = try await open(Self.slow)
        let a = model.analysis
        a.liveDelay = .milliseconds(10)
        let first = try await analyzeAndWait(model, doc)
        XCTAssertEqual(first.z, 1)
        model.setZ(0)
        XCTAssertTrue(a.analyze(), "explicit run on slice 0")
        a.setValue(0.6, for: .spotSize)
        try await waitUntil("the live restart") { a.lastLiveAction == .redetect }
        try await waitUntil("the result", seconds: 60) {
            !a.isRunning(0) && doc.analysis(for: 0)?.parameters.spotSizeMicrons == 0.6
        }
        XCTAssertEqual(doc.analysis(for: 0)?.z, 0, "the explicit run's slice, not the old analysis' slice 1")
        await close(model)
    }

    /// A re-classification reuses the cells' geometry; an older overlay build that finishes last never replaces a
    /// newer one.
    @MainActor
    func testOverlayReusesGeometryAndLatestBuildWins() async throws {
        let (model, doc) = try await open()
        let a = model.analysis
        _ = try await analyzeAndWait(model, doc)
        let geometry = try XCTUnwrap(a.overlay.data?.geometry)
        var p = try XCTUnwrap(doc.analysis(for: 0)?.parameters)

        let slowRevision = doc.analysisRevision &+ 1
        let released = Flag()
        a.overlayBuildDelay = { revision in
            guard revision == slowRevision else { return }
            try? await Task.sleep(for: .milliseconds(300))
            released.set()
        }
        let builds = a.overlayBuildCount
        p.rThresh = 1.5
        try doc.reclassify(parameters: p)
        try await waitUntil("the first build to start") { a.overlayBuildCount > builds }
        p.rThresh = 1.8
        try doc.reclassify(parameters: p)
        let newest = doc.analysisRevision
        try await waitUntil("the newest overlay") { a.overlay.data?.revision == newest }
        try await waitUntil("the older build to finish") { released.isSet }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(a.overlay.data?.revision, newest, "the older build did not replace the newer one")
        XCTAssertTrue(a.overlay.data?.geometry === geometry, "re-classification kept the cells' geometry")
        XCTAssertEqual(a.overlay.data?.redCount, doc.analysis(for: 0)?.counts().red)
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
        // Owner ruling R2: "Keep This Result" hides the banner only; the low-focus warning stays on the result.
        for warning in warnings { a.dismissWarning(warning, series: 0) }
        XCTAssertTrue(a.warnings(for: 0).isEmpty)
        let kept = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertTrue(kept.warnings.contains { if case .outOfFocus = $0 { return true }; return false })
        let lines = ResultsOutlineController.warningLines(kept, l10n: L10n(code: "en"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("Slice 1 looks out of focus (") }, "\(lines)")
        XCTAssertTrue(MethodsText.paragraph(for: kept).contains("had a low focus score"))
        XCTAssertEqual(L10n(code: "tr")["Keep This Result"], "Bu Sonucu Koru")

        model.setZ(1)
        a.setValue(2, for: .sensitivity)
        _ = try await analyzeAndWait(model, doc)
        XCTAssertTrue(a.warnings(for: 0).contains { if case .saturated(2, _) = $0 { return true }; return false },
                      "\(a.warnings(for: 0))")
        await close(model)
    }

    // MARK: Final review fixes

    /// UI I1: with several series selected the batch panel's preset is for the batch; live preview never recounts
    /// the series still on the canvas.
    @MainActor
    func testNoLivePreviewInMultiSelect() async throws {
        let (model, doc) = try await open(LC3Sample.Options(), more: [LC3Sample.Options()])
        let a = model.analysis
        a.liveDelay = .milliseconds(10)
        _ = try await analyzeAndWait(model, doc)
        model.setSelection([0, 1])
        XCTAssertTrue(model.isMultiSelect)
        let revision = doc.analysisRevision
        a.setValue(3, for: .ratio)
        a.selectPreset("Test LC3")
        a.setValue(0.6, for: .spotSize)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(a.lastLiveAction)
        XCTAssertEqual(doc.analysisRevision, revision)
        XCTAssertFalse(doc.analysesRunning.contains(0))
        await close(model)
    }

    /// Owner ruling R4: the working parameters belong to the window: another series never overwrites them; a series
    /// analysed with others is tagged, and "Use This Series' Parameters" loads its own without counting again.
    @MainActor
    func testWorkingParametersPersistAcrossSeries() async throws {
        let (model, doc) = try await open(LC3Sample.Options(), more: [LC3Sample.Options()])
        let a = model.analysis
        let first = try await analyzeAndWait(model, doc)
        a.livePreview = false
        a.setValue(3, for: .ratio)
        XCTAssertTrue(a.parametersDiffer(0))
        model.setSelection([1])
        try await Task.sleep(for: .milliseconds(100))
        model.setSelection([0])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(a.text(.ratio), "3.00", "never silently overwritten by the series' own parameters")
        XCTAssertTrue(a.parametersDiffer(0))
        let revision = doc.analysisRevision
        a.livePreview = true
        a.useSeriesParameters()
        XCTAssertEqual(a.draftParameters, first.parameters)
        XCTAssertFalse(a.parametersDiffer(0))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(doc.analysisRevision, revision, "nothing is counted again")
        XCTAssertEqual(L10n(code: "tr")["Use This Series’ Parameters"], "Bu Serinin Parametrelerini Kullan")
        await close(model)
    }

    /// UI I2: Reveal in Viewer selects the cell and centres the view on it once the series' overlay is built.
    @MainActor
    func testRevealInViewerSelectsAndCentresTheCell() async throws {
        let (model, doc) = try await open(LC3Sample.Options(), more: [LC3Sample.Options()])
        let first = try await analyzeAndWait(model, doc)
        let target = try XCTUnwrap(first.cells.last)
        model.setSelection([1])
        try await waitUntil("series 1") { model.analysis.overlay.series == 1 }
        model.viewport.zoom(to: 4, anchor: .zero)
        model.revealCell(document: doc.id, series: 0, cell: target.id)
        try await waitUntil("the selection") { model.analysis.editing.selection == [target.id] }
        XCTAssertEqual(doc.selectedSeries, 0)
        XCTAssertTrue(model.analysis.overlay.visible)
        XCTAssertNil(model.analysis.pendingReveal)
        if model.viewport.imageSize.width > 0 {
            let box = target.bounds
            XCTAssertEqual(model.viewport.transform.center.x, CGFloat(box.minX + box.maxX) / 2, accuracy: 0.5)
            XCTAssertEqual(model.viewport.transform.center.y, CGFloat(box.minY + box.maxY) / 2, accuracy: 0.5)
        }
        await close(model)
    }

    /// UI I3: the ratio helper reverts on its own series when another series is shown or the window closes.
    @MainActor
    func testRatioHelperCancelsOnSeriesChangeAndClose() async throws {
        let (model, doc) = try await open(LC3Sample.Options(), more: [LC3Sample.Options()])
        let a = model.analysis
        let first = try await analyzeAndWait(model, doc)
        let helper = a.ratioHelper
        model.showRatioHelper()
        try await waitUntil("the helper") { helper.isPresented }
        helper.setThreshold(3)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 3)
        model.setSelection([1])
        try await waitUntil("the helper to cancel") { !helper.isPresented }
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, first.parameters.rThresh, "reverted on series 0")
        XCTAssertNil(doc.analysis(for: 1), "nothing leaked to series 1")
        XCTAssertEqual(a.text(.ratio), "2.00")

        model.setSelection([0])
        try await waitUntil("series 0") { doc.selectedSeries == 0 }
        model.showRatioHelper()
        try await waitUntil("the helper") { helper.isPresented }
        helper.setThreshold(4)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 4)
        await close(model)
        XCTAssertFalse(helper.isPresented)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, first.parameters.rThresh, "reverted on close")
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
    func testOverlayTransformMatchesTheCanvasAndMarkersAreBatched() throws {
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

        // 10 000 markers: only the visible ones are stamped.
        let points = (0..<10_000).map { CGPoint(x: Double($0 % 100) + 0.5, y: Double($0 / 100) + 0.5) }
        let t = ViewportTransform(scale: 4, center: CGPoint(x: 50, y: 50))
        let m = AnalysisOverlayGeometry.transform(t, view: view)
        let visible = CGRect(origin: .zero, size: view)
        let shown = AnalysisOverlayGeometry.visiblePoints(points, transform: m, radius: 7, visible: visible)
        // 400 × 300 points at 4 points per pixel: about 100 × 75 pixels (plus the margin), not all 10 000.
        XCTAssertGreaterThan(shown.count, 100 * 75 / 2)
        XCTAssertLessThan(shown.count, 10_000)
        XCTAssertTrue(shown.allSatisfy { visible.insetBy(dx: -9, dy: -9).contains($0) })
        XCTAssertTrue(AnalysisOverlayGeometry.visiblePoints(points, transform: m, radius: 7,
                                                            visible: CGRect(x: -1e5, y: -1e5, width: 1, height: 1)).isEmpty)
        // Sprites: the ring fits its square at 2× (Retina) pixels.
        XCTAssertEqual(AnalysisOverlayGeometry.spriteSide(radius: 7), 18)
        let sprite = try XCTUnwrap(AnalysisOverlayGeometry.sprite(radius: 7, color: AnalysisColors.yellowCG, cross: false,
                                                                 scale: 2))
        XCTAssertEqual(sprite.width, 36)
        XCTAssertNotNil(AnalysisOverlayGeometry.sprite(radius: 3.5, color: AnalysisColors.blackMarkCG, cross: true,
                                                       scale: 1))
        XCTAssertEqual(AnalysisOverlayGeometry.labelPill(7, center: .zero).width, 16)
        XCTAssertEqual(AnalysisOverlayGeometry.labelPill(12, center: .zero).width, 23)
    }

    @MainActor
    func testTileFramesAndMarkerCache() throws {
        let size = CGSize(width: 800, height: 600), image = CGSize(width: 100, height: 80)
        XCTAssertEqual(AnalysisOverlayGeometry.tileFrames(tileCount: nil, splitEmpty: false, size: size, imageSize: image),
                       [CGRect(origin: .zero, size: size)])
        XCTAssertEqual(AnalysisOverlayGeometry.tileFrames(tileCount: 4, splitEmpty: false, size: size, imageSize: image),
                       SplitGrid.frames(count: 4, in: size, gutter: SplitGrid.gutter, aspect: 1.25))
        XCTAssertEqual(AnalysisOverlayGeometry.tileFrames(tileCount: 4, splitEmpty: true, size: size, imageSize: image), [],
                       "every channel hidden: no overlay")
        XCTAssertEqual(AnalysisOverlayGeometry.tileFrames(tileCount: nil, splitEmpty: true, size: size, imageSize: image), [])

        // Outline simplification: within tolerance, far fewer vertices on a circle, full outlines when zoomed in.
        let circle = (0..<400).map { i -> CGPoint in
            let a = Double(i) / 400 * 2 * .pi
            return CGPoint(x: 200 + 100 * cos(a), y: 200 + 100 * sin(a))
        }
        let simple = OverlayGeometry.simplify(circle, tolerance: 2.5)
        XCTAssertLessThan(simple.count, 60)
        XCTAssertGreaterThan(simple.count, 8)
        for p in circle {
            let d = simple.indices.map { i -> CGFloat in
                let a = simple[i], b = simple[(i + 1) % simple.count]
                let dx = b.x - a.x, dy = b.y - a.y, len = max(hypot(dx, dy), 1e-9)
                let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / (len * len)))
                return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
            }.min() ?? 0
            XCTAssertLessThanOrEqual(d, 2.5 + 1e-6)
        }
        let hand = try XCTUnwrap(AnalysisOverlayData.build(handAnalysis(), revision: 1))
        XCTAssertTrue(hand.geometry.outlines(scale: 4).all === hand.geometry.allOutlines)
        XCTAssertTrue(hand.geometry.outlines(scale: 0.1).all === hand.geometry.simplified.last?.all)
        let data = hand
        let cache = OverlayMarkerCache()
        let t = ViewportTransform(scale: 0.2, center: CGPoint(x: 50, y: 40))
        _ = cache.markers(data, transform: t, size: size)
        _ = cache.markers(data, transform: t, size: size)
        XCTAssertEqual(cache.builds, 1, "hover and legend redraws, and every split tile, reuse the positions")
        _ = cache.markers(data, transform: ViewportTransform(scale: 0.25, center: t.center), size: size)
        XCTAssertEqual(cache.builds, 2)
    }

    /// A 4096² analysis with 50 cells and 4000 spots: the overlay's per-frame work, measured with Core Graphics
    /// (debug build): fitted (simplified outlines, clamped markers), zoomed in (culled outlines and markers) and as a
    /// 3 × 3 split view (positions and sprites shared by the tiles). Markers are sprites stamped at cached positions.
    @MainActor
    func testOverlayDrawingTime() throws {
        let side = 4096
        let zero = IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0)
        var cells: [CellRecord] = []
        var spots: [Spot] = []
        for i in 0..<50 {
            let cx = 300 + (i % 7) * 560, cy = 260 + (i / 7) * 510, r = 200
            var bits = [Bool](repeating: false, count: 4 * r * r)
            for y in 0..<(2 * r) {
                for x in 0..<(2 * r) where (x - r) * (x - r) + (y - r) * (y - r) < r * r { bits[y * 2 * r + x] = true }
            }
            let mask = CellMask(id: i + 1, width: side, height: side,
                                bounds: PixelRect(minX: cx - r, minY: cy - r, maxX: cx + r, maxY: cy + r), localBits: bits)
            cells.append(CellRecord(mask, redStatistics: zero))
            for k in 0..<80 {
                let a = Double(k) * 0.7, d = Double(k % 9) * 18
                spots.append(Spot(x: cx + Int(cos(a) * d), y: cy + Int(sin(a) * d), z: 0, cell: i + 1, red: 10, green: 5,
                                  cls: k % 3 == 0 ? .yellow : k % 3 == 1 ? .red : .black))
            }
        }
        let analysis = SeriesAnalysis(series: 0, seriesName: "big", z: 0, depth: 1, width: side, height: side,
                                      pixelSizeMicrons: 0.1, presetName: "p", parameters: PunctaParameters(),
                                      segmentation: SegmentationParameters(), roles: ChannelRoles(nuclei: 0, red: 2, green: 1),
                                      cellOrigin: .nuclei, cells: cells, spots: spots, dogStandardDeviation: 1, prominence: 2)
        let built = Date()
        let data = try XCTUnwrap(AnalysisOverlayData.build(analysis, revision: 1))
        print("OVERLAY-TIME build \(Int(Date().timeIntervalSince(built) * 1000)) ms (off main in the app)")
        let reused = Date()
        _ = AnalysisOverlayData.build(analysis, revision: 2, reuse: data.geometry)
        let reuseMs = Date().timeIntervalSince(reused) * 1000
        print(String(format: "OVERLAY-TIME re-classification rebuild %.2f ms", reuseMs))
        XCTAssertLessThan(reuseMs, 50, "a re-classification only rebuckets the spots")

        // Per frame on the main actor: the marker paths (fetched from the cache, or built when the transform changed)
        // and the strokes, measured here into a 1024 × 768 bitmap with Core Graphics (what the Canvas does).
        let view = CGSize(width: 1024, height: 768)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(view.width), height: Int(view.height), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = CGSize(width: side, height: side)
        let cases: [(String, ViewportTransform, Int?)] = [
            ("fitted", .fit(image: image, in: view), nil),
            ("zoomed in", ViewportTransform(scale: 1, center: CGPoint(x: 1200, y: 1200)), nil),
            ("split 3x3", .fit(image: image, in: CGSize(width: 340, height: 255)), 9),
        ]
        for (name, transform, tiles) in cases {
            let frames = AnalysisOverlayGeometry.tileFrames(tileCount: tiles, splitEmpty: false, size: view, imageSize: image)
            let size = try XCTUnwrap(frames.first?.size)
            func drawFrame(_ cache: OverlayMarkerCache) {
                ctx.clear(CGRect(origin: .zero, size: view))
                let toView = AnalysisOverlayGeometry.transform(transform, view: size)
                let markers = cache.markers(data, transform: transform, size: size)
                let sprites = cache.sprites(radius: markers.radius)
                let stamp = AnalysisOverlayGeometry.spriteSide(radius: markers.radius)
                let visible = AnalysisOverlayGeometry.visibleImageRect(transform, view: size)
                let lod = data.geometry.outlines(scale: transform.scale)
                let outlines = visible.width * visible.height < CGFloat(side * side) / 2
                    ? data.cells.indices.filter { data.cells[$0].bounds.intersects(visible) }.map { lod.outlines[$0] }
                    : [lod.all]
                for frame in frames {
                    ctx.saveGState()
                    ctx.clip(to: frame)
                    ctx.translateBy(x: frame.minX, y: frame.minY)
                    ctx.saveGState()
                    ctx.concatenate(toView)
                    ctx.setLineWidth(1.3 / transform.scale)
                    for path in outlines { ctx.addPath(path) }
                    ctx.strokePath()
                    ctx.restoreGState()
                    for (sprite, points) in [(sprites.black, markers.black), (sprites.red, markers.red),
                                             (sprites.yellow, markers.yellow)] {
                        guard let sprite else { continue }
                        for p in points {
                            ctx.draw(sprite, in: CGRect(x: p.x - stamp / 2, y: p.y - stamp / 2, width: stamp, height: stamp))
                        }
                    }
                    ctx.restoreGState()
                }
            }
            let cache = OverlayMarkerCache()
            var start = Date()
            drawFrame(cache)
            let cold = Date().timeIntervalSince(start) * 1000
            start = Date()
            for _ in 0..<5 { drawFrame(cache) }
            let warm = Date().timeIntervalSince(start) * 1000 / 5
            print(String(format: "OVERLAY-TIME %@: %.1f ms first frame, %.1f ms per redraw (debug, Core Graphics, "
                         + "1024 × 768)", name, cold, warm))
            XCTAssertLessThan(warm, 250, "\(name): the overlay takes too long to draw")
        }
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

/// Ticks on the main actor every 5 ms; fails when a gap of `limit` (50 ms) or more shows the main actor was blocked
/// (OdakCoreTests' `MainActorGapCheck` allows 250 ms for whole-document work).
@MainActor
final class UIHeartbeat {
    /// The longest gap allowed (UI paths: 50 ms).
    var limit: TimeInterval = 0.050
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
        return maxGap >= limit ? [String(format: "main actor was blocked for %.1f ms", maxGap * 1000)] : []
    }
}

/// A one-way flag set from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
