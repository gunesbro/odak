import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import LIFAnalysis
import OdakCore
@testable import OdakUI

/// v1.1 Task D2: cell editing (tools, selection, keys, edits through the document with named undo and toasts, the
/// overlay rebuilding only the touched cells), live redetection keeping the edits' undo steps (M6), and the ratio
/// helper (histogram maths, live re-classification, Confirm stored in the preset, Cancel).
final class CellEditingTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-edit-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "odak-edit-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: Helpers

    @MainActor
    private func open(confirmed: Bool = true, reopen: Bool = false) async throws
        -> (WindowModel, OpenDocument, AnalysisPresetStore) {
        let url = dir.appendingPathComponent("20261201_sample experiment.lif")
        if !reopen { _ = try LC3Sample.write(to: url, LC3Sample.Options()) }
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("presets-\(UUID().uuidString)"))
        store.save(AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: LC3Sample.spotSizeMicrons),
                                  rThreshConfirmed: confirmed))
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-edit-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()), recents: recents,
                                exportStore: ExportSettingsStore(defaults: defaults))
        model.analysis.presetStore = store
        await model.load(url)
        let doc = try XCTUnwrap(model.document)
        model.analysis.selectPreset("Test LC3")
        model.setZ(LC3Sample.Options().sharpSlice)
        return (model, doc, store)
    }

    @MainActor
    private func waitUntil(_ what: String, seconds: Double = 30, until condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private func analyze(_ model: WindowModel, _ doc: OpenDocument) async throws -> SeriesAnalysis {
        let before = doc.analysisRevision
        XCTAssertTrue(model.analysis.analyze(), "\(String(describing: model.analysis.blocker))")
        try await waitUntil("the analysis") { doc.analysisRevision != before && !doc.analysesRunning.contains(0) }
        try await overlay(model, doc)
        return try XCTUnwrap(doc.analysis(for: 0))
    }

    /// Waits for the overlay of the document's current analysis.
    @MainActor
    private func overlay(_ model: WindowModel, _ doc: OpenDocument) async throws {
        try await waitUntil("the overlay") { model.analysis.overlay.data?.revision == doc.analysisRevision }
    }

    /// Waits until the edits sent are done and the overlay shows the result.
    @MainActor
    private func settle(_ model: WindowModel, _ doc: OpenDocument, after revision: UInt64) async throws {
        try await waitUntil("the edit") { model.analysis.editing.pending == 0 && doc.analysisRevision != revision }
        try await overlay(model, doc)
    }

    @MainActor
    private func click(_ e: CellEditModel, _ q: CGPoint, count: Int = 1) {
        if !e.canvasPointer(.down, at: q, clickCount: count, modifiers: []) {
            _ = e.canvasPointer(.click, at: q, clickCount: count, modifiers: [])
        } else {
            _ = e.canvasPointer(.up, at: q, clickCount: count, modifiers: [])
        }
    }

    @MainActor
    private func key(_ e: CellEditModel, _ characters: String, code: UInt16 = 0) -> Bool {
        e.canvasKey(keyCode: code, characters: characters, modifiers: [])
    }

    // MARK: Editing

    @MainActor
    func testToolsSelectionAndKeys() async throws {
        let (model, doc, _) = try await open()
        let first = try await analyze(model, doc)
        let e = model.analysis.editing
        let data = try XCTUnwrap(model.analysis.overlay.data)
        let a = data.cells[0], b = data.cells[1]

        // Viewing: a click selects, ⇧-click adds, a click on the background clears; nothing is taken from the pan.
        XCTAssertFalse(e.canvasPointer(.down, at: a.label, clickCount: 1, modifiers: []))
        _ = e.canvasPointer(.click, at: a.label, clickCount: 1, modifiers: [])
        XCTAssertEqual(e.selection, [a.id])
        _ = e.canvasPointer(.click, at: b.label, clickCount: 1, modifiers: .shift)
        XCTAssertEqual(e.selection, [a.id, b.id])
        XCTAssertEqual(e.menu.selected, 2)
        XCTAssertTrue(AppCommands.cellEditIsAvailable(AnalysisCommandID.mergeCells, model))
        XCTAssertFalse(AppCommands.cellEditIsAvailable(AnalysisCommandID.splitCell, model))
        _ = e.canvasPointer(.click, at: CGPoint(x: 0.5, y: 0.5), clickCount: 1, modifiers: [])
        XCTAssertEqual(e.selection, [])
        XCTAssertFalse(AppCommands.cellEditIsAvailable(AnalysisCommandID.deleteCell, model))
        XCTAssertNil(e.canvasCursor)
        XCTAssertFalse(key(e, "c"), "tool keys only while editing")

        // A double-click on a cell edits it: tools, handles on its outline, the tooltip drops its hint.
        XCTAssertTrue(e.canvasPointer(.down, at: a.label, clickCount: 2, modifiers: []))
        XCTAssertTrue(e.isActive)
        XCTAssertTrue(model.analysis.overlay.editing)
        XCTAssertTrue(e.menu.editing)
        XCTAssertEqual(e.selection, [a.id])
        XCTAssertEqual(e.tool, .select)
        XCTAssertGreaterThanOrEqual(e.sketch.handles.count, 3)
        XCTAssertLessThanOrEqual(e.sketch.handles.count, CellEditModel.maxHandles)
        XCTAssertTrue(key(e, "c"))
        XCTAssertEqual(e.tool, .add)
        XCTAssertEqual(e.canvasCursor, .crosshair)
        XCTAssertTrue(key(e, "D"))
        XCTAssertEqual(e.tool, .draw)
        XCTAssertTrue(key(e, "l"))
        XCTAssertEqual(e.tool, .split)
        XCTAssertFalse(e.canvasKey(keyCode: 0, characters: "v", modifiers: .command), "⌘V is not a tool key")

        // Split: the first click starts the line, Esc drops it, a second Esc leaves editing.
        click(e, CGPoint(x: a.bounds.minX - 2, y: a.label.y))
        XCTAssertEqual(e.sketch.stroke.count, 1)
        _ = e.canvasPointer(.move, at: a.label, clickCount: 0, modifiers: [])
        XCTAssertEqual(e.sketch.cursor, a.label)
        XCTAssertTrue(key(e, "\u{1b}", code: 53))
        XCTAssertTrue(e.sketch.stroke.isEmpty)
        XCTAssertTrue(e.isActive)
        XCTAssertTrue(key(e, "\u{1b}", code: 53))
        XCTAssertFalse(e.isActive)
        XCTAssertTrue(e.sketch.handles.isEmpty, "handles only while editing")
        XCTAssertEqual(e.selection, [a.id], "the selection stays")
        XCTAssertEqual(doc.analysis(for: 0), first, "nothing was edited")

        // Return leaves editing; another series or slice ends it too.
        e.begin()
        XCTAssertTrue(key(e, "\r", code: 36))
        XCTAssertFalse(e.isActive)
        e.begin()
        model.setZ(0)
        try await waitUntil("edit mode to end on another slice") { !e.isActive }
        // Edit Cells on another slice goes back to the analysed one.
        model.beginCellEditing()
        XCTAssertEqual(doc.z, first.z)
        XCTAssertTrue(e.isActive)
        await model.close()
    }

    @MainActor
    func testEditsRecountUndoAndRebuildOnlyTouchedCells() async throws {
        let (model, doc, _) = try await open()
        let first = try await analyze(model, doc)
        let e = model.analysis.editing
        e.toastDuration = .seconds(60)
        var data = try XCTUnwrap(model.analysis.overlay.data)
        let byArea = data.cells.sorted { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
        let big = byArea[0], victim = byArea[byArea.count - 1]

        // Delete (⌫ on the selection): off the main thread, one named step, a toast with Undo, the overlay keeps the
        // other cells' shapes.
        _ = HeavyWorkProbe.drainMainThreadHits()
        e.begin()
        e.setSelection([victim.id])
        var revision = doc.analysisRevision
        XCTAssertTrue(key(e, "", code: 51))
        try await settle(model, doc, after: revision)
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [], "edits and the overlay ran off the main thread")
        var current = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(current.cells.count, first.cells.count - 1)
        XCTAssertNil(current.cell(victim.id))
        XCTAssertEqual(current.counts().yellow + current.counts().red + current.counts().black,
                       first.spots.count - first.spots.filter { $0.cell == victim.id }.count)
        XCTAssertEqual(doc.undoAction, .deleteCell)
        XCTAssertEqual(e.toast?.message, .deleted([victim.id]))
        XCTAssertEqual(e.toast?.undo, .deleteCell)
        XCTAssertTrue(e.canUndoToast)
        XCTAssertEqual(e.selection, [])
        data = try XCTUnwrap(model.analysis.overlay.data)
        XCTAssertEqual(data.geometry.builtCells, 0, "a delete rebuilds no cell's outline")
        XCTAssertEqual(data.cells.count, current.cells.count)
        XCTAssertEqual(CellEditText.message(.deleted([victim.id]), l10n: L10n(code: "en")), "Deleted Cell \(victim.id)")

        // The toast's Undo puts it back (and is then gone).
        revision = doc.analysisRevision
        e.undoToast()
        XCTAssertNil(e.toast)
        try await overlay(model, doc)
        XCTAssertEqual(doc.analysis(for: 0), first)

        // Split the biggest cell with a line across it: two clicks outside it.
        e.setSelection([big.id])
        e.setTool(.split)
        revision = doc.analysisRevision
        click(e, CGPoint(x: big.bounds.minX - 1.5, y: big.bounds.midY))
        click(e, CGPoint(x: big.bounds.maxX + 1.5, y: big.bounds.midY))
        try await settle(model, doc, after: revision)
        current = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(current.cells.count, first.cells.count + 1, "\(String(describing: e.toast?.message))")
        XCTAssertEqual(doc.undoAction, .splitCell)
        XCTAssertEqual(current.edits.split, 1)
        guard case .split(big.id, pieces: 2)? = e.toast?.message else { return XCTFail("\(String(describing: e.toast))") }
        data = try XCTUnwrap(model.analysis.overlay.data)
        XCTAssertEqual(data.geometry.builtCells, 2, "only the cut cell and its new piece are rebuilt")

        // Merge the two pieces again.
        let newID = try XCTUnwrap(current.cells.map(\.id).max())
        e.setSelection([big.id, newID])
        revision = doc.analysisRevision
        e.mergeSelected()
        try await settle(model, doc, after: revision)
        current = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(current.cells.count, first.cells.count)
        XCTAssertEqual(doc.undoAction, .mergeCells)
        XCTAssertEqual(e.selection, [big.id])

        // Drag a handle of the selected cell outward: only the region between the old and the new handle polygon
        // changes (I2); pixels away from the handle keep their cell.
        e.setTool(.select)
        let beforeDrag = try XCTUnwrap(doc.analysis(for: 0)?.cell(big.id)).mask(width: first.width, height: first.height)
        let handle = try XCTUnwrap(e.sketch.handles.first)
        let around = e.sketch.handles
        XCTAssertGreaterThanOrEqual(around.count, 3)
        let away = CGPoint(x: handle.x + (handle.x - big.label.x > 0 ? 3 : -3), y: handle.y)
        XCTAssertTrue(e.canvasPointer(.down, at: handle, clickCount: 1, modifiers: []))
        _ = e.canvasPointer(.drag, at: away, clickCount: 0, modifiers: [])
        XCTAssertEqual(e.sketch.handles.first, away)
        revision = doc.analysisRevision
        _ = e.canvasPointer(.up, at: away, clickCount: 1, modifiers: [])
        try await settle(model, doc, after: revision)
        XCTAssertEqual(doc.undoAction, .editCellOutline)
        XCTAssertEqual(doc.analysis(for: 0)?.edits.outlinesEdited, 1)
        let afterDrag = try XCTUnwrap(doc.analysis(for: 0)?.cell(big.id)).mask(width: first.width, height: first.height)
        XCTAssertNotEqual(afterDrag, beforeDrag)
        // The changed region is the two triangles (previous handle, moved handle, next handle) before and after.
        let reach = max(hypot(around[1].x - away.x, around[1].y - away.y),
                        hypot(around[around.count - 1].x - away.x, around[around.count - 1].y - away.y)) + 4
        for y in 0..<first.height {
            for x in 0..<first.width where afterDrag.contains(x: x, y: y) != beforeDrag.contains(x: x, y: y) {
                let near = hypot(CGFloat(x) + 0.5 - away.x, CGFloat(y) + 0.5 - away.y) <= reach
                XCTAssertTrue(near, "pixel \(x), \(y) changed far from the handle")
            }
        }

        // Delete a cell, then draw a box where it was: a new cell from the drawn outline.
        e.setSelection([victim.id])
        revision = doc.analysisRevision
        e.deleteSelected()
        try await settle(model, doc, after: revision)
        e.setTool(.draw)
        let box = victim.bounds
        let corners = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                       CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
        XCTAssertTrue(e.canvasPointer(.down, at: corners[0], clickCount: 1, modifiers: []))
        for p in corners.dropFirst() { _ = e.canvasPointer(.drag, at: p, clickCount: 0, modifiers: []) }
        XCTAssertEqual(e.sketch.stroke.count, 4)
        let cellsBefore = try XCTUnwrap(doc.analysis(for: 0)).cells.count
        revision = doc.analysisRevision
        _ = e.canvasPointer(.up, at: corners[0], clickCount: 1, modifiers: [])
        try await settle(model, doc, after: revision)
        XCTAssertEqual(doc.analysis(for: 0)?.cells.count, cellsBefore + 1)
        XCTAssertEqual(doc.undoAction, .addCell)
        XCTAssertEqual(doc.analysis(for: 0)?.edits.addedByDrawing, 1)
        guard case .added(let added)? = e.toast?.message else { return XCTFail("\(String(describing: e.toast))") }
        XCTAssertEqual(e.selection, [added])

        // Add by click inside a cell that already exists: nothing new, a toast without Undo, no step.
        e.setTool(.add)
        let steps = doc.undoAction
        click(e, big.label)
        let cellsNow = doc.analysis(for: 0)?.cells.count
        try await waitUntil("the failed click") { e.pending == 0 && e.toast?.undo == nil }
        XCTAssertEqual(doc.undoAction, steps)
        XCTAssertEqual(doc.analysis(for: 0)?.cells.count, cellsNow)
        guard case .failed(.noCellAtPoint)? = e.toast?.message else { return XCTFail("\(String(describing: e.toast))") }
        XCTAssertEqual(CellEditText.message(.failed(.noCellAtPoint(x: 0, y: 0)), l10n: L10n(code: "tr")),
                       "Burada hücre bulunamadı — Çiz (D) aracını deneyin")

        // The edits are noted in the inspector and survive closing (sidecar).
        let edits = try XCTUnwrap(doc.analysis(for: 0)?.edits)
        XCTAssertEqual(CellEditText.editedNote(edits, l10n: L10n(code: "en")),
                       "1 cell deleted, 1 merge, 1 split, 1 cell added, 1 outline edited by hand — noted in Methods")
        let saved = try XCTUnwrap(doc.analysis(for: 0))
        await model.close()
        let (again, reopened, _) = try await open(reopen: true)
        XCTAssertEqual(reopened.analysis(for: 0)?.cells, saved.cells)
        XCTAssertEqual(reopened.analysis(for: 0)?.edits, saved.edits)
        await again.close()
    }

    /// M6: live preview's recount in the same cells is an undo step ("Change Spot Detection") and the cell edits'
    /// steps before it can still be undone.
    @MainActor
    func testLiveRedetectionKeepsTheEditsUndoSteps() async throws {
        let (model, doc, _) = try await open()
        let a = model.analysis
        a.liveDelay = .milliseconds(10)
        let first = try await analyze(model, doc)
        let victim = try XCTUnwrap(first.cells.last?.id)
        let revision = doc.analysisRevision
        a.editing.run(.delete([victim]))
        try await settle(model, doc, after: revision)
        XCTAssertNil(doc.analysis(for: 0)?.cell(victim))
        let edited = try XCTUnwrap(doc.analysis(for: 0))

        a.setValue(0.6, for: .spotSize)
        try await waitUntil("the recount") {
            doc.analysis(for: 0)?.parameters.spotSizeMicrons == 0.6 && !doc.analysesRunning.contains(0)
        }
        XCTAssertEqual(doc.analysis(for: 0)?.cells, edited.cells, "counted again in the edited cells")
        XCTAssertEqual(doc.undoAction, .changeSpotDetection)
        XCTAssertEqual(UndoTitles.undo(.changeSpotDetection, l10n: L10n(code: "tr")), "Nokta Algılama Değişikliğini Geri Al")
        XCTAssertEqual(doc.undo(), .changeSpotDetection)
        XCTAssertEqual(doc.analysis(for: 0), edited)
        XCTAssertEqual(doc.undoAction, .deleteCell, "the edit's step survived the recount")
        XCTAssertEqual(doc.undo(), .deleteCell)
        XCTAssertEqual(doc.analysis(for: 0)?.cells, first.cells)

        // An explicit Analyze replacing the analysis is the step "Analyze Puncta" (owner ruling M13).
        a.livePreview = false
        a.setValue(0.5, for: .spotSize)
        let before = try XCTUnwrap(doc.analysis(for: 0))
        _ = try await analyze(model, doc)
        XCTAssertEqual(doc.undoAction, .analyzePuncta)
        XCTAssertEqual(UndoTitles.undo(.analyzePuncta, l10n: L10n(code: "tr")), "Noktacık Analizini Geri Al")
        XCTAssertEqual(doc.undo(), .analyzePuncta)
        XCTAssertEqual(doc.analysis(for: 0), before)
        await model.close()
    }

    // MARK: Ratio helper

    func testRatioHistogramMatchesTheClassifier() {
        func spot(_ r: Float, _ g: Float, _ cls: SpotClass = .yellow) -> Spot {
            Spot(x: 0, y: 0, z: 0, cell: 1, red: r, green: g, cls: cls)
        }
        let spots = [spot(50, 100), spot(150, 100), spot(300, 100), spot(100, 0, .red), spot(5, 1, .black),
                     spot(2000, 100), spot(1, 1000)]
        let h = RatioHistogram(spots)
        XCTAssertEqual(h.count, 6)
        XCTAssertEqual(h.black, 1)
        XCTAssertEqual(h.bins.reduce(0, +), 6)
        XCTAssertEqual(h.bins[RatioHistogram.bin(0.5)], 1)
        XCTAssertEqual(RatioHistogram.bin(0.5), 13)
        XCTAssertEqual(RatioHistogram.bin(.infinity), 39, "G = 0 is in the last bin")
        XCTAssertEqual(RatioHistogram.bin(20), 39)
        XCTAssertEqual(RatioHistogram.bin(0.001), 0)
        for r in [0.3, 1, 1.5, 2, 5] {
            let red = spots.filter { $0.cls != .black }
                .filter { Puncta.classify(red: $0.red, green: $0.green, redMinimum: 0, rThresh: r) == .red }.count
            XCTAssertEqual(h.counts(threshold: r).red, red, "threshold \(r)")
            XCTAssertEqual(h.counts(threshold: r).yellow, 6 - red)
        }
        XCTAssertEqual(h.counts(threshold: 1.5).red, 3, "R = G × r is yellow")
        XCTAssertEqual(h.changed(from: 2, to: 1), 1)
        XCTAssertEqual(h.changed(from: 2, to: 2), 0)
        XCTAssertEqual(RatioHistogram.threshold(atPosition: 0), 0.1)
        XCTAssertEqual(RatioHistogram.threshold(atPosition: 0.5), 1)
        XCTAssertEqual(RatioHistogram.threshold(atPosition: 1), 10)
        XCTAssertEqual(RatioHistogram.threshold(atPosition: 0.65), 2)
        XCTAssertEqual(RatioHistogram.position(2), (log10(2) + 1) / 2, accuracy: 1e-12)
        XCTAssertEqual(RatioHistogram.rounded(2.004), 2)
        XCTAssertEqual(RatioHistogram.rounded(50), 10)
        XCTAssertEqual(RatioHistogram.binCenter(0), pow(10, -0.975), accuracy: 1e-12)
        XCTAssertEqual(RatioHelperView.number(2), "2.00")
    }

    /// The first explicit run with an unconfirmed preset opens the helper once, with a preview of a cell of the run
    /// that just finished, built from the image data (not from the overlay or the view); dragging re-classifies
    /// live (one undo step), Cancel goes back without leaving a step, Confirm stores the threshold in the preset.
    @MainActor
    func testRatioHelperRecoloursLiveAndConfirmsInThePreset() async throws {
        let (model, doc, store) = try await open(confirmed: false)
        let helper = model.analysis.ratioHelper
        let first = try await analyze(model, doc)
        try await waitUntil("the helper to open") { helper.isPresented }
        XCTAssertEqual(model.inspectorTab, .analyze)
        XCTAssertTrue(helper.firstUse)
        XCTAssertEqual(helper.presetName, "Test LC3")
        XCTAssertEqual(helper.original, 2)
        XCTAssertEqual(helper.slice, first.z)
        XCTAssertEqual(helper.histogram.count, first.spots.filter { $0.cls != .black }.count)
        XCTAssertEqual(helper.histogram.counts(threshold: 2).red, first.counts().red)
        // I1: the preview shows a cell of this run with its exact outline, without calling prepare() again.
        try await waitUntil("the preview") { helper.previewState != .loading }
        XCTAssertEqual(helper.previewState, .ready)
        let preview = try XCTUnwrap(helper.preview)
        let shown = try XCTUnwrap(first.cell(preview.cell))
        XCTAssertEqual(preview.outline,
                       OverlayGeometry.path(OverlayGeometry.pixelEdgeLoops(shown.mask(width: first.width, height: first.height))))
        let most = first.cells.map { c in first.spots.filter { $0.cell == c.id && $0.cls != .black }.count }.max()
        XCTAssertEqual(first.spots.filter { $0.cell == preview.cell && $0.cls != .black }.count, most,
                       "the most punctate cell")
        XCTAssertTrue(helper.canConfirm)

        let couldUndo = doc.canUndo
        helper.setThreshold(3.004)
        XCTAssertEqual(helper.threshold, 3)
        let three = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(three.parameters.rThresh, 3)
        XCTAssertEqual(three.counts().red, helper.histogram.counts(threshold: 3).red, "the overlay recolours live")
        XCTAssertEqual(model.analysis.text(.ratio), "3.00")
        helper.setThreshold(1.2)
        XCTAssertEqual(doc.undoAction, .changeThreshold)
        helper.cancel()
        XCTAssertFalse(helper.isPresented)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 2)
        XCTAssertEqual(doc.analysis(for: 0)?.spots, first.spots)
        XCTAssertEqual(model.analysis.text(.ratio), "2.00")
        XCTAssertEqual(doc.canUndo, couldUndo, "Cancel leaves no step behind")
        XCTAssertFalse(store.preset(named: "Test LC3")?.rThreshConfirmed ?? true)

        // Offered once per preset and window: another run with the still unconfirmed preset does not open it.
        _ = try await analyze(model, doc)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(helper.isPresented)

        // Split view with the overlay hidden: the preview still comes from the image data.
        model.toggleSplit()
        model.analysis.overlay.visible = false
        model.showRatioHelper()
        XCTAssertTrue(helper.isPresented, "already on the Analyze tab: at once")
        try await waitUntil("the preview in split view") { helper.previewState != .loading }
        XCTAssertEqual(helper.previewState, .ready)

        helper.setThreshold(1.5)
        helper.reset()
        XCTAssertEqual(helper.threshold, 2)
        helper.setThreshold(1.5)
        helper.confirm()
        XCTAssertFalse(helper.isPresented)
        let preset = try XCTUnwrap(store.preset(named: "Test LC3"))
        XCTAssertTrue(preset.rThreshConfirmed)
        XCTAssertEqual(preset.puncta.rThresh, 1.5)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 1.5)
        XCTAssertFalse(model.analysis.presetIsEdited)
        helper.dismissed()
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 1.5, "closing after Confirm keeps it")
        await model.close()
    }

    /// Without an analysis the helper says there is no cell to preview and cannot confirm.
    @MainActor
    func testRatioHelperWithoutAnalysis() async throws {
        let (model, _, _) = try await open(confirmed: false)
        let helper = model.analysis.ratioHelper
        model.showRatioHelper()
        try await waitUntil("the helper") { helper.isPresented }
        XCTAssertEqual(helper.previewState, .empty)
        XCTAssertNil(helper.preview)
        XCTAssertFalse(helper.canConfirm)
        XCTAssertEqual(L10n(code: "tr")["No cell to preview"], "Önizlenecek hücre yok")
        await model.close()
    }

    // MARK: Geometry, canvas, commands

    func testHandlesAndOverlayGeometryReuse() throws {
        let rect = CGPath(rect: CGRect(x: 10, y: 10, width: 20, height: 10), transform: nil)
        let handles = CellEditGeometry.handles(rect, maximum: 24)
        XCTAssertEqual(handles.count, 4)
        XCTAssertEqual(CellEditGeometry.area(handles), 200, accuracy: 1e-9)
        let circle = CGMutablePath()
        circle.addLines(between: (0..<300).map { i in
            let a = Double(i) / 300 * 2 * .pi
            return CGPoint(x: 100 + 60 * cos(a), y: 100 + 60 * sin(a))
        })
        circle.closeSubpath()
        circle.addRect(CGRect(x: 0, y: 0, width: 2, height: 2))
        let ring = CellEditGeometry.handles(circle, maximum: 24)
        XCTAssertLessThanOrEqual(ring.count, 24)
        XCTAssertGreaterThanOrEqual(ring.count, 8)
        XCTAssertGreaterThan(ring.map(\.x).max() ?? 0, 150, "the largest loop")
        XCTAssertEqual(CellEditGeometry.loops(circle).count, 2)

        // N3: an edited analysis reuses every unchanged cell's shape.
        let zero = IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0)
        func cell(_ id: Int, _ x0: Int, _ w: Int) -> CellRecord {
            CellRecord(CellMask(id: id, width: 100, height: 40, bounds: PixelRect(minX: x0, minY: 5, maxX: x0 + w, maxY: 25),
                                localBits: [Bool](repeating: true, count: w * 20)), redStatistics: zero)
        }
        func analysis(_ cells: [CellRecord]) -> SeriesAnalysis {
            SeriesAnalysis(series: 0, seriesName: "s", z: 0, depth: 1, width: 100, height: 40, pixelSizeMicrons: 0.5,
                           presetName: "p", parameters: PunctaParameters(), segmentation: SegmentationParameters(),
                           roles: ChannelRoles(nuclei: 0, red: 2, green: 1), cellOrigin: .manual, cells: cells, spots: [],
                           dogStandardDeviation: 1, prominence: 2)
        }
        let base = analysis([cell(1, 5, 20), cell(2, 30, 20), cell(3, 60, 20)])
        let full = try XCTUnwrap(OverlayGeometry.build(base))
        XCTAssertEqual(full.builtCells, 3)
        let deleted = try XCTUnwrap(OverlayGeometry.build(analysis([cell(1, 5, 20), cell(3, 60, 20)]), reuse: full))
        XCTAssertEqual(deleted.builtCells, 0)
        XCTAssertTrue(deleted.shapes[1] === full.shapes[2])
        XCTAssertEqual(deleted.cellIndex(at: CGPoint(x: 65, y: 10)), 1, "hit-testing follows the new order")
        XCTAssertNil(deleted.cellIndex(at: CGPoint(x: 35, y: 10)))
        let changed = try XCTUnwrap(OverlayGeometry.build(analysis([cell(1, 5, 20), cell(2, 30, 25), cell(3, 60, 20)]),
                                                          reuse: deleted))
        XCTAssertEqual(changed.builtCells, 1)
        XCTAssertEqual(changed.cellIndex(at: CGPoint(x: 52, y: 10)), 1)
        XCTAssertTrue(OverlayGeometry.build(base, reuse: full) === full, "the same cells: the same geometry")
    }

    /// Split view (Track B): outside edit mode a double-click still opens the tile, also over a cell; in edit mode
    /// a double-click on a cell is the editor's and off the cells the tile's.
    @MainActor
    func testSplitViewDoubleClickStaysTheTilesOutsideEditing() async throws {
        let (model, doc, _) = try await open()
        _ = try await analyze(model, doc)
        let e = model.analysis.editing
        let cell = try XCTUnwrap(model.analysis.overlay.data?.cells.first)
        model.toggleSplit()
        XCTAssertEqual(doc.viewMode, .split)
        try await waitUntil("the overlay in split view") { model.analysis.overlay.isShown }
        XCTAssertFalse(e.canvasPointer(.down, at: cell.label, clickCount: 2, modifiers: []), "the tile opens")
        XCTAssertFalse(e.isActive)
        XCTAssertFalse(e.canvasKey(keyCode: 51, characters: "\u{7f}", modifiers: []), "⌫ only while editing")
        e.begin()
        XCTAssertTrue(e.canvasPointer(.down, at: cell.label, clickCount: 2, modifiers: []))
        _ = e.canvasPointer(.up, at: cell.label, clickCount: 2, modifiers: [])
        XCTAssertEqual(e.selection, [cell.id])
        XCTAssertFalse(e.canvasPointer(.down, at: CGPoint(x: 0.5, y: 0.5), clickCount: 2, modifiers: []))
        e.setTool(.add)
        XCTAssertFalse(e.canvasPointer(.down, at: CGPoint(x: 0.5, y: 0.5), clickCount: 2, modifiers: []))
        // Composite: a double-click on a cell starts editing it (AnalysisOverlay board).
        e.end()
        model.toggleSplit()
        XCTAssertEqual(doc.viewMode, .composite)
        XCTAssertTrue(e.canvasPointer(.down, at: cell.label, clickCount: 2, modifiers: []))
        XCTAssertTrue(e.isActive)
        await model.close()
    }

    /// Owner ruling R3: at ≥ 100 % zoom a cell's outline is its exact pixel boundary (edited cells included).
    func testOutlinesAreTheExactPixelBoundary() throws {
        let rows = ["##....#.",
                    "##...#..",
                    "######..",
                    "#....#..",
                    "#.##.#..",
                    "#....#..",
                    "######.."]
        let w = rows[0].count, h = rows.count
        let bits = rows.flatMap { $0.map { $0 == "#" } }
        let mask = CellMask(id: 1, width: 20, height: 20, bounds: PixelRect(minX: 3, minY: 2, maxX: 3 + w, maxY: 2 + h),
                            localBits: bits)
        let loops = OverlayGeometry.pixelEdgeLoops(mask)
        XCTAssertEqual(loops.count, 3, "the outer boundary (diagonal pixels joined), the hole, the island")
        XCTAssertTrue(loops.joined().allSatisfy { $0.x == $0.x.rounded() && $0.y == $0.y.rounded() },
                      "corners on pixel edges, never between pixel centres")
        let path = OverlayGeometry.path(loops)
        for y in 0..<20 {
            for x in 0..<20 {
                XCTAssertEqual(path.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), using: .evenOdd),
                               mask.contains(x: x, y: y), "pixel \(x), \(y)")
            }
        }
        let square = CellMask(id: 2, width: 20, height: 20, bounds: PixelRect(minX: 1, minY: 1, maxX: 4, maxY: 3),
                              localBits: [Bool](repeating: true, count: 6))
        XCTAssertEqual(OverlayGeometry.pixelEdgeLoops(square),
                       [[CGPoint(x: 1, y: 1), CGPoint(x: 4, y: 1), CGPoint(x: 4, y: 3), CGPoint(x: 1, y: 3)]])
        // The overlay strokes these when zoomed in; the zoomed-out levels stay simplified.
        let zero = IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0)
        let analysis = SeriesAnalysis(series: 0, seriesName: "s", z: 0, depth: 1, width: 20, height: 20,
                                      pixelSizeMicrons: 0.5, presetName: "p", parameters: PunctaParameters(),
                                      segmentation: SegmentationParameters(), roles: ChannelRoles(nuclei: 0, red: 2, green: 1),
                                      cellOrigin: .manual, cells: [CellRecord(mask, redStatistics: zero)], spots: [],
                                      dogStandardDeviation: 1, prominence: 2)
        let geometry = try XCTUnwrap(OverlayGeometry.build(analysis))
        XCTAssertEqual(geometry.outlines(scale: 1).outlines[0], path)
    }

    @MainActor
    func testCanvasHandsPressesAndKeysToTheEditor() throws {
        @MainActor
        final class Stub: CanvasEditing {
            var takes = false
            var phases: [(CanvasPointerPhase, CGPoint)] = []
            var keys: [String] = []
            func canvasPointer(_ phase: CanvasPointerPhase, at q: CGPoint, clickCount: Int,
                               modifiers: NSEvent.ModifierFlags) -> Bool {
                phases.append((phase, q))
                return takes
            }
            func canvasKey(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
                keys.append(characters ?? "")
                return characters == "v"
            }
            var canvasCursor: NSCursor? { nil }
        }
        let view = CanvasNSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        view.show(try XCTUnwrap(ctx.makeImage()), transform: ViewportTransform(scale: 1, center: CGPoint(x: 100, y: 50)))
        view.layout()
        let stub = Stub()
        view.editing = stub
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // Not taken, released in place: a click (image y down: view y 70 → image y 30).
        view.mouseDown(with: mouse(.leftMouseDown, 50, 70))
        view.mouseUp(with: mouse(.leftMouseUp, 50, 70))
        XCTAssertEqual(stub.phases.map(\.0), [.down, .click])
        XCTAssertEqual(stub.phases.first?.1, CGPoint(x: 50, y: 30))
        // Not taken and panned: no click.
        stub.phases = []
        view.mouseDown(with: mouse(.leftMouseDown, 50, 70))
        view.mouseDragged(with: mouse(.leftMouseDragged, 60, 70))
        view.mouseUp(with: mouse(.leftMouseUp, 60, 70))
        XCTAssertEqual(stub.phases.map(\.0), [.down])
        // Taken: drags and the release go to the editor.
        stub.phases = []
        stub.takes = true
        view.mouseDown(with: mouse(.leftMouseDown, 50, 70))
        view.mouseDragged(with: mouse(.leftMouseDragged, 60, 70))
        view.mouseUp(with: mouse(.leftMouseUp, 60, 70))
        XCTAssertEqual(stub.phases.map(\.0), [.down, .drag, .up])
        XCTAssertEqual(stub.phases.last?.1, CGPoint(x: 60, y: 30))
        func key(_ c: String, _ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                             characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!
        }
        view.keyDown(with: key("v", 9))
        XCTAssertEqual(stub.keys, ["v"])
    }

    @MainActor
    func testCommandsAndStrings() {
        for id in [AnalysisCommandID.deleteCell, AnalysisCommandID.mergeCells, AnalysisCommandID.splitCell] {
            XCTAssertNotNil(AppCommands.command(id), id)
            XCTAssertFalse(AppCommands.cellEditIsAvailable(id, nil))
        }
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(en["Done (editing cells)"], "Done")
        XCTAssertEqual(tr["Done (editing cells)"], "Bitti")
        XCTAssertEqual(tr["Split Cell — draw a line (L)"], "Hücreyi Böl — çizgi çizin (L)")
        XCTAssertEqual(tr.format("%lld puncta on slice %lld · %lld dim (black) spots not shown", 351, 4, 9),
                       "Kesit 4: 351 nokta · 9 sönük (siyah) nokta gösterilmiyor")
        var edits = EditSummary()
        edits.deleted = 1
        edits.outlinesEdited = 1
        XCTAssertEqual(CellEditText.editedNote(edits, l10n: en), "1 cell deleted, 1 outline edited by hand — noted in Methods")
        XCTAssertEqual(CellEditText.editedNote(edits, l10n: tr), "1 hücre silindi, 1 sınır elle düzenlendi — Yöntem’de belirtilir")
        let cell = OverlayCell(id: 6, label: .zero, bounds: .zero, areaMicrons2: 556)
        XCTAssertEqual(CellEditText.selection([cell], l10n: en), "Cell 6 selected · 556 µm²")
        XCTAssertEqual(CellEditText.selection([cell, cell], l10n: en), "2 cells selected")
        XCTAssertNil(CellEditText.selection([], l10n: en))
        XCTAssertEqual(CellEditText.message(.merged(count: 2, into: 3), l10n: en), "Merged 2 cells into Cell 3")
    }
}
