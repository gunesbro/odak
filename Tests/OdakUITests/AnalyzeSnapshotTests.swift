import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import LIFAnalysis
import OdakCore
@testable import OdakUI

/// v1.1 Task D1 snapshots (en/tr, light/dark, through `SnapshotTests.snapshot`): the Analyze tab after a run, the
/// on-image overlay with its legend and a hover tooltip, the sidebar badge, and the four AnalysisStates.
extension SnapshotTests {
    /// A window with `LC3Sample` open (its own preset store, "Test LC3" chosen), on the sharp slice.
    @MainActor
    private func openLC3(_ options: LC3Sample.Options = LC3Sample.Options()) throws -> WindowModel {
        let written = try LC3Sample.write(to: dir.appendingPathComponent("lc3-\(UUID().uuidString).lif"), options)
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("presets-\(UUID().uuidString)"))
        store.save(AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: LC3Sample.spotSizeMicrons),
                                  rThreshConfirmed: true))
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-snap-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService(), autoContrastOnOpen: true),
                                recents: recents, exportStore: ExportSettingsStore(defaults: defaults))
        model.analysis.presetStore = store
        let done = expectation(description: "open")
        Task { @MainActor in
            await model.load(written.url)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertNotNil(model.document)
        model.analysis.selectPreset("Test LC3")
        model.analysis.livePreview = false
        if options.depth > 1 { model.setZ(options.sharpSlice) }
        model.inspectorTab = .analyze
        return model
    }

    /// Runs Analyze and waits for the result and its overlay.
    @MainActor
    private func runAnalysis(_ model: WindowModel) {
        guard let doc = model.document else { return XCTFail("no document") }
        let before = doc.analysisRevision
        XCTAssertTrue(model.analysis.analyze(), "\(String(describing: model.analysis.blocker))")
        spinAnalyze(60) {
            doc.analysisRevision != before && !doc.analysesRunning.contains(doc.selectedSeries)
                && model.analysis.overlay.data?.revision == doc.analysisRevision
        }
        XCTAssertNotNil(model.analysis.overlay.data, "the overlay was prepared")
    }

    @MainActor
    private func spinAnalyze(_ seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    @MainActor
    func testAnalyzeTab() throws {
        let model = try openLC3()
        let doc = try XCTUnwrap(model.document)
        runAnalysis(model)
        try snapshot("analyze-tab", size: CGSize(width: 320, height: 980), settle: 0.8) {
            InspectorView(model: model, document: doc)
        }
        // Changed parameters mark the last run as out of date.
        model.analysis.setValue(3, for: .sensitivity)
        try snapshot("analyze-tab-stale", size: CGSize(width: 320, height: 980), settle: 0.5) {
            InspectorView(model: model, document: doc)
        }
        try snapshot("analysis-sidebar", size: CGSize(width: 272, height: 200), settle: 0.8) {
            NavigationStack {
                SeriesList(model: model, document: doc, thumbnails: model.thumbnails!, mcpStatus: .on(port: 7421))
            }
        }
        closeModel(model)
    }

    @MainActor
    func testAnalysisOverlay() throws {
        var options = LC3Sample.Options()
        options.side = 320
        options.pixelSizeMicrons = 0.25
        options.cells = 6
        let model = try openLC3(options)
        model.analysis.setValue(0.25, for: .spotSize)
        runAnalysis(model)
        spinAnalyze(10) { model.canvas.image != nil }
        let image = try XCTUnwrap(model.canvas.image)
        let size = CGSize(width: 720, height: 560)
        let imageSize = CGSize(width: image.width, height: image.height)
        model.viewport.setViewSize(size)
        model.viewport.setImageSize(imageSize)
        model.viewport.zoomToFit()
        let data = try XCTUnwrap(model.analysis.overlay.data)
        model.analysis.pointerMoved(data.cells[0].label)
        XCTAssertEqual(model.analysis.hover.cell, 0)
        let frame = model.viewport.transform.imageFrame(image: imageSize, view: size)
        let doc = try XCTUnwrap(model.document)
        try snapshot("analysis-overlay", size: size, settle: 0.5) {
            ZStack(alignment: .topLeading) {
                Color.black
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: size.height - frame.midY)
                AnalysisOverlayCanvas(state: model.analysis.overlay, hover: model.analysis.hover,
                                      viewport: model.viewport, tileCount: nil, imageSize: imageSize)
                AnalysisCanvasChips(state: model.analysis.overlay, model: model.analysis, document: doc) { _ in }
                    .padding(12)
                AnalysisTooltip(state: model.analysis.overlay, hover: model.analysis.hover,
                                pointer: model.analysis.hover.pointer, viewport: model.viewport, tileCount: nil,
                                imageSize: imageSize)
            }
        }
        // Another slice: the hint chip instead of the markers.
        model.setZ(0)
        spinAnalyze(2) { model.analysis.overlay.placement == .otherSlice(1) }
        try snapshot("analysis-overlay-other-slice", size: CGSize(width: 420, height: 80), settle: 0.3) {
            ZStack(alignment: .topLeading) {
                Color.black
                AnalysisCanvasChips(state: model.analysis.overlay, model: model.analysis, document: doc) { _ in }
                    .padding(12)
            }
        }
        closeModel(model)
    }

    /// AnalysisStates board: 1 no nuclear channel, 2 GFP role missing, 3 saturated mRFP, 4 no puncta on an
    /// out-of-focus slice.
    @MainActor
    func testAnalysisStates() throws {
        let size = CGSize(width: 320, height: 760)
        var noNuclei = LC3Sample.Options()
        noNuclei.luts = ["GFP", "mRFP"]
        let a = try openLC3(noNuclei)
        XCTAssertEqual(a.analysis.blocker, .noCells)
        try snapshot("analysis-state-no-nuclei", size: size, settle: 0.6) {
            InspectorView(model: a, document: a.document!)
        }
        closeModel(a)

        let b = try openLC3()
        b.analysis.setRole(.green, channel: nil, series: 0)
        XCTAssertEqual(b.analysis.blocker, .roles(.missingRole(.green)))
        try snapshot("analysis-state-missing-gfp", size: size, settle: 0.6) {
            InspectorView(model: b, document: b.document!)
        }
        closeModel(b)

        var saturated = LC3Sample.Options()
        saturated.saturatedFraction = 0.03
        let c = try openLC3(saturated)
        runAnalysis(c)
        XCTAssertTrue(c.analysis.warnings(for: 0).contains { if case .saturated = $0 { return true }; return false })
        try snapshot("analysis-state-saturated", size: CGSize(width: 320, height: 980), settle: 0.6) {
            InspectorView(model: c, document: c.document!)
        }
        closeModel(c)

        // A saturated band in the sharp slice only (its SD swamps every spot there); slice 1 is a dim copy.
        var dim = LC3Sample.Options()
        dim.saturatedFraction = 0.02
        let d = try openLC3(dim)
        d.setZ(0)
        d.analysis.setValue(1000, for: .sensitivity)
        runAnalysis(d)
        XCTAssertTrue(d.analysis.warnings(for: 0).contains(.noPuncta), "\(d.analysis.warnings(for: 0))")
        try snapshot("analysis-state-no-puncta", size: CGSize(width: 320, height: 980), settle: 0.6) {
            InspectorView(model: d, document: d.document!)
        }
        // Max projection: Analyze disabled with the one-click switch back to Slice.
        d.document!.setProjection(.max)
        try snapshot("analysis-state-max-projection", size: size, settle: 0.6) {
            InspectorView(model: d, document: d.document!)
        }
        closeModel(d)
    }
}
