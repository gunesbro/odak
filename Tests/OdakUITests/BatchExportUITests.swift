import XCTest
import SwiftUI
import Metal
import LIFKit
import LIFMCP
import LIFRender
import OdakCore
@testable import OdakUI

/// Batch export in the UI (Task 17): Export… becomes "Export N Series…" in multi-select (⇧⌘E, toolbar, palette,
/// context menu), the batch sheet's model, ⌘E repeating the last batch, and the job center the progress control
/// follows.
final class BatchExportUITests: XCTestCase {
    private typealias S = SyntheticLIFFile.Series
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-ui17-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "odak-ui17-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
    }

    private var store: ExportSettingsStore {
        ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
    }

    @MainActor
    private func openWindow() async throws -> (WindowModel, OpenDocument) {
        let url = dir.appendingPathComponent("batch.lif")
        try SyntheticLIFFile.write([
            S(name: "rfp gfp lc3", width: 32, height: 32, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "rfp gfp lc3 1", width: 32, height: 32, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "wt a549", width: 16, height: 16, channels: 2, depth: 1, luts: ["Green", "Red"]),
            S(name: "broken", width: 16, height: 16, channels: 1, depth: 1, missingBlock: true),
        ], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        viewer.autoContrastOnOpen = false
        let recents = RecentFiles(defaults: try XCTUnwrap(UserDefaults(suiteName: "odak-ui17r-\(UUID().uuidString)")))
        let window = WindowModel(viewer: viewer, recents: recents, exportStore: store)
        await window.load(url)
        let doc = try XCTUnwrap(window.document)
        window.becameKey()
        return (window, doc)
    }

    // MARK: Export N Series…

    @MainActor
    func testExportInMultiSelectOpensTheBatchSheetEverywhere() async throws {
        let (window, _) = try await openWindow()
        let en = L10n(code: "en")
        window.startExport()
        XCTAssertTrue(window.showExportSheet, "one series: the export sheet")
        XCTAssertFalse(window.showBatchExportSheet)
        window.showExportSheet = false

        window.setSelection([0, 1, 2, 3])
        XCTAssertEqual(window.selection, [0, 1, 2], "the unreadable series is not selectable")
        window.startExport()
        XCTAssertTrue(window.showBatchExportSheet, "several: the batch sheet (shares ⇧⌘E)")
        XCTAssertFalse(window.showExportSheet)
        window.showBatchExportSheet = false

        // The palette names it as the toolbar does, and runs it.
        let palette = CommandPaletteModel(window: window, l10n: en, recents: [])
        palette.query = "export"
        let row = try XCTUnwrap(palette.rows.first { $0.id == CommandID.export })
        XCTAssertEqual(row.title, "Export 3 Series…")
        XCTAssertEqual(row.shortcut, "⇧⌘E")
        XCTAssertNotNil(palette.rows.first { $0.id == CommandID.batchExport })
        XCTAssertNil(palette.rows.first { $0.id == CommandID.exportMaxProjection }, "one series only")

        // Export Max Projections… opens it with max projections.
        window.exportMaxProjections()
        XCTAssertEqual(window.batchSheetZMode, .maxProjection)
        XCTAssertTrue(window.showBatchExportSheet)

        // Show Export Progress (⌥⌘E) is offered only once a batch exists.
        XCTAssertEqual(AppCommands.command(CommandID.showExportProgress)?.shortcut?.display, "⌥⌘E")
        let target = UICommandTarget(window: window, l10n: en)
        XCTAssertFalse(AppCommands.command(CommandID.showExportProgress)!.isAvailable(target))
        XCTAssertEqual(AppCommands.title(CommandID.batchExport, L10n(code: "tr")), "Toplu Dışa Aktar…")
    }

    /// While the ⌘K palette or an export sheet is up, no export entry point (menu, shortcut, palette, toolbar)
    /// opens a second sheet or starts an export (Task 15 M-3).
    @MainActor
    func testExportEntryPointsWaitForThePaletteAndSheets() async throws {
        let (window, doc) = try await openWindow()
        let en = L10n(code: "en")
        func tryEverything() {
            window.startExport()
            window.startExportMaxProjection()
            window.startBatchExport()
            window.exportMaxProjections()
            window.exportAgain(l10n: en)
        }
        window.showCommandPalette = true
        XCTAssertTrue(window.exportModalIsUp)
        tryEverything()
        XCTAssertFalse(window.showExportSheet)
        XCTAssertFalse(window.showBatchExportSheet)
        XCTAssertEqual(doc.projection, .none, "Export Max Projection did not switch the view either")
        window.showCommandPalette = false

        window.showExportSheet = true
        tryEverything()
        XCTAssertFalse(window.showBatchExportSheet, "no batch sheet over the export sheet")
        XCTAssertFalse(window.exporter.isExporting)
        window.showExportSheet = false

        window.showBatchExportSheet = true
        tryEverything()
        XCTAssertFalse(window.showExportSheet, "no export sheet over the batch sheet")
        window.showBatchExportSheet = false

        XCTAssertFalse(window.exportModalIsUp)
        window.startExportMaxProjection()
        XCTAssertTrue(window.showExportSheet)
        XCTAssertEqual(doc.projection, .max)
    }

    // MARK: Sheet model

    @MainActor
    func testBatchModelPreviewCountsAndBlockers() async throws {
        let (window, doc) = try await openWindow()
        try doc.setZ(1)
        let model = BatchExportModel(document: doc, selection: [0, 1, 2], store: store)
        XCTAssertEqual(model.selectedRows.map(\.name), ["rfp gfp lc3", "rfp gfp lc3 1", "wt a549"])
        XCTAssertEqual(model.readableRows.count, 3)
        XCTAssertTrue(model.allSelected)
        XCTAssertEqual(model.stackCount, 2)
        XCTAssertEqual(model.batch.zMode, .maxProjection)
        XCTAssertEqual(model.previewNames(), ["rfp gfp lc3_MIP.jpg", "rfp gfp lc3 1_MIP.jpg", "wt a549.jpg"])
        XCTAssertEqual(model.fileCount, 3)

        model.batch.zMode = .currentSlice
        XCTAssertEqual(model.previewNames(), ["rfp gfp lc3_z2.jpg", "rfp gfp lc3 1_z3.jpg", "wt a549.jpg"],
                       "the series on screen keeps its slice, the others take the middle one")
        model.batch.zMode = .everySlice
        model.batch.preferences.separateChannels = true
        XCTAssertEqual(model.fileCount, 5 * 3 + 5 * 3 + 2)

        // Raw data of a max projection is refused until a slice mode is chosen.
        model.batch.zMode = .maxProjection
        model.batch.preferences.kind = .raw
        XCTAssertEqual(model.blocker, .rawNeedsSlice)
        XCTAssertFalse(model.canStart)
        model.batch.zMode = .currentSlice
        XCTAssertNil(model.blocker)

        // Applying the current settings with every channel hidden is refused.
        model.batch.preferences.kind = .rendered
        model.batch.applyCurrent = true
        for c in 0..<3 { try doc.setChannel(c, visible: false) }
        XCTAssertEqual(model.blocker, .noVisibleChannels)
        try doc.setChannel(0, visible: true)
        XCTAssertNil(model.blocker)

        // Selection.
        model.setAll(false)
        XCTAssertFalse(model.canStart)
        model.toggle(model.allRows[2])
        XCTAssertEqual(model.selectedRows.map(\.index), [2])
        model.toggle(model.allRows[3])
        XCTAssertEqual(model.selectedRows.map(\.index), [2], "unreadable rows cannot be included")

        // Other files and folders: their readable series are added and included.
        let more = dir.appendingPathComponent("more", isDirectory: true)
        try FileManager.default.createDirectory(at: more, withIntermediateDirectories: true)
        try SyntheticLIFFile.write([S(name: "other", width: 16, height: 16, channels: 1, depth: 1)],
                                   to: more.appendingPathComponent("other.lif"))
        try Data("not a lif".utf8).write(to: more.appendingPathComponent("junk.lif"))
        await model.addFiles([more, doc.file.url])
        XCTAssertEqual(model.sources.map(\.url.lastPathComponent), ["batch.lif", "other.lif"])
        XCTAssertEqual(model.unreadableFiles, ["junk.lif"])
        XCTAssertEqual(model.selectedRows.map(\.name), ["wt a549", "other"])

        // The job: same folder → next to each file; the slice of the series on screen.
        model.batch.destination = .sameFolder
        model.setAll(true)
        let spec = model.spec(sessionSettings: window.viewer.sessionSettings())
        XCTAssertEqual(spec.destination, .nextToEachFile)
        XCTAssertEqual(spec.items.count, 4)
        XCTAssertEqual(spec.items.first?.slice, 1)
        XCTAssertNil(spec.items[1].slice)
        guard case .applyCurrent(let settings) = spec.settingsSource else { return XCTFail("\(spec.settingsSource)") }
        XCTAssertEqual(settings.map(\.visible), [true, false, false])
    }

    // MARK: Running

    @MainActor
    func testStartBatchRemembersChoicesAndExportAgainRepeatsIt() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("needs a GPU") }
        let (window, doc) = try await openWindow()
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        window.setSelection([0, 2])
        let model = BatchExportModel(document: doc, selection: window.selection, store: store)
        model.batch.destination = .folder(out.path)
        model.batch.preferences.format = .png
        let failure = await window.startBatch(model.spec(sessionSettings: window.viewer.sessionSettings()),
                                              batch: model.batch)
        XCTAssertNil(failure)
        XCTAssertTrue(window.showExportProgress, "the progress popover opens")
        let record = try XCTUnwrap(window.jobs.current)
        await record.waitUntilFinished()
        XCTAssertEqual(record.counts.done, 2)
        XCTAssertEqual(record.items.flatMap(\.written).map(\.lastPathComponent).sorted(),
                       ["rfp gfp lc3_MIP.png", "wt a549.png"])
        XCTAssertEqual(store.lastBatch?.preferences.format, .png)
        XCTAssertEqual(store.lastDestination, .folder(FolderPath.resolved(out.path)))
        XCTAssertTrue(AppCommands.command(CommandID.showExportProgress)!
            .isAvailable(UICommandTarget(window: window, l10n: L10n(code: "en"))))

        // ⌘E in multi-select repeats the last batch on the selection.
        window.showExportProgress = false
        window.exportAgain(l10n: L10n(code: "en"))
        for _ in 0..<200 where window.jobs.current === record { try await Task.sleep(for: .milliseconds(10)) }
        let again = try XCTUnwrap(window.jobs.current)
        XCTAssertFalse(again === record)
        await again.waitUntilFinished()
        XCTAssertEqual(again.items.flatMap(\.written).map(\.lastPathComponent).sorted(),
                       ["rfp gfp lc3_MIP 2.png", "wt a549 2.png"], "add number, as in the last batch")

        // Done hides the control; the job stays available to agents.
        window.jobs.dismiss(again)
        XCTAssertNil(window.jobs.current)
        XCTAssertNotNil(window.jobs.record(id: again.id))

        // A missing folder is refused before anything starts.
        model.batch.destination = .folder(dir.appendingPathComponent("gone").path)
        let refused = await window.startBatch(model.spec(sessionSettings: [:]), batch: model.batch)
        XCTAssertEqual(refused, .cannotWriteFolder)
        XCTAssertNil(window.jobs.current)
    }

    @MainActor
    func testRetryFailedRunsOnlyTheFailedItems() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("needs a GPU") }
        let (window, doc) = try await openWindow()
        let out = dir.appendingPathComponent("retry", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let spec = BatchJobSpec(items: [BatchItem(file: doc.file.url, series: 2),
                                        BatchItem(file: doc.file.url, series: 3)],
                                options: ExportOptions(), settingsSource: .perSeries, destination: .folder(out),
                                template: NamingTemplate(), conflict: .addNumber, zMode: .maxProjection)
        let record = window.viewer.startBatch(spec)
        await record.waitUntilFinished()
        XCTAssertEqual(record.counts.failed, 1)
        XCTAssertEqual(UserFacingError(batch: try XCTUnwrap(record.items[1].failure)), .missingData)
        let retry = try XCTUnwrap(window.viewer.retryFailed(record))
        XCTAssertEqual(retry.spec.items.map(\.series), [3])
        XCTAssertTrue(window.jobs.current === retry)
        await retry.waitUntilFinished()
        XCTAssertEqual(retry.counts.failed, 1)
        XCTAssertNil(window.viewer.retryFailed(BatchJobRecordProbe.finishedWithoutFailures(window.viewer, out)))
    }
}

/// A finished record with no failures (Retry Failed has nothing to do).
@MainActor
enum BatchJobRecordProbe {
    static func finishedWithoutFailures(_ viewer: ViewerState, _ folder: URL) -> BatchJobRecord {
        viewer.startBatch(BatchJobSpec(items: [], options: ExportOptions(), settingsSource: .perSeries,
                                       destination: .folder(folder), template: NamingTemplate(), conflict: .addNumber,
                                       zMode: .maxProjection))
    }
}
