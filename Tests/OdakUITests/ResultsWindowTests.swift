import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import LIFAnalysis
@testable import OdakCore
@testable import OdakUI

/// Task D3: the results window's model (grouping, summaries, sorting, collapsing, keyboard, conditions, live
/// updates, reveal), the copy and CSV export, the methods sheet's content and the registry commands.
@MainActor
final class ResultsWindowTests: XCTestCase {
    private typealias F = ResultsFixture
    private let en = L10n(code: "en")
    private let tr = L10n(code: "tr")
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-results-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Two conditions: "Control" (series 0: cells 4/2/1 and 1/0/0; series 2: one cell 3/1/0) and "Torin1"
    /// (series 1: cells 0/5/1 and 2/2/0).
    private func smallModel() -> ResultsModel {
        let model = ResultsModel(viewer: nil)
        model.setSources([
            F.source(F.analysis(series: 0, name: "rfp gfp lc3", cells: [(4, 2, 1), (1, 0, 0)]), condition: "Control"),
            F.source(F.analysis(series: 1, name: "rfp gfp lc3 1", cells: [(0, 5, 1), (2, 2, 0)]), condition: "Torin1"),
            F.source(F.analysis(series: 2, name: "rfp gfp lc3 2", cells: [(3, 1, 0)]), condition: "Control"),
        ])
        return model
    }

