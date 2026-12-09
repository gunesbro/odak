import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import LIFAnalysis
@testable import OdakCore
@testable import OdakUI

/// Task D3: the results window's model (grouping, summaries, sorting, conditions, live updates, reveal), the copy
/// and CSV export, the methods text and the registry commands. The AppKit table is in `ResultsOutlineTests`.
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
    static func smallModel() -> ResultsModel {
        let model = ResultsModel(viewer: nil)
        model.setSources([
            F.source(F.analysis(series: 0, name: "rfp gfp lc3", cells: [(4, 2, 1), (1, 0, 0)]), condition: "Control"),
            F.source(F.analysis(series: 1, name: "rfp gfp lc3 1", cells: [(0, 5, 1), (2, 2, 0)]), condition: "Torin1"),
            F.source(F.analysis(series: 2, name: "rfp gfp lc3 2", cells: [(3, 1, 0)]), condition: "Control"),
        ])
        return model
    }

    private func smallModel() -> ResultsModel { Self.smallModel() }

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

    private func key(_ series: Int, document: Int = 1) -> ResultsSeriesKey {
        ResultsSeriesKey(document: DocumentID(raw: document), series: series)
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
        XCTAssertEqual(control.parameterSets, 1)
        let s0 = control.series[0]
        XCTAssertEqual([s0.cells, s0.yellow, s0.red, s0.black, s0.total], [2, 5, 2, 1, 8])
        XCTAssertEqual(s0.ratio, 2.5)
        XCTAssertEqual(s0.areaMicrons2, 80 + 99)
        XCTAssertEqual(s0.slice, 4, "1-based slice")
        let rows = s0.rows
        XCTAssertEqual(rows.map(\.cell), [1, 2])
        XCTAssertNil(rows[1].ratio, "red = 0: no ratio")

        let format = ResultsFormat(locale: Locale(identifier: "en"))
        XCTAssertEqual(format.ratio(rows[1].ratio), "—")
        XCTAssertEqual(format.ratio(2.5), "2.50")
        XCTAssertEqual(ResultsFormat(locale: Locale(identifier: "tr")).ratio(2.5), "2,50", "UI numbers follow the locale")
        XCTAssertEqual(format.area(7139.4), "7,139")

        // A condition without red-only puncta: ratio nil (shown "—"), never NaN.
        let zero = ResultsModel(viewer: nil)
        zero.setSources([F.source(F.analysis(series: 0, name: "a", cells: [(3, 0, 0), (0, 0, 0)]), condition: "X")])
        XCTAssertNil(zero.sections[0].ratio)
        XCTAssertNil(zero.sections[0].series[0].ratio)
        // A series with no cells: a summary row and no cell rows.
        zero.setSources([F.source(F.analysis(series: 0, name: "empty", cells: []), condition: "X")])
        XCTAssertEqual(zero.sections[0].series[0].rows.count, 0)
        XCTAssertNil(zero.sections[0].meanYellowPerCell)
        XCTAssertEqual(model.cellCount, 5)
        XCTAssertEqual(model.seriesCount, 3)
        XCTAssertFalse(model.parametersVary)
    }

    /// Series counted with other parameters under one label are flagged (I9).
    func testConditionsMixingParametersAreFlagged() {
        var p = PunctaParameters()
        p.peakNstd = 3
        let model = ResultsModel(viewer: nil)
        model.setSources([
            F.source(F.analysis(series: 0, name: "a", cells: [(1, 1, 0)]), condition: "Control"),
            F.source(F.analysis(series: 1, name: "b", cells: [(1, 1, 0)], parameters: p), condition: "Control"),
            F.source(F.analysis(series: 2, name: "c", cells: [(1, 1, 0)]), condition: "Torin1"),
        ])
        XCTAssertEqual(model.sections.map(\.parameterSets), [2, 1])
        XCTAssertTrue(model.parametersVary, "peakNstd differs although rThresh does not")
    }

    func testChartCategoriesAndStatistics() {
        let model = smallModel()
        let categories = model.chartCategories
        XCTAssertEqual(categories.map(\.name), ["Control", "Torin1"])
        XCTAssertEqual(categories[0].yellow, [4, 1, 3])
        XCTAssertEqual(categories[0].red, [2, 0, 1])
        let stats = categories[0].yellowStats
        XCTAssertEqual(stats?.mean ?? 0, 8.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(stats?.sd ?? 0, (7.0 / 3.0).squareRoot(), accuracy: 1e-12, "sample SD (n − 1)")
        XCTAssertNil(ResultsModel.ChartCategory.stats([5])?.sd, "one cell: no SD")
        model.chartGrouping = .series
        XCTAssertEqual(model.chartCategories.map(\.name), ["rfp gfp lc3", "rfp gfp lc3 2", "rfp gfp lc3 1"])
        XCTAssertEqual(ResultsChartView.axis(max: 26).max, 30)
        XCTAssertEqual(ResultsChartView.jitter(3, 1), ResultsChartView.jitter(3, 1), "deterministic jitter")

        let chart = ResultsChartView()
        chart.categories = categories
        XCTAssertTrue(chart.accessibilityLabel()?.contains("Dot plot") ?? false)
        chart.style = .bars
        chart.grouping = .series
        XCTAssertEqual(chart.accessibilityLabel(), en["Bar chart of mean yellow and red-only puncta per cell, by series"])
        XCTAssertTrue((chart.accessibilityValue() as? String)?.hasPrefix("Control: 3 cells, yellow 2.7 ± 1.5") ?? false)
        XCTAssertEqual(chart.accessibilityChartDescriptor?.series.count, 2)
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

    // MARK: Selection and reveal

    func testSelectionRevealsThroughTheHookAndSurvivesOnlyUnchangedAnalyses() {
        let model = smallModel()
        var revealed: [(ResultsSeriesKey, Int?)] = []
        model.onReveal = { revealed.append(($0, $1)) }
        let s1 = key(1)
        model.reveal(ResultsLine.cell(s1, 2))
        model.reveal(ResultsLine.series(s1))
        model.reveal(ResultsLine.condition("Torin1"))
        XCTAssertEqual(revealed.map(\.0), [s1, s1])
        XCTAssertEqual(revealed.map(\.1), [2, nil])
        XCTAssertEqual(ResultsLine.parse(ResultsLine.cell(s1, 7)), .cell(s1, 7))
        XCTAssertEqual(ResultsLine.parse(ResultsLine.condition("a\u{1}b")), .condition("a\u{1}b"))
        XCTAssertNil(ResultsLine.parse("x"))

        // A condition line stands for all its series.
        model.selection = [ResultsLine.condition("Control")]
        XCTAssertEqual(model.selectedSeries.map(\.item.analysis.series), [0, 2])

        // Cell selections survive a rebuild with the same analyses, not a re-run (cell 2 may be another cell).
        model.selection = [ResultsLine.cell(key(0), 2), ResultsLine.cell(s1, 1)]
        let unchanged = model.sources
        model.setSources(unchanged)
        XCTAssertEqual(model.selection, [ResultsLine.cell(key(0), 2), ResultsLine.cell(s1, 1)])
        var rerun = unchanged
        rerun[0].item.analysis = F.analysis(series: 0, name: "rfp gfp lc3", cells: [(9, 9, 9), (8, 8, 8)])
        model.setSources(rerun)
        XCTAssertEqual(model.selection, [ResultsLine.cell(s1, 1)], "series 0 was re-analysed")
        model.setSources([])
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertTrue(model.isEmpty)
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
        let center = ResultsCenter(viewer: viewer)
        let model = center.model
        XCTAssertTrue(model.isEmpty)
        let opened = Box<OpenDocument>()
        run { opened.value = try? await viewer.open(url: url) }
        let doc = try XCTUnwrap(opened.value)
        doc.sidecarEnabled = false
        func analysis(_ s: Int, _ cells: [ResultsFixture.Counts]) -> SeriesAnalysis {
            F.analysis(series: s, name: doc.file.series[s].name, cells: cells, z: 0, depth: 1, width: 32, height: 32)
        }
        spin(0.2)
        doc.setAnalysis(analysis(0, [(1, 1, 0)]), series: 0)
        doc.setAnalysis(analysis(1, [(2, 1, 0)]), series: 1)
        spin(2) { model.cellCount == 2 }
        XCTAssertEqual(model.sections.map(\.condition), ["rfp gfp lc3"], "replicates share the default label")
        XCTAssertEqual(model.sections[0].series.count, 2)
        spin(0.1)
        XCTAssertFalse(center.status.isEmpty, "the toolbar's status follows")
        XCTAssertEqual(center.status.cellCount, 2)

        let revision = model.revision
        doc.zoom = 3   // display changes never rebuild the results
        doc.pan = CGPoint(x: 4, y: 4)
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
        model.setCondition("RFP GFP LC3 ", for: key)
        spin(2) { model.sections.count == 1 }
        XCTAssertEqual(model.sections[0].series.count, 3, "a label differing only in case joins the existing group")
        XCTAssertEqual(doc.conditionLabel(for: 2), "rfp gfp lc3")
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
        let key = self.key(2)
        model.setCondition("Torin1", for: key)
        XCTAssertEqual(model.sections.map { $0.series.map(\.key.series) }, [[0], [1, 2]])
        XCTAssertEqual(model.conditionSuggestions, ["Control", "Torin1"])
        model.setCondition("control", for: key)
        XCTAssertEqual(model.condition(of: key), "Control", "case-insensitive match to the label in use")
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
        // Selected rows only; a series line copies its cells; no header for Copy Row.
        model.selection = [ResultsLine.cell(key(0), 2)]
        XCTAssertEqual(model.tsv(l10n: en, onlySelected: true, header: false),
                       "exp.lif\trfp gfp lc3\t4\t2\t99\t1\t0\t0\t1\t\tControl\n")
        model.selection = [ResultsLine.series(key(1))]
        XCTAssertEqual(model.tsv(l10n: en, onlySelected: true).split(separator: "\n").count, 3)
        // Sorted as shown.
        model.sort = ResultsModel.Sort(column: .total, ascending: false)
        XCTAssertTrue(model.tsv(l10n: en).split(separator: "\n")[1].hasPrefix("exp.lif\trfp gfp lc3\t4\t1\t80\t4"))

        // Turkish spreadsheets: "," decimals, no grouping (I3); formulas defused (M16).
        let decimals = ResultsModel(viewer: nil)
        var a = F.analysis(series: 0, name: "=HYPERLINK(\"x\")", cells: [(3, 2, 0), (1, 4, 0)], pixelSize: 0.142)
        a.seriesName = "=HYPERLINK(\"x\")"
        decimals.setSources([F.source(a, condition: "+Control\tA")])
        let lines = decimals.tsv(l10n: tr).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[1], "exp.lif\t'=HYPERLINK(\"x\")\t4\t1\t1,61312\t3\t2\t0\t5\t1,5\t'+Control A")
        XCTAssertEqual(lines[2], "exp.lif\t'=HYPERLINK(\"x\")\t4\t2\t1,996236\t1\t4\t0\t5\t0,25\t'+Control A")
        let english = decimals.tsv(l10n: en).split(separator: "\n").map(String.init)
        XCTAssertEqual(english[2], "exp.lif\t'=HYPERLINK(\"x\")\t4\t2\t1.996236\t1\t4\t0\t5\t0.25\t'+Control A")
    }

    // MARK: CSV export

    func testCSVExportWritesTheTableAsShownWithABOM() throws {
        let model = smallModel()
        model.sort = ResultsModel.Sort(column: .yellow, ascending: false)
        let content = model.exportContent()
        XCTAssertEqual(content.rows.map { "\($0.series):\($0.cell)" }, ["0:1", "0:2", "2:1", "1:2", "1:1"])
        XCTAssertEqual(model.exportContent(document: DocumentID(raw: 9)).items.count, 0, "one document only")
        let url = dir.appendingPathComponent("exp results.csv")
        try Data("old".utf8).write(to: url)
        let spots = ResultsCSVExport.spotsURL(for: url)
        XCTAssertEqual(spots.lastPathComponent, "exp results_spots.csv")
        let written = try ResultsCSVExport.write(items: content.items, rows: content.rows, to: url, spotsURL: spots,
                                                 exported: F.date)
        XCTAssertEqual(written, [url, spots])
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(3)), [0xEF, 0xBB, 0xBF], "UTF-8 byte-order mark for Excel")
        XCTAssertEqual(Array(try Data(contentsOf: spots).prefix(3)), [0xEF, 0xBB, 0xBF])
        let text = try XCTUnwrap(String(data: data.dropFirst(3), encoding: .utf8))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.first, "# Odak: 1.1.0")
        XCTAssertTrue(lines.contains("# exported: 2026-11-30T00:53:20Z"), lines.joined(separator: "\n"))
        let columnRow = try XCTUnwrap(lines.firstIndex { !$0.hasPrefix("#") })
        XCTAssertEqual(lines[columnRow], "Image,CellROI,X_tl,Y_tl,CellArea_µm2,nBlack,nRed,nYellow,spotSize_µm2,peakNstd,"
                       + "rThresh,redMinimumSD,redMinimum,Series,SeriesIndex,Slice,Condition,CellArea_px,Total,YellowRedRatio")
        XCTAssertEqual(Array(lines[(columnRow + 1)...]), [
            "exp.lif,1,0,0,80,1,2,4,0.1,2,2,1,110,rfp gfp lc3,0,4,Control,80,7,2",
            "exp.lif,2,16,0,99,0,0,1,0.1,2,2,1,110,rfp gfp lc3,0,4,Control,99,1,",
            "exp.lif,1,0,0,80,0,1,3,0.1,2,2,1,110,rfp gfp lc3 2,2,4,Control,80,4,3",
            "exp.lif,2,16,0,99,0,2,2,0.1,2,2,1,110,rfp gfp lc3 1,1,4,Torin1,99,4,1",
            "exp.lif,1,0,0,80,1,5,0,0.1,2,2,1,110,rfp gfp lc3 1,1,4,Torin1,80,6,0",
            "",
        ])
        let spotText = try XCTUnwrap(String(data: try Data(contentsOf: spots).dropFirst(3), encoding: .utf8))
        XCTAssertEqual(spotText.split(separator: "\n").filter { !$0.hasPrefix("#") }.count, 1 + 22,
                       "header row and one row per spot")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(),
                       ["exp results.csv", "exp results_spots.csv"], "no temporary files left behind")

        // Keep Both for an existing per-spot file: the next free name.
        XCTAssertEqual(resolveConflict(spots, policy: .addNumber)?.lastPathComponent, "exp results_spots 2.csv")

        // A failure leaves the files as they were, the cell table included (both are moved in only at the end).
        let before = try Data(contentsOf: url)
        let blocked = dir.appendingPathComponent("blocked_spots.csv")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ResultsCSVExport.write(items: content.items, rows: [], to: url, spotsURL: blocked))
        XCTAssertEqual(try Data(contentsOf: url), before, "the cell table was not replaced")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        // Without the per-spot option: one file.
        let single = dir.appendingPathComponent("single.csv")
        XCTAssertEqual(try ResultsCSVExport.write(items: content.items, rows: content.rows, to: single, spotsURL: nil),
                       [single])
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
        XCTAssertEqual(smallModel().singleFileURL?.lastPathComponent, "exp.lif")
    }

    // MARK: Methods

    private var presets: AnalysisPresetStore { AnalysisPresetStore(directory: dir.appendingPathComponent("presets")) }

    func testMethodsContentForUneditedAndEditedAnalyses() {
        let plain = F.analysis(series: 0, name: "a", cells: [(1, 1, 0)], pixelSize: 0.142)
        let model = MethodsModel(subjects: [MethodsSubject(file: "exp.lif", analysis: plain, zStepMicrons: 1)])
        XCTAssertEqual(model.choices.count, 1)
        XCTAssertFalse(model.presetsDiffer)
        XCTAssertTrue(model.paragraph().contains("No cell outlines were changed by hand."))
        XCTAssertEqual(MethodsWording.editLine(plain, en), "No cell outlines were changed by hand")
        XCTAssertEqual(model.fullText(), MethodsText.fullText(for: plain), "English text is the core's")
        let steps = MethodsWording.steps(plain, en)
        XCTAssertEqual(steps, MethodsText.steps(for: plain), "one implementation of the steps")
        XCTAssertEqual(steps[1], "Difference of Gaussians on median-filtered mRFP: σ₁ 0.10 µm, σ₂ 0.50 µm (5 × spot size)")
        XCTAssertTrue(MethodsWording.steps(plain, tr)[1].hasPrefix("Medyan süzülmüş mRFP üzerinde Gauss farkı"))
        let rows = MethodsWording.parameterRows([plain], zStepMicrons: 1, en, presets: presets)
        XCTAssertEqual(rows.map(\.key), ["spotSize", "peakNstd", "redMinimumSD", "rThresh", "medianRadius",
                                         "DoGmultiplier", "lambda", "nucleusDiameter", "pixelSize", "slice",
                                         "channels", "preset"])
        XCTAssertEqual(rows.map(\.value), ["0.10 µm", "2 SD", "1 SD", "2.00", "1 px (fixed)", "5 (fixed)", "0.05",
                                           "8–40 µm", "0.142 µm", "4 of 8 · z 3.00 µm",
                                           "nuclei Ch1 · mRFP Ch3 · GFP Ch2", AnalysisPreset.defaultName])
        XCTAssertEqual(MethodsWording.parameterRows([plain], zStepMicrons: 1, tr, presets: presets)[10].value,
                       "çekirdek Kn1 · mRFP Kn3 · GFP Kn2")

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
        let turkish = MethodsModel.paragraph(for: [a1], language: .tr)
        for needle in ["Noktalar, Odak 1.1.0 ile", "auto-QC counter", "kesit 4/8", "σ₁ = 0.10 µm", "mRFP > 2.0 × GFP",
                       "Otsu, 1979", "λ = 0.05", "Elle 1 hücre silindi."] {
            XCTAssertTrue(turkish.contains(needle), "missing “\(needle)” in: \(turkish)")
        }
        XCTAssertTrue(edited.fullText(.tr).contains("\n\nKaynaklar\nSingh F."))
    }

    /// C1: several series described together give their slices, pixel sizes and versions as ranges.
    func testMethodsTextForSeveralSeriesUsesRanges() {
        let a = F.analysis(series: 0, name: "a", cells: [(1, 1, 0)], z: 2, depth: 5, pixelSize: 0.142, version: "1.0.1",
                           date: F.date)
        let b = F.analysis(series: 1, name: "b", cells: [(1, 1, 0)], z: 4, depth: 8, pixelSize: 0.284,
                           date: F.date.addingTimeInterval(86_400))
        let c = F.analysis(series: 2, name: "c", cells: [(1, 1, 0)], z: 3, depth: 8, pixelSize: 0.142)
        let model = MethodsModel(subjects: [a, b, c].map { MethodsSubject(file: "x.lif", analysis: $0) })
        XCTAssertEqual(model.choices.count, 1)
        let text = model.paragraph()
        for needle in ["Odak 1.0.1, 1.1.0", "one confocal slice per image (3 images; slice 3–5 of 5–8; "
                       + "pixel size 0.142–0.284 µm)"] {
            XCTAssertTrue(text.contains(needle), "missing “\(needle)” in: \(text)")
        }
        XCTAssertFalse(text.contains("slice 3 of 5;"), "never the first series' slice for all")
        let rows = MethodsWording.parameterRows(model.current.analyses, zStepMicrons: nil, en, presets: presets)
        XCTAssertEqual(rows.first { $0.key == "slice" }?.value, "3–5 of 5–8")
        XCTAssertEqual(rows.first { $0.key == "pixelSize" }?.value, "0.142–0.284 µm")
        let turkish = model.paragraph(.tr)
        XCTAssertTrue(turkish.contains("(3 görüntü; kesit 3–5/5–8; piksel boyutu 0.142–0.284 µm)"), turkish)
        // One series alone reads as before.
        XCTAssertEqual(MethodsText.paragraph(for: [c]), MethodsText.paragraph(for: c))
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

        // C2: the command's text describes every parameter set, each headed by its series.
        let all = model.allChoicesText(.en, l10n: en)
        XCTAssertTrue(all.contains("Series a (x.lif), c (x.lif) — preset \(AnalysisPreset.defaultName), rThresh 2.00:"), all)
        XCTAssertTrue(all.contains("Series b (x.lif) — preset Confocal 63x, rThresh 2.50:"), all)
        XCTAssertTrue(all.contains("mRFP > 2.0 × GFP") && all.contains("mRFP > 2.5 × GFP"))
        XCTAssertEqual(all.components(separatedBy: "\n\nReferences\n").count, 2, "references once")

        // Manual cells.
        var manualEdits = EditSummary()
        manualEdits.addedByClick = 2
        manualEdits.addedByDrawing = 1
        let manual = F.analysis(series: 0, name: "m", cells: [(1, 1, 0)], edits: manualEdits, origin: .manual)
        XCTAssertEqual(MethodsWording.cellLines(manual, en).count, 3)
        XCTAssertTrue(MethodsWording.turkishParagraph(for: manual).contains("Hücreler elle işaretlendi: 2 hücre"))
        XCTAssertTrue(MethodsWording.turkishParagraph(for: manual).contains("belirlendi"))
        XCTAssertEqual(MethodsWording.editLine(manual, en), "No cell outlines were changed by hand",
                       "cells added in manual mode are the cells, not corrections")
    }

    func testCopyMethodsTextUsesTheSelectionAndDescribesEveryParameterSet() {
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        XCTAssertEqual(center.copyMethodsText(window: nil), 0, "nothing analysed")
        let sources = F.boardSources()
        center.model.setSources(sources)
        center.model.selection = [ResultsLine.series(key(0))]
        XCTAssertEqual(center.copyMethodsText(window: nil), 1)
        let copied = NSPasteboard.general.string(forType: .string)
        XCTAssertEqual(copied, MethodsText.fullText(for: sources[0].item.analysis))
        XCTAssertTrue(copied?.contains("By hand, 1 cell was removed and 1 outline was redrawn.") ?? false)
        center.showMethodsSheet()
        XCTAssertEqual(center.methods?.subjects.count, 1)
        center.model.selection = []
        center.showMethodsSheet()
        XCTAssertEqual(center.methods?.subjects.count, 6, "no selection: every series in scope")
        XCTAssertEqual(center.methods?.choices.count, 1)

        var changed = sources
        changed[5].item.analysis.parameters.rThresh = 3
        center.model.setSources(changed)
        XCTAssertEqual(center.copyMethodsText(window: nil), 2, "two parameter sets: both described")
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(text.contains("rThresh 3.00:") && text.contains("mRFP > 3.0 × GFP"), text)
        XCTAssertTrue(text.contains("mRFP > 2.0 × GFP"), text)
    }

    /// I10: the methods sheet notices when an analysis it describes changes.
    func testMethodsSheetTurnsStaleWhenItsAnalysisChanges() {
        let a = F.analysis(series: 0, name: "a", cells: [(1, 1, 0)])
        var current = a
        let model = MethodsModel(subjects: [MethodsSubject(file: "x.lif", analysis: a)])
        let controller = MethodsSheetController(model: model, l10n: en) {}
        controller.isCurrent = { current == a }
        controller.rebuild()
        controller.checkCurrent()
        XCTAssertFalse(controller.stale)
        current = F.analysis(series: 0, name: "a", cells: [(2, 2, 0)])
        controller.checkCurrent()
        XCTAssertTrue(controller.stale)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)
        controller.copyText(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "before", "a stale sheet does not copy")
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
}

final class Box<T>: @unchecked Sendable {
    var value: T?
}
