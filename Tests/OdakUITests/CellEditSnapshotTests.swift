import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import LIFAnalysis
import OdakCore
@testable import OdakUI

/// v1.1 Task D2 snapshots (en/tr, light/dark): cell editing on the image (tools, a selected cell with handles, a
/// split line in progress with its hint, the undo toast after a delete), the Analyze tab's LAST RUN while editing,
/// and the red/green threshold helper (CellEditing and RatioHelper boards).
extension SnapshotTests {
    @MainActor
    private func openEditing(confirmed: Bool) throws -> WindowModel {
        var options = LC3Sample.Options()
        options.side = 320
        options.pixelSizeMicrons = 0.25
        options.cells = 6
        let written = try LC3Sample.write(to: dir.appendingPathComponent("20261201_sample experiment.lif"), options)
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("presets-\(UUID().uuidString)"))
        store.save(AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: 0.25),
                                  rThreshConfirmed: confirmed))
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
        let doc = try XCTUnwrap(model.document)
        model.analysis.selectPreset("Test LC3")
        model.analysis.livePreview = false
        model.setZ(options.sharpSlice)
        model.inspectorTab = .analyze
        let before = doc.analysisRevision
        XCTAssertTrue(model.analysis.analyze(), "\(String(describing: model.analysis.blocker))")
        spinEditing(60) {
            doc.analysisRevision != before && !doc.analysesRunning.contains(0)
                && model.analysis.overlay.data?.revision == doc.analysisRevision
        }
        spinEditing(10) { model.canvas.image != nil }
        return model
    }

    @MainActor
    private func spinEditing(_ seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    @MainActor
    func testCellEditing() throws {
        let model = try openEditing(confirmed: true)
        let doc = try XCTUnwrap(model.document)
        let e = model.analysis.editing
        e.toastDuration = .seconds(600)
        let image = try XCTUnwrap(model.canvas.image)
        let size = CGSize(width: 760, height: 620)
        let imageSize = CGSize(width: image.width, height: image.height)
        model.viewport.setViewSize(size)
        model.viewport.setImageSize(imageSize)
        model.viewport.zoomToFit()

        // Delete the last cell (the toast with Undo), then select the biggest one and start a split line across it.
        var data = try XCTUnwrap(model.analysis.overlay.data)
        e.begin()
        let last = try XCTUnwrap(data.cells.last?.id)
        e.setSelection([last])
        let revision = doc.analysisRevision
        e.deleteSelected()
        spinEditing(30) {
            e.pending == 0 && doc.analysisRevision != revision && model.analysis.overlay.data?.revision == doc.analysisRevision
        }
        data = try XCTUnwrap(model.analysis.overlay.data)
        let big = try XCTUnwrap(data.cells.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        e.setSelection([big.id])
        e.setTool(.split)
        _ = e.canvasPointer(.down, at: CGPoint(x: big.bounds.maxX + 2, y: big.bounds.minY + 2), clickCount: 1, modifiers: [])
        _ = e.canvasPointer(.up, at: CGPoint(x: big.bounds.maxX + 2, y: big.bounds.minY + 2), clickCount: 1, modifiers: [])
        _ = e.canvasPointer(.move, at: CGPoint(x: big.label.x - 4, y: big.label.y + 8), clickCount: 0, modifiers: [])
        spinEditing(1) { false }
        XCTAssertNotNil(e.toast)
        XCTAssertEqual(e.sketch.stroke.count, 1)
        let frame = model.viewport.transform.imageFrame(image: imageSize, view: size)
        try snapshot("cell-editing", size: size, settle: 0.6) {
            ZStack(alignment: .topLeading) {
                Color.black
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: size.height - frame.midY)
                AnalysisOverlayCanvas(state: model.analysis.overlay, hover: model.analysis.hover,
                                      viewport: model.viewport, tileCount: nil, imageSize: imageSize)
                CellEditOverlay(model: model.analysis, viewport: model.viewport, tileCount: nil, imageSize: imageSize)
                VStack(alignment: .leading, spacing: 8) {
                    AnalysisCanvasChips(state: model.analysis.overlay, model: model.analysis, document: doc) { _ in }
                    CellEditTools(editing: e)
                }
                .padding(12)
            }
        }
        // The inspector while editing: the selected cell in LAST RUN, the hand edits noted for Methods.
        e.cancelStroke()
        try snapshot("analyze-tab-editing", size: CGSize(width: 320, height: 980), settle: 0.6) {
            InspectorView(model: model, document: doc)
        }
        closeModel(model)
    }

    @MainActor
    func testRatioHelper() throws {
        let model = try openEditing(confirmed: false)
        let helper = model.analysis.ratioHelper
        spinEditing(5) { helper.isPresented }
        XCTAssertTrue(helper.isPresented, "the first run with an unconfirmed preset offers the helper")
        // The preview of the run that just finished, as the helper opened it (no second prepare()).
        spinEditing(10) { helper.previewState != .loading }
        XCTAssertEqual(helper.previewState, .ready)
        helper.setThreshold(2.6)
        XCTAssertNotNil(helper.preview)
        try snapshot("ratio-helper", size: CGSize(width: 560, height: 660), settle: 0.5) {
            RatioHelperView(helper: helper)
        }
        closeModel(model)
    }
}