    /// Runs `body` on the main actor and waits for it (the run loop keeps turning meanwhile).
    private func run(_ body: @escaping @MainActor @Sendable () async -> Void) {
        let done = expectation(description: "async step")
        Task { @MainActor in
            await body()
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
    }

    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: Grouping and summaries

    func testGroupsByConditionWithSummaryRowsAndRatios() {
        let model = smallModel()
        XCTAssertEqual(model.sections.map(\.condition), ["Control", "Torin1"], "order of first appearance")
        XCTAssertEqual(model.sections[0].series.map(\.key.series), [0, 2])
        let control = model.sections[0]
        XCTAssertEqual(control.cells, 3)
        XCTAssertEqual([control.yellow, control.red, control.black], [8, 3, 1])
        XCTAssertEqual(try XCTUnwrap(control.ratio), 8.0 / 3.0, accuracy: 1e-12, "Σ yellow ÷ Σ red, not a mean of ratios")
        XCTAssertEqual(try XCTUnwrap(control.meanYellowPerCell), 8.0 / 3.0, accuracy: 1e-12)
        let s0 = control.series[0].summary
        XCTAssertEqual([s0.cells, s0.yellow, s0.red, s0.black, s0.total], [2, 5, 2, 1, 8])
        XCTAssertEqual(s0.ratio, 2.5)
        let rows = control.series[0].rows
        XCTAssertEqual(rows.map(\.cell), [1, 2])
        XCTAssertNil(rows[1].ratio, "red = 0: no ratio")
        XCTAssertEqual(rows[0].slice, 4, "1-based slice")

        let format = ResultsFormat(locale: Locale(identifier: "en"))
        XCTAssertEqual(format.ratio(rows[1].ratio), "—")
        XCTAssertEqual(format.ratio(2.5), "2.50")
        XCTAssertEqual(ResultsFormat(locale: Locale(identifier: "tr")).ratio(2.5), "2,50", "UI numbers follow the locale")
        XCTAssertEqual(format.area(7139.4), "7,139")

        // A condition without red-only puncta: ratio nil (shown "—"), never NaN.
        let zero = ResultsModel(viewer: nil)
        zero.setSources([F.source(F.analysis(series: 0, name: "a", cells: [(3, 0, 0), (0, 0, 0)]), condition: "X")])
        XCTAssertNil(zero.sections[0].ratio)
        XCTAssertNil(zero.sections[0].series[0].summary.ratio)
        // A series with no cells: a summary row and no cell rows.
        zero.setSources([F.source(F.analysis(series: 0, name: "empty", cells: []), condition: "X")])
        XCTAssertEqual(zero.lines.map(\.id), [ResultsLine.condition("X"), ResultsLine.series(ResultsSeriesKey(document: DocumentID(raw: 1), series: 0))])
        XCTAssertNil(zero.sections[0].meanYellowPerCell)

        // Lines: condition, series, its cells (zebra on every second), next series…
        XCTAssertEqual(model.lines.count, 2 + 3 + 5)
        XCTAssertEqual(model.lines.map(\.zebra), [false, false, false, true, false, false, false, false, false, true])
        XCTAssertEqual(model.cellCount, 5)
        XCTAssertEqual(model.seriesCount, 3)
    }

    func testChartCategoriesAndStatistics() {
        let model = smallModel()
        let categories = model.chartCategories
        XCTAssertEqual(categories.map(\.name), ["Control", "Torin1"])
        XCTAssertEqual(categories[0].yellow, [4, 1, 3])
        XCTAssertEqual(categories[0].red, [2, 0, 1])
        let stats = try? XCTUnwrap(categories[0].yellowStats)
        XCTAssertEqual(stats?.mean ?? 0, 8.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(stats?.sd ?? 0, (7.0 / 3.0).squareRoot(), accuracy: 1e-12, "sample SD (n − 1)")
        XCTAssertNil(ResultsModel.ChartCategory.stats([5])?.sd, "one cell: no SD")
        model.chartGrouping = .series
        XCTAssertEqual(model.chartCategories.map(\.name), ["rfp gfp lc3", "rfp gfp lc3 2", "rfp gfp lc3 1"])
        XCTAssertEqual(ResultsChart.axis(max: 26).max, 30)
        XCTAssertEqual(ResultsChart.jitter(3, 1), ResultsChart.jitter(3, 1), "deterministic jitter")
    }

    // MARK: Sorting

    func testSortingKeepsGroupsAndPutsMissingRatiosLast() {
        let model = smallModel()
        model.toggleSort(.yellow)
        XCTAssertEqual(model.sort, ResultsModel.Sort(column: .yellow, ascending: true))
        XCTAssertEqual(model.sections[0].series.first { $0.key.series == 0 }?.rows.map(\.cell), [2, 1],
                       "cells by yellow within the series")
        XCTAssertEqual(model.sections[0].series.map(\.key.series), [2, 0], "series by Σ yellow (3 < 5)")
        model.toggleSort(.yellow)
        XCTAssertEqual(model.sections[0].series[0].rows.map(\.cell), [1, 2])
        XCTAssertEqual(model.sections[0].series.map(\.key.series), [0, 2])

        model.sort = ResultsModel.Sort(column: .ratio, ascending: true)
        XCTAssertEqual(model.sections[0].series.first { $0.key.series == 0 }?.rows.map(\.cell), [1, 2], "nil last")
        model.sort = ResultsModel.Sort(column: .ratio, ascending: false)
        XCTAssertEqual(model.sections[0].series.first { $0.key.series == 0 }?.rows.map(\.cell), [1, 2],
                       "nil last in either direction")

        model.sort = ResultsModel.Sort(column: .condition, ascending: false)
        XCTAssertEqual(model.sections.map(\.condition), ["Torin1", "Control"])
        model.sort = nil
        XCTAssertEqual(model.sections.map(\.condition), ["Control", "Torin1"], "back to the analysis order")
    }

    // MARK: Collapsing, selection, keyboard

    func testCollapsingSelectionAndKeyboard() {
        let model = smallModel()
        let s0 = ResultsSeriesKey(document: DocumentID(raw: 1), series: 0)
        model.setExpanded(ResultsLine.series(s0), false)
        XCTAssertFalse(model.lines.contains { $0.id == ResultsLine.cell(s0, 1) })
        XCTAssertEqual(model.lines.count, 8)
        model.toggleExpanded(ResultsLine.series(s0))
        XCTAssertEqual(model.lines.count, 10)
        model.setExpanded(ResultsLine.condition("Torin1"), false)
        XCTAssertEqual(model.lines.last?.id, ResultsLine.condition("Torin1"))

        model.click(ResultsLine.cell(s0, 2))
        XCTAssertEqual(model.selection, [ResultsLine.cell(s0, 2)])
        XCTAssertEqual(model.moveSelection(by: 1), ResultsLine.series(ResultsSeriesKey(document: DocumentID(raw: 1), series: 2)))
        XCTAssertEqual(model.moveSelection(by: -2), ResultsLine.cell(s0, 1))
        model.collapseOrParent()
        XCTAssertEqual(model.cursor, ResultsLine.series(s0), "← on a cell goes to its series")
        model.collapseOrParent()
        XCTAssertFalse(model.isExpanded(ResultsLine.series(s0)))
        model.click(ResultsLine.condition("Control"), shift: true)
        XCTAssertEqual(model.selection, [ResultsLine.condition("Control"), ResultsLine.series(s0)])
        model.click(ResultsLine.series(s0), command: true)
        XCTAssertEqual(model.selection, [ResultsLine.condition("Control")])
        XCTAssertEqual(model.selectedSeries.map(\.item.analysis.series), [0, 2], "a condition stands for its series")

        // Selection survives a rebuild while its lines exist, and is pruned otherwise.
        model.setSources(Array(model.sources.prefix(1)))
        XCTAssertEqual(model.selection, [ResultsLine.condition("Control")])
        model.setSources([])
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertTrue(model.isEmpty)
    }

    func testSelectionRevealsThroughTheHook() {
        let model = smallModel()
        var revealed: [(ResultsSeriesKey, Int?)] = []
        model.onReveal = { revealed.append(($0, $1)) }
        let s1 = ResultsSeriesKey(document: DocumentID(raw: 1), series: 1)
        model.reveal(ResultsLine.cell(s1, 2))
        model.reveal(ResultsLine.series(s1))
        model.reveal(ResultsLine.condition("Torin1"))
        XCTAssertEqual(revealed.map(\.0), [s1, s1])
        XCTAssertEqual(revealed.map(\.1), [2, nil])
        XCTAssertEqual(ResultsLine.parse(ResultsLine.cell(s1, 7)), .cell(s1, 7))
        XCTAssertEqual(ResultsLine.parse(ResultsLine.condition("a\u{1}b")), .condition("a\u{1}b"))
        XCTAssertNil(ResultsLine.parse("x"))
    }

    /// Reveal in Viewer: the window shows the series on its analysed slice (leaving a max projection) and the
    /// revealed cell is published for the overlay.
    func testWindowRevealCellShowsTheAnalysedSlice() throws {
        let url = dir.appendingPathComponent("reveal.lif")
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "a", width: 32, height: 32, channels: 3, depth: 5),
            SyntheticLIFFile.Series(name: "b", width: 32, height: 32, channels: 3, depth: 5),
        ], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let window = WindowModel(viewer: viewer, recents: RecentFiles(defaults: UserDefaults(suiteName: "odak-res-\(UUID())")!),
                                 bridge: AppUIBridge(route: { _ in }))
        run { await window.load(url) }
        let doc = try XCTUnwrap(window.document)
        doc.setAnalysis(F.analysis(series: 1, name: "b", cells: [(1, 1, 0), (2, 0, 0)], z: 3, depth: 5, width: 32,
                                   height: 32), series: 1)
        doc.setProjection(.max)
        window.revealCell(document: doc.id, series: 1, cell: 2)
        XCTAssertEqual(doc.selectedSeries, 1)
        XCTAssertEqual(doc.z, 3)
        XCTAssertEqual(doc.projection, .none)
        XCTAssertEqual(window.selection, [1])
        XCTAssertEqual(ResultsCenter.shared.revealedCell, RevealedCell(document: doc.id, series: 1, cell: 2, z: 3))
        window.revealCell(document: DocumentID(raw: -5), series: 0, cell: nil)
        XCTAssertEqual(doc.selectedSeries, 1, "another document's reveal is ignored")
        run { await window.close() }
    }

    // MARK: Live updates and conditions

    func testFollowsTheDocumentsAnalysesAndConditionLabels() throws {
        let url = dir.appendingPathComponent("live.lif")
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "rfp gfp lc3", width: 32, height: 32, channels: 3, depth: 1),
            SyntheticLIFFile.Series(name: "rfp gfp lc3 2", width: 32, height: 32, channels: 3, depth: 1),
            SyntheticLIFFile.Series(name: "torin", width: 32, height: 32, channels: 3, depth: 1),
        ], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let model = ResultsModel(viewer: viewer)
        XCTAssertTrue(model.isEmpty)
        let opened = Box<OpenDocument>()
        run { opened.value = try? await viewer.open(url: url) }
        let doc = try XCTUnwrap(opened.value)
        doc.sidecarEnabled = false
        func analysis(_ s: Int, _ cells: [ResultsFixture.Counts]) -> SeriesAnalysis {
            F.analysis(series: s, name: doc.file.series[s].name, cells: cells, z: 0, depth: 1, width: 32, height: 32)
        }
        doc.setAnalysis(analysis(0, [(1, 1, 0)]), series: 0)
        doc.setAnalysis(analysis(1, [(2, 1, 0)]), series: 1)
        spin(2) { model.cellCount == 2 }
        XCTAssertEqual(model.sections.map(\.condition), ["rfp gfp lc3"], "replicates share the default label")
        XCTAssertEqual(model.sections[0].series.count, 2)

        let revision = model.revision
        doc.zoom = 3   // display changes never rebuild the results
        spin(0.2)
        XCTAssertEqual(model.revision, revision)

        doc.setAnalysis(analysis(2, [(0, 4, 0), (1, 1, 1)]), series: 2)
        spin(2) { model.cellCount == 4 }
        XCTAssertEqual(model.sections.map(\.condition), ["rfp gfp lc3", "torin"])
        XCTAssertEqual(model.conditionSuggestions, ["rfp gfp lc3", "torin"])

        let key = ResultsSeriesKey(document: doc.id, series: 2)
        model.setCondition("  Torin1 ", for: key)
        XCTAssertEqual(doc.conditionLabel(for: 2), "Torin1", "saved on the document (sidecar)")
        spin(2) { model.sections.last?.condition == "Torin1" }
        XCTAssertEqual(model.sections.map(\.condition), ["rfp gfp lc3", "Torin1"])
        model.setCondition("rfp gfp lc3", for: key)
        spin(2) { model.sections.count == 1 }
        XCTAssertEqual(model.sections[0].series.count, 3, "moved into the existing group")
        model.setCondition("", for: key)
        spin(2) { model.sections.count == 2 }
        XCTAssertEqual(model.sections.last?.condition, "torin", "blank: back to the default label")

        doc.removeAnalysis(series: 0)
        spin(2) { model.cellCount == 3 }
        XCTAssertEqual(model.sources.map(\.item.analysis.series), [1, 2])
        run { await viewer.close(doc.id) }
        spin(2) { model.isEmpty }
        XCTAssertTrue(model.isEmpty)
    }

    func testConditionEditingWithoutAViewer() {
        let model = smallModel()
        let key = ResultsSeriesKey(document: DocumentID(raw: 1), series: 2)
        model.setCondition("Torin1", for: key)
        XCTAssertEqual(model.sections.map { $0.series.map(\.key.series) }, [[0], [1, 2]])
        XCTAssertEqual(model.conditionSuggestions, ["Control", "Torin1"])
        model.setCondition(" ", for: key)
        XCTAssertEqual(model.sections.last?.condition, "rfp gfp lc3", "blank: the series name without its copy index")
    }

    // MARK: Copy

    func testTabSeparatedCopyGolden() {
        let model = smallModel()
        let expected = """
        Image\tSeries\tSlice\tCell\tArea µm²\tYellow\tRed-only\tBlack\tTotal\tYellow/Red\tCondition
        exp.lif\trfp gfp lc3\t4\t1\t80\t4\t2\t1\t7\t2\tControl
        exp.lif\trfp gfp lc3\t4\t2\t99\t1\t0\t0\t1\t\tControl
        exp.lif\trfp gfp lc3 2\t4\t1\t80\t3\t1\t0\t4\t3\tControl
        exp.lif\trfp gfp lc3 1\t4\t1\t80\t0\t5\t1\t6\t0\tTorin1
        exp.lif\trfp gfp lc3 1\t4\t2\t99\t2\t2\t0\t4\t1\tTorin1

        """
        XCTAssertEqual(model.tsv(l10n: en), expected)
        XCTAssertTrue(model.tsv(l10n: tr).hasPrefix("Görüntü\tSeri\tKesit\tHücre\tAlan µm²\tSarı\tYalnız kırmızı"))
        // Collapsed groups are copied too (the copy is the table's data, not what is scrolled into view).
        model.setExpanded(ResultsLine.condition("Torin1"), false)
        XCTAssertEqual(model.tsv(l10n: en), expected)
        // Selected rows only; a series line copies its cells; no header for Copy Row.
        let s1 = ResultsSeriesKey(document: DocumentID(raw: 1), series: 1)
        model.click(ResultsLine.cell(ResultsSeriesKey(document: DocumentID(raw: 1), series: 0), 2))
        XCTAssertEqual(model.tsv(l10n: en, onlySelected: true, header: false),
                       "exp.lif\trfp gfp lc3\t4\t2\t99\t1\t0\t0\t1\t\tControl\n")
        model.click(ResultsLine.series(s1))
        XCTAssertEqual(model.tsv(l10n: en, onlySelected: true).split(separator: "\n").count, 3)
        // Sorted as shown; tabs in names become spaces.
        model.sort = ResultsModel.Sort(column: .total, ascending: false)
        XCTAssertTrue(model.tsv(l10n: en).split(separator: "\n")[1].hasPrefix("exp.lif\trfp gfp lc3\t4\t1\t80\t4"))
        XCTAssertEqual(ResultsModel.tsvField("a\tb\nc"), "a b c")
    }

    // MARK: CSV export

    func testCSVExportWritesTheTableAsShownAtomically() throws {
        let model = smallModel()
        model.sort = ResultsModel.Sort(column: .yellow, ascending: false)
        let content = model.exportContent
        XCTAssertEqual(content.rows.map { "\($0.series):\($0.cell)" }, ["0:1", "0:2", "2:1", "1:2", "1:1"])
        let url = dir.appendingPathComponent("exp results.csv")
        try Data("old".utf8).write(to: url)
        let spots = ResultsCSVExport.spotsURL(for: url)
        XCTAssertEqual(spots.lastPathComponent, "exp results_spots.csv")
        let written = try ResultsCSVExport.write(items: content.items, rows: content.rows, to: url, spotsURL: spots,
                                                 exported: F.date)
        XCTAssertEqual(written, [url, spots])
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.first, "# Odak: 1.1.0")
        XCTAssertTrue(lines.contains("# exported: 2026-11-30T00:53:20Z"), lines.joined(separator: "\n"))
        let columnRow = try XCTUnwrap(lines.firstIndex { !$0.hasPrefix("#") })
        XCTAssertEqual(lines[columnRow], AnalysisCSV.cellColumns.joined(separator: ","))
        XCTAssertEqual(Array(lines[(columnRow + 1)...]), [
            "exp.lif,1,0,0,80,1,2,4,0.1,2,2,1,110,rfp gfp lc3,0,4,Control,80,7,2",
            "exp.lif,2,16,0,99,0,0,1,0.1,2,2,1,110,rfp gfp lc3,0,4,Control,99,1,",
            "exp.lif,1,0,0,80,0,1,3,0.1,2,2,1,110,rfp gfp lc3 2,2,4,Control,80,4,3",
            "exp.lif,2,16,0,99,0,2,2,0.1,2,2,1,110,rfp gfp lc3 1,1,4,Torin1,99,4,1",
            "exp.lif,1,0,0,80,1,5,0,0.1,2,2,1,110,rfp gfp lc3 1,1,4,Torin1,80,6,0",
            "",
        ])
        XCTAssertEqual(text, AnalysisCSV.cells(content.rows, header: AnalysisCSV.header(for: content.items, exported: F.date)))
        let spotText = try String(contentsOf: spots, encoding: .utf8)
        XCTAssertEqual(spotText.split(separator: "\n").filter { !$0.hasPrefix("#") }.count, 1 + 22,
                       "header row and one row per spot")
        // Nothing but the two files (no temporary files left behind).
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(),
                       ["exp results.csv", "exp results_spots.csv"])

        // Without the per-spot option: one file.
        let single = dir.appendingPathComponent("single.csv")
        XCTAssertEqual(try ResultsCSVExport.write(items: content.items, rows: content.rows, to: single, spotsURL: nil),
                       [single])
        // A failed write leaves what was there.
        let blocked = dir.appendingPathComponent("blocked.csv")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ResultsCSVExport.write(items: content.items, rows: content.rows, to: blocked,
                                                        spotsURL: nil))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    func testCSVExportNamesAndFolder() throws {
        XCTAssertEqual(ResultsCSVExport.defaultName(fileURL: URL(fileURLWithPath: "/x/20261201_a.lif"), l10n: en),
                       "20261201_a results.csv")
        XCTAssertEqual(ResultsCSVExport.defaultName(fileURL: nil, l10n: en), "Odak results.csv")
        XCTAssertEqual(ResultsCSVExport.defaultName(fileURL: nil, l10n: tr), "Odak sonuçları.csv")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "odak-res-\(UUID())"))
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir)
        let lif = URL(fileURLWithPath: "/data/exp.lif")
        store.lastDestination = .sameFolder
        XCTAssertEqual(ResultsCSVExport.initialFolder(store: store, lifURL: lif).path, "/data")
        defaults.set(dir.path, forKey: ResultsCSVExport.folderKey)
        XCTAssertEqual(ResultsCSVExport.initialFolder(store: store, lifURL: lif).standardizedFileURL.path,
                       dir.standardizedFileURL.path, "the last CSV folder while it exists")
        defaults.set("/nonexistent/folder", forKey: ResultsCSVExport.folderKey)
        XCTAssertEqual(ResultsCSVExport.initialFolder(store: store, lifURL: lif).path, "/data")
        let model = smallModel()
        XCTAssertEqual(model.singleFileURL?.lastPathComponent, "exp.lif")
    }

    // MARK: Methods

    func testMethodsContentForUneditedAndEditedAnalyses() {
        let plain = F.analysis(series: 0, name: "a", cells: [(1, 1, 0)], pixelSize: 0.142)
        let model = MethodsModel(subjects: [MethodsSubject(file: "exp.lif", analysis: plain, zStepMicrons: 1)])
        XCTAssertEqual(model.choices.count, 1)
        XCTAssertFalse(model.presetsDiffer)
        XCTAssertTrue(model.paragraph().contains("No cell outlines were changed by hand."))
        XCTAssertEqual(MethodsWording.editLine(plain, en), "No cell outlines were changed by hand")
        XCTAssertEqual(model.fullText(), MethodsText.fullText(for: plain), "English text is the core's")
        let steps = MethodsWording.steps(plain, en)
        XCTAssertEqual(steps[1], "Difference of Gaussians on median-filtered mRFP: σ₁ 0.10 µm, σ₂ 0.50 µm (5 × spot size)")
        XCTAssertEqual(steps[5], "Each maximum: R < red minimum → black; R > G × 2.00 → red-only; else yellow")
        XCTAssertTrue(MethodsWording.steps(plain, tr)[1].hasPrefix("Medyan süzülmüş mRFP üzerinde Gauss farkı"))
        let rows = MethodsWording.parameterRows(plain, zStepMicrons: 1, en)
        XCTAssertEqual(rows.map(\.key), ["spotSize", "peakNstd", "redMinimumSD", "rThresh", "medianRadius",
                                         "DoGmultiplier", "lambda", "pixelSize", "slice", "channels", "preset"])
        XCTAssertEqual(rows.map(\.value), ["0.10 µm", "2.0 SD", "1.0 SD", "2.00", "1 px · fixed", "5 · fixed", "0.05",
                                           "0.142 µm", "4 of 8 · z 3.00 µm", "Nuclei Ch1 · mRFP Ch3 · GFP Ch2",
                                           AnalysisPreset.defaultName])
        XCTAssertEqual(MethodsWording.parameterRows(plain, zStepMicrons: 1, tr)[9].value, "Çekirdek Kn1 · mRFP Kn3 · GFP Kn2")

        // Two series with the same parameters, edited by hand: one description, the edits of both disclosed.
        var e1 = EditSummary(), e2 = EditSummary()
        e1.deleted = 1
        e2.deleted = 2
        e2.outlinesEdited = 1
        let a1 = F.analysis(series: 0, name: "a", cells: [(1, 1, 0)], edits: e1)
        let a2 = F.analysis(series: 1, name: "b", cells: [(1, 1, 0)], edits: e2)
        let edited = MethodsModel(subjects: [MethodsSubject(file: "x.lif", analysis: a1),
                                             MethodsSubject(file: "x.lif", analysis: a2)])
        XCTAssertEqual(edited.choices.count, 1)
        XCTAssertTrue(edited.paragraph().contains("By hand, 3 cells were removed and 1 outline was redrawn."),
                      edited.paragraph())
        XCTAssertEqual(MethodsWording.editLine(edited.analysis, en), "Changed by hand: 3 cells removed, 1 outline redrawn")
        XCTAssertEqual(MethodsWording.editLine(edited.analysis, tr), "Elle değiştirildi: 3 hücre silindi, 1 sınır yeniden çizildi")
        let turkish = edited.paragraph(.tr)
        for needle in ["Odak 1.1.0 ile", "auto-QC counter", "8 kesitin 4.’si", "σ₁ = 0.10 µm", "mRFP > 2.0 × GFP",
                       "Otsu, 1979", "λ = 0.05", "Elle 3 hücre çıkarıldı ve 1 sınır yeniden çizildi."] {
            XCTAssertTrue(turkish.contains(needle), "missing “\(needle)” in: \(turkish)")
        }
        XCTAssertTrue(edited.fullText(.tr).contains("\n\nKaynaklar\nSingh F."))
    }

    func testMethodsForSeriesWithDifferentParametersAndPresets() {
        let a = F.analysis(series: 0, name: "a", cells: [(1, 1, 0)])
        var p = PunctaParameters()
        p.rThresh = 2.5
        let b = F.analysis(series: 1, name: "b", cells: [(1, 1, 0)], preset: "Confocal 63x", parameters: p)
        let c = F.analysis(series: 2, name: "c", cells: [(1, 1, 0)])
        let model = MethodsModel(subjects: [a, b, c].map { MethodsSubject(file: "x.lif", analysis: $0) })
        XCTAssertEqual(model.choices.count, 2, "a picker: two parameter sets")
        XCTAssertEqual(model.choices.map(\.subjects.count), [2, 1])
        XCTAssertTrue(model.presetsDiffer)
        XCTAssertEqual(model.presetNames, [AnalysisPreset.defaultName, "Confocal 63x"])
        XCTAssertTrue(model.paragraph().contains("mRFP > 2.0 × GFP"))
        model.choiceIndex = 1
        XCTAssertTrue(model.paragraph().contains("mRFP > 2.5 × GFP"))
        XCTAssertEqual(model.analysis.presetName, "Confocal 63x")
        // Same preset name, other values: still two entries, no preset note.
        let same = MethodsModel(subjects: [a, F.analysis(series: 1, name: "b", cells: [], parameters: p)]
            .map { MethodsSubject(file: "x.lif", analysis: $0) })
        XCTAssertEqual(same.choices.count, 2)
        XCTAssertFalse(same.presetsDiffer)
        // Manual cells.
        var manualEdits = EditSummary()
        manualEdits.addedByClick = 2
        manualEdits.addedByDrawing = 1
        let manual = F.analysis(series: 0, name: "m", cells: [(1, 1, 0)], edits: manualEdits, origin: .manual)
        XCTAssertEqual(MethodsWording.cellLines(manual, en).count, 3)
        XCTAssertTrue(MethodsWording.turkishParagraph(for: manual).contains("Hücreler elle işaretlendi: 2 hücre"))
        XCTAssertEqual(MethodsWording.editLine(manual, en), "No cell outlines were changed by hand",
                       "cells added in manual mode are the cells, not corrections")
    }

    func testCopyMethodsTextUsesTheSelection() {
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        XCTAssertFalse(center.copyMethodsText(window: nil), "nothing analysed")
        center.model.setSources(F.boardSources())
        let key = ResultsSeriesKey(document: DocumentID(raw: 1), series: 0)
        center.model.click(ResultsLine.series(key))
        XCTAssertTrue(center.copyMethodsText(window: nil))
        let copied = NSPasteboard.general.string(forType: .string)
        XCTAssertEqual(copied, MethodsText.fullText(for: center.model.sources[0].item.analysis))
        XCTAssertTrue(copied?.contains("By hand, 1 cell was removed and 1 outline was redrawn.") ?? false)
        center.showMethodsSheet()
        XCTAssertEqual(center.methods?.subjects.count, 1)
        center.model.selection = []
        center.showMethodsSheet()
        XCTAssertEqual(center.methods?.subjects.count, 6, "no selection: every series in scope")
        XCTAssertEqual(center.methods?.choices.count, 1)
    }

    // MARK: Commands

    func testResultsCommandsAreRegisteredWithMenusAndPalette() {
        let registry = AppCommands.registry
        for id in [AnalysisCommandID.showResults, AnalysisCommandID.copyMethods, AnalysisCommandID.exportCSV] {
            let command = registry.command(id)
            XCTAssertNotNil(command, id)
            XCTAssertEqual(command?.exposure, [.palette, .menu])
        }
        XCTAssertEqual(AppCommands.shortcut(AnalysisCommandID.showResults), KeyboardShortcut("r", modifiers: [.command, .option]))
        XCTAssertEqual(AppCommands.title(AnalysisCommandID.showResults, tr), "Sonuçları Göster")
        XCTAssertEqual(AppCommands.help(AnalysisCommandID.showResults, en), "Show Results (⌥⌘R)")
        XCTAssertFalse(ResultsCommands.ids.contains(AnalysisCommandID.analyze), "D1 binds the Analyze command")

        var opened = 0
        let center = ResultsCenter.shared
        center.openOverride = { opened += 1 }
        defer { center.openOverride = nil }
        ResultsCommands.run(AnalysisCommandID.showResults, window: nil, l10n: en)
        XCTAssertEqual(opened, 1)
        let target = UICommandTarget(window: nil, l10n: en)
        XCTAssertTrue(registry.command(AnalysisCommandID.showResults)?.isAvailable(target) ?? false)
        ResultsCommands.perform(AnalysisCommandID.showResults, target)
        XCTAssertEqual(opened, 2)
    }

    // MARK: Main actor

    /// 5,000 cell rows: building, sorting, collapsing and arrow-key moves keep the main thread responsive while
    /// the window is on screen (the table is lazy: only rows in view are built).
    func testMainActorStaysResponsiveWith5000Rows() throws {
        _ = NSApplication.shared
        var sources: [ResultsSource] = []
        for s in 0..<10 {
            let a = F.analysis(series: s, name: "series \(s)", cells: F.counts(500, yellow: 10, red: 10, seed: s),
                               width: 1024, height: 1024)
            sources.append(F.source(a, condition: ["Control", "Bafilomycin", "Torin1"][s % 3]))
        }
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        let model = center.model
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 820), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ResultsWindow(center: center).localized(en))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        // Warm-up on a small table: AppKit's and SwiftUI's one-time costs (first selection, first sort, first
        // chart) are not what this test measures.
        model.setSources(Array(sources.prefix(1)))
        spin(0.3)
        model.moveSelection(by: 1)
        model.toggleSort(.cell)
        spin(0.3)
        model.sort = nil
        model.selection = []
        spin(0.2)

        let beat = Beat()
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in beat.tick() }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }

        var worst: [String: TimeInterval] = [:]
        var stalls: [String: TimeInterval] = [:]
        func step(_ name: String, _ action: () -> Void) {
            let start = ProcessInfo.processInfo.systemUptime
            action()
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            worst[name] = max(worst[name] ?? 0, ProcessInfo.processInfo.systemUptime - start)
            let before = beat.gaps.count
            spin(0.05)   // the window catches up (table, chart) on the following turns
            stalls[name] = max(stalls[name] ?? 0, beat.gaps.dropFirst(before).max() ?? 0)
        }
        step("load") { model.setSources(sources) }
        XCTAssertEqual(model.cellCount, 5000)
        for column in [ResultsModel.Column.yellow, .image, .ratio, .area] {
            step("sort") { model.toggleSort(column) }
        }
        step("collapse") { model.collapsedSeries = Set(model.sections.flatMap { $0.series.map { ResultsLine.series($0.key) } }) }
        step("expand") { model.collapsedSeries = [] }
        for _ in 0..<50 { step("arrow") { model.moveSelection(by: 1) } }
        step("copy") { _ = model.tsv(l10n: en) }
        spin(0.2)
        let gaps = beat.gaps
        let maxGap = gaps.max() ?? 0
        print("RESULTS-HEARTBEAT 5000 rows: worst step \(worst.mapValues { Int($0 * 1000) }) ms, "
              + "longest gap after it \(stalls.mapValues { Int($0 * 1000) }) ms, max gap \(Int(maxGap * 1000)) ms")
        // Every step is a short main-thread job (the table is lazy). On the CI runners one stall of up to ~1 s was
        // seen once per run after the first selection that follows expanding all 5,000 rows (AppKit work outside
        // this code); the gap bound allows for it, a non-lazy table takes many seconds here.
        XCTAssertLessThan(worst["sort"] ?? 1, 0.5)
        XCTAssertLessThan(worst["arrow"] ?? 1, 0.1)
        XCTAssertLessThan(worst["load"] ?? 1, 0.5)
        XCTAssertLessThan(maxGap, 2.0)
        XCTAssertLessThanOrEqual(gaps.filter { $0 > 0.25 }.count, 8, "no stall per row or per arrow key (59 steps)")
        XCTAssertGreaterThan(gaps.count, 20, "the heartbeat ran")
    }
}

/// The heartbeat's ticks (main run loop timer; main thread only).
private final class Beat: @unchecked Sendable {
    private(set) var gaps: [TimeInterval] = []
    private var last = ProcessInfo.processInfo.systemUptime

    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        gaps.append(now - last)
        last = now
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T?
}
