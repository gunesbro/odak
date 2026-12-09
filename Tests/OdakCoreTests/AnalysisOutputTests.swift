import XCTest
import LIFKit
import LIFMCP
import LIFRender
import LIFAnalysis
@testable import OdakCore

/// Task C: results table, methods text, CSV and the sidecar (compatibility both ways).
final class AnalysisOutputTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-analysis-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Two cells of a 10 × 10 image at 0.25 µm/px: cell 1 (4 px; one red-only, one yellow, one black spot) and
    /// cell 3 (2 px; one yellow, one black spot with green 0; no red-only, so no ratio).
    private func smallAnalysis(parameters: PunctaParameters = PunctaParameters()) -> SeriesAnalysis {
        let a = CellMask(id: 1, width: 10, height: 10, bounds: PixelRect(minX: 0, minY: 0, maxX: 2, maxY: 2),
                         localBits: [true, true, true, true])
        let b = CellMask(id: 3, width: 10, height: 10, bounds: PixelRect(minX: 5, minY: 5, maxX: 6, maxY: 7),
                         localBits: [true, true])
        let spots = [
            Spot(x: 0, y: 0, z: 3, cell: 1, red: 200, green: 50, cls: .red),
            Spot(x: 1, y: 1, z: 3, cell: 1, red: 150, green: 120, cls: .yellow),
            Spot(x: 1, y: 0, z: 3, cell: 1, red: 90, green: 30, cls: .black),
            Spot(x: 5, y: 5, z: 3, cell: 3, red: 60, green: 40, cls: .yellow),
            Spot(x: 5, y: 6, z: 3, cell: 3, red: 40, green: 0, cls: .black),
        ]
        var edits = EditSummary()
        edits.deleted = 1
        edits.outlinesEdited = 1
        return SeriesAnalysis(
            series: 2, seriesName: #"rfp "gfp" 2"#, z: 3, depth: 8, width: 10, height: 10, pixelSizeMicrons: 0.25,
            presetName: "Tandem LC3 (SP8 40x)", parameters: parameters, segmentation: SegmentationParameters(),
            roles: ChannelRoles(nuclei: 0, red: 2, green: 1), cellOrigin: .nuclei,
            cells: [CellRecord(a, redStatistics: IJStatistics(pixelCount: 4, mean: 100, standardDeviation: 10)),
                    CellRecord(b, redStatistics: IJStatistics(pixelCount: 2, mean: 50.5, standardDeviation: 0.25))],
            spots: spots, dogStandardDeviation: 12, prominence: 24, edits: edits, saturation: [2: 3.2, 1: 0],
            focus: FocusInfo(score: 14, bestZ: 3, bestScore: 14), odakVersion: "1.1.0",
            date: Date(timeIntervalSince1970: 1_765_000_000))
    }

    // MARK: - Results table

    func testRowsSummaryAndGroups() throws {
        let a = smallAnalysis()
        let item = AnalysedSeries(file: "exp.lif", condition: "rfp gfp", analysis: a)
        let rows = ResultsTable.rows(item)
        XCTAssertEqual(rows.map(\.cell), [1, 3])
        XCTAssertEqual(rows[0].slice, 4, "1-based")
        XCTAssertEqual(rows[0].series, 2)
        XCTAssertEqual(rows[0].areaPixels, 4)
        XCTAssertEqual(rows[0].areaMicrons2, 0.25)
        XCTAssertEqual([rows[0].yellow, rows[0].red, rows[0].black, rows[0].total], [1, 1, 1, 3])
        XCTAssertEqual(rows[0].ratio, 1)
        XCTAssertEqual(rows[0].redMinimum, 110)
        XCTAssertEqual([rows[1].yellow, rows[1].red, rows[1].black, rows[1].total], [1, 0, 1, 2])
        XCTAssertNil(rows[1].ratio, "red = 0: no ratio (—), never NaN or ∞")
        XCTAssertEqual(rows[1].redMinimum, 50.75)

        let summary = ResultsTable.summary(item)
        XCTAssertEqual(summary.cells, 2)
        XCTAssertEqual(summary.areaMicrons2, 0.375)
        XCTAssertEqual([summary.yellow, summary.red, summary.black, summary.total], [2, 1, 2, 5])
        XCTAssertEqual(summary.ratio, 2, "Σ yellow / Σ red")

        var other = a
        other.series = 5
        other.spots = other.spots.map { var s = $0; if s.cls == .black { s.cls = .red }; return s }
        let groups = ResultsTable.grouped([
            item, AnalysedSeries(file: "exp.lif", condition: "Torin1", analysis: other),
            AnalysedSeries(file: "exp2.lif", condition: "rfp gfp", analysis: a),
        ])
        XCTAssertEqual(groups.map(\.condition), ["rfp gfp", "Torin1"], "order of first appearance")
        XCTAssertEqual(groups[0].series.map(\.file), ["exp.lif", "exp2.lif"])
        XCTAssertEqual(groups[0].cells, 4)
        XCTAssertEqual(groups[0].ratio, 2)
        XCTAssertEqual(groups[0].meanYellowPerCell, 1)
        XCTAssertEqual(groups[1].red, 3)
        XCTAssertEqual(try XCTUnwrap(groups[1].ratio), 2.0 / 3.0, accuracy: 1e-12)
    }

    // MARK: - Methods text

    func testMethodsTextHasEveryValueAndTheReferences() {
        var p = PunctaParameters(spotSizeMicrons: 0.125, peakNstd: 2.5, redMinimumSD: 0.5, rThresh: 2.25)
        var a = smallAnalysis(parameters: p)
        a.pixelSizeMicrons = 0.142
        let text = MethodsText.paragraph(for: a)
        for needle in ["Odak 1.1.0", "auto-QC counter", "Singh, Ball & Ganley, 2020", "doi:10.17504/protocols.io.bnzamf2e",
                       "3af7b6a", "slice 4 of 8", "pixel size 0.142 µm", "radius 1 px", "σ₁ = 0.125 µm",
                       "σ₂ = 0.625 µm", "2.5 SD", "+ 0.5 SD", "mRFP > 2.25 × GFP", "Otsu, 1979", "8–40 µm",
                       "border discarded", "λ = 0.05", "Jones et al., 2005", "Carpenter et al., 2006", "CellProfiler 4.2.8",
                       "By hand, 1 cell was removed and 1 outline was redrawn."] {
            XCTAssertTrue(text.contains(needle), "missing “\(needle)” in: \(text)")
        }
        // The board's defaults read as on the board.
        p = PunctaParameters()
        a = smallAnalysis(parameters: p)
        a.pixelSizeMicrons = 0.142
        a.edits = EditSummary()
        let defaults = MethodsText.paragraph(for: a)
        for needle in ["σ₁ = 0.10 µm, σ₂ = 0.50 µm", "at least 2 SD", "mean + 1 SD", "mRFP > 2.0 × GFP",
                       "No cell outlines were changed by hand."] {
            XCTAssertTrue(defaults.contains(needle), "missing “\(needle)” in: \(defaults)")
        }
        XCTAssertEqual(MethodsText.steps(for: a).count, 6)
        XCTAssertTrue(MethodsText.steps(for: a)[5].contains("R > G × 2.00"))
        let table = MethodsText.parameters(for: a)
        XCTAssertEqual(table.map(\.key), ["spotSize", "peakNstd", "redMinimumSD", "rThresh", "medianRadius",
                                          "DoGmultiplier", "lambda", "nucleusDiameter", "pixelSize", "slice",
                                          "channels", "preset"])
        XCTAssertEqual(table.first { $0.key == "slice" }?.value, "4 of 8")
        XCTAssertEqual(table.first { $0.key == "channels" }?.value, "nuclei Ch1 · mRFP Ch3 · GFP Ch2")

        // Cells marked by hand.
        a.cellOrigin = .manual
        a.edits.addedByClick = 2
        a.edits.addedByDrawing = 1
        a.edits.deleted = 1
        let manual = MethodsText.paragraph(for: a)
        XCTAssertTrue(manual.contains("Cells were marked by hand: 2 cells were outlined from a click by propagation"),
                      manual)
        XCTAssertTrue(manual.contains("1 cell was drawn by hand."), manual)
        XCTAssertTrue(manual.contains("Then 1 cell was removed by hand."), manual)
        XCTAssertFalse(text.contains("reviewed") || defaults.contains("reviewed") || manual.contains("reviewed"),
                       "Odak can't know that anyone reviewed the cells")
        XCTAssertFalse(manual.contains("Otsu thresholding"))

        // Owner ruling R2: a slice kept despite a low focus score is disclosed.
        XCTAssertFalse(defaults.contains("focus score"), defaults)
        a.focus = FocusInfo(score: 14, bestZ: 1, bestScore: 100)
        XCTAssertTrue(MethodsText.paragraph(for: a).hasSuffix(
            " Slice 4 had a low focus score (14 % of the stack's best); its counts were kept."),
                      MethodsText.paragraph(for: a))
        var sharp = a
        sharp.focus = nil
        XCTAssertTrue(MethodsText.paragraph(for: [a, sharp]).contains(
            "In 1 of 2 images the analysed slice had a low focus score (below 50 % of its stack's best)"))

        XCTAssertEqual(MethodsText.references.map(\.key), ["Singh, Ball & Ganley, 2020", "Carpenter et al., 2006",
                                                           "Jones et al., 2005", "Otsu, 1979"])
        XCTAssertEqual(MethodsText.references[0].doi, "10.17504/protocols.io.bnzamf2e")
        let full = MethodsText.fullText(for: a)
        for r in MethodsText.references { XCTAssertTrue(full.contains(r.citation)) }
        // Locale-independent numbers.
        XCTAssertEqual(MethodsText.number(0.05), "0.05")
        XCTAssertEqual(MethodsText.number(2), "2")
        XCTAssertEqual(MethodsText.number(-0.00001), "0")
        XCTAssertEqual(MethodsText.decimal(2, 1), "2.0")
        XCTAssertEqual(MethodsText.fixed(1234.5, 2), "1234.50")
    }

    // MARK: - CSV

    func testCellCSVIsExact() {
        let item = AnalysedSeries(file: "my, file.lif", condition: "rfp gfp", analysis: smallAnalysis())
        let csv = AnalysisCSV.cells(ResultsTable.rows(item), header: [(key: "Odak", value: "1.1.0"),
                                                                      (key: "note", value: "two\nlines")])
        let expected = """
        # Odak: 1.1.0
        # note: two lines
        Image,CellROI,X_tl,Y_tl,CellArea_µm2,nBlack,nRed,nYellow,spotSize_µm2,peakNstd,rThresh,redMinimumSD,\
        redMinimum,Series,SeriesIndex,Slice,Condition,CellArea_px,Total,YellowRedRatio
        "my, file.lif",1,0,0,0.25,1,1,1,0.1,2,2,1,110,"rfp ""gfp"" 2",2,4,rfp gfp,4,3,1
        "my, file.lif",3,5,5,0.125,1,0,1,0.1,2,2,1,50.75,"rfp ""gfp"" 2",2,4,rfp gfp,2,2,

        """
        XCTAssertEqual(csv, expected)
        XCTAssertEqual(Array(csv.utf8.prefix(2)), Array("# ".utf8), "UTF-8, no BOM")
    }

    func testSpotCSVIsExact() {
        let item = AnalysedSeries(file: "exp.lif", condition: "c", analysis: smallAnalysis())
        let csv = AnalysisCSV.spots([item], header: [])
        let expected = """
        Image,Series,SeriesIndex,Slice,CellROI,x_px,y_px,x_µm,y_µm,class,red,green,redGreenRatio
        exp.lif,"rfp ""gfp"" 2",2,4,1,0,0,0,0,red,200,50,4
        exp.lif,"rfp ""gfp"" 2",2,4,1,1,1,0.25,0.25,yellow,150,120,1.25
        exp.lif,"rfp ""gfp"" 2",2,4,1,1,0,0.25,0,black,90,30,3
        exp.lif,"rfp ""gfp"" 2",2,4,3,5,5,1.25,1.25,yellow,60,40,1.5
        exp.lif,"rfp ""gfp"" 2",2,4,3,5,6,1.25,1.5,black,40,0,

        """
        XCTAssertEqual(csv, expected)
    }

    func testCSVHeaderBlockAndQuoting() {
        let a = smallAnalysis()
        var b = a
        b.parameters.rThresh = 3
        b.series = 4
        let items = [AnalysedSeries(file: "exp.lif", condition: "c", analysis: a),
                     AnalysedSeries(file: "exp.lif", condition: "c", analysis: b)]
        let header = AnalysisCSV.header(for: items, exported: Date(timeIntervalSince1970: 1_765_000_100))
        let values = Dictionary(header.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["Odak"], "1.1.0")
        XCTAssertEqual(values["preset"], "Tandem LC3 (SP8 40x)")
        XCTAssertEqual(values["spotSize_µm"], "0.1")
        XCTAssertEqual(values["peakNstd"], "2")
        XCTAssertEqual(values["redMinimumSD"], "1")
        XCTAssertEqual(values["rThresh"], "varies (see columns)")
        XCTAssertEqual(values["DoGmultiplier"], "5")
        XCTAssertEqual(values["propagationLambda"], "0.05")
        XCTAssertEqual(values["nucleusDiameter_µm"], "8-40")
        XCTAssertTrue(values["Puncta method"]?.contains("doi:10.17504/protocols.io.bnzamf2e") ?? false)
        XCTAssertTrue(values["Cell method"]?.contains("Genome Biology 7:R100") ?? false)
        XCTAssertTrue(values["series 2"]?.contains("slice 4 of 8") ?? false)
        XCTAssertTrue(values["series 2"]?.contains("1 deleted") ?? false, values["series 2"] ?? "")
        XCTAssertEqual(values["exported"], "2025-12-06T05:48:20Z")
        // D4 owner ruling: warnings (here mRFP 3.2 % saturated) are written per series in the header.
        XCTAssertEqual(values["warnings series 2"], "mRFP (Ch3) 3.2 % saturated pixels; counts may be underestimated")
        XCTAssertTrue(values["warnings series 4"]?.contains("3.2 % saturated") ?? false, "\(header)")
        var clean = a
        clean.saturation = [:]
        let cleanHeader = AnalysisCSV.header(for: [AnalysedSeries(file: "exp.lif", condition: "c", analysis: clean)])
        XCTAssertFalse(cleanHeader.contains { $0.key.hasPrefix("warnings") }, "\(cleanHeader)")
        // Final review core M2: index conventions are stated, and a series without cells (no rows) is flagged.
        XCTAssertEqual(values["indices"], "SeriesIndex and \"series N\" are 0-based; Slice, CellROI and channels (ChN) "
            + "are 1-based")
        var empty = clean
        empty.cells = []
        empty.spots = []
        let emptyHeader = AnalysisCSV.header(for: [AnalysedSeries(file: "exp.lif", condition: "c", analysis: empty)])
        XCTAssertEqual(emptyHeader.first { $0.key == "warnings series 2" }?.value, "no cells, so this series has no rows")
        let csv = AnalysisCSV.cells(items, exported: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(csv.hasPrefix("# Odak: 1.1.0\n# Puncta method: auto-QC counter port ("), csv)
        XCTAssertEqual(csv.components(separatedBy: "\n").filter { $0.hasPrefix("exp.lif,") }.count, 4)

        XCTAssertEqual(AnalysisCSV.quoted("plain"), "plain")
        XCTAssertEqual(AnalysisCSV.quoted("a,b"), "\"a,b\"")
        XCTAssertEqual(AnalysisCSV.quoted("say \"hi\""), "\"say \"\"hi\"\"\"")
        XCTAssertEqual(AnalysisCSV.quoted("two\nlines"), "\"two\nlines\"")
        XCTAssertEqual(AnalysisCSV.quoted("#1"), "\"#1\"", "a field never reads as a header line")
        XCTAssertEqual(AnalysisCSV.quoted(" x"), "\" x\"")
        XCTAssertEqual(AnalysisCSV.quoted("a\r\nb"), "\"a\r\nb\"", "CRLF is one Character but still needs quotes")
        XCTAssertEqual(AnalysisCSV.number(0.7290640394088669), "0.729064")
        XCTAssertEqual(AnalysisCSV.number(1234567.5), "1234567.5")
    }

    // MARK: - Sidecar

    func testSidecarRoundTripKeepsAnalysesConditionsAndUnknownKeys() throws {
        let a = smallAnalysis()
        let extra: [String: JSONValue] = ["futureKey": ["a": [1, 2, ["b": "c"]]], "zeta": 3.5]
        let data = try Sidecar.encode([:], autoApplied: [1], analyses: [2: a], conditions: [2: "Control"], extra: extra)
        let back = try XCTUnwrap(Sidecar.decode(data))
        XCTAssertEqual(back.analyses, [2: a])
        XCTAssertEqual(back.conditions, [2: "Control"])
        XCTAssertEqual(back.extra, extra)
        XCTAssertEqual(back.autoApplied, [1])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1, "the schema version stays 1 so Odak 1.0 keeps reading the file")
        XCTAssertNotNil(json["analysis"])
        XCTAssertNotNil(json["futureKey"])

        // Older files (no analysis) and files of Odak 1.0 decode as before.
        let old = try XCTUnwrap(Sidecar.decode(Data(#"{"version":1,"series":{},"autoApplied":[0]}"#.utf8)))
        XCTAssertEqual(old.analyses, [:])
        XCTAssertEqual(old.conditions, [:])
        XCTAssertEqual(old.extra, [:])
        // Without analyses the file is pretty-printed as before.
        let plain = String(decoding: try Sidecar.encode([:], autoApplied: [0]), as: UTF8.self)
        XCTAssertTrue(plain.contains("\n"), plain)

        // Malformed, newer-format and wrong-size entries are skipped one by one.
        var object = json
        var analyses = try XCTUnwrap(object["analysis"] as? [String: Any])
        var newer = try XCTUnwrap(analyses["2"] as? [String: Any])
        newer["formatVersion"] = 99
        analyses["3"] = newer
        analyses["4"] = ["z": "nope"]
        analyses["x"] = analyses["2"]
        var broken = try XCTUnwrap(analyses["2"] as? [String: Any])
        broken["spots"] = [["x": 0, "y": 0, "z": 0, "cell": 99, "red": 1, "green": 1, "cls": "red"]] as [[String: Any]]
        analyses["5"] = broken
        object["analysis"] = analyses
        object["conditions"] = ["2": "Control", "3": "  ", "4": 7] as [String: Any]
        let messy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try XCTUnwrap(Sidecar.decode(messy))
        XCTAssertEqual(Set(decoded.analyses.keys), [2])
        XCTAssertEqual(decoded.conditions, [2: "Control"])
        XCTAssertEqual(Set(decoded.rawAnalyses.keys), ["3", "4", "5", "x"], "entries this build can't use are kept")

        // …and written back untouched (JSON-equal), next to this build's own analyses.
        let rewritten = try Sidecar.encode([:], analyses: decoded.analyses, conditions: decoded.conditions,
                                           extra: decoded.extra, rawAnalyses: decoded.rawAnalyses)
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: rewritten) as? [String: Any])
        let before = try XCTUnwrap(object["analysis"] as? [String: Any])
        let after = try XCTUnwrap(again["analysis"] as? [String: Any])
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for key in ["3", "4", "5", "x"] {
            XCTAssertEqual(after[key] as? NSDictionary, before[key] as? NSDictionary, "entry \(key) kept as it was")
        }
        XCTAssertEqual(try XCTUnwrap(Sidecar.decode(rewritten)).analyses, decoded.analyses)
        // A new analysis of that series replaces the kept entry.
        var mine = a
        mine.series = 3
        let replaced = try Sidecar.encode([:], analyses: [3: mine], rawAnalyses: decoded.rawAnalyses)
        XCTAssertEqual(try XCTUnwrap(Sidecar.decode(replaced)).analyses[3], mine)
        XCTAssertNil(try XCTUnwrap(Sidecar.decode(replaced)).rawAnalyses["3"])
    }

    /// Odak 1.0's decoder (synthesized Decodable of the keys it knew) still reads a sidecar written by 1.1.
    func testOdak10ReadsTheNewSidecar() throws {
        struct V10File: Decodable {
            struct Channel: Decodable { var gamma: Float? }
            var version: Int?
            var series: [String: [Channel]]?
            var autoApplied: [Int]?
        }
        var settings = ChannelSettings(lut: .green, max: 4095)
        settings.gamma = 0.5
        let data = try Sidecar.encode([0: [settings]], autoApplied: [0], analyses: [0: smallAnalysis()],
                                      conditions: [0: "Control"], extra: ["later": true])
        let old = try JSONDecoder().decode(V10File.self, from: data)
        XCTAssertEqual(old.version, 1)
        XCTAssertEqual(old.series?["0"]?.first?.gamma, 0.5)
        XCTAssertEqual(old.autoApplied, [0])
    }

    @MainActor
    func testDocumentSavesAndRestoresItsAnalysisLabelsAndUnknownKeys() async throws {
        let w = try AnalysisFixture.write(to: dir.appendingPathComponent("saved.lif"))
        // A sidecar written by a newer Odak with a key this build does not know.
        let future = #"{"version":1,"futureKey":{"nested":[1,"two",{"three":3}]},"series":{}}"#
        try Data(future.utf8).write(to: Sidecar.url(for: w.url))

        let viewer = ViewerState(renderService: RenderService())
        let doc = try await viewer.open(url: w.url)
        doc.analysisService = AnalysisService()
        doc.setAnalysis(AnalysisFixture.truthBase(w), series: 0)
        _ = try await doc.analyze(preset: AnalysisFixture.preset, cells: .existing)
        let edited = try await doc.editCells(.delete([3]))
        doc.setConditionLabel("  Bafilomycin ", for: 0)
        XCTAssertEqual(doc.conditionLabel(for: 0), "Bafilomycin")
        await doc.flushSidecar()

        let text = try String(contentsOf: Sidecar.url(for: w.url), encoding: .utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertNotNil(json["futureKey"], "unknown keys are written back")
        let nested = try JSONValue(parsing: Data(text.utf8))["futureKey"]
        XCTAssertEqual(nested, ["nested": [1, "two", ["three": 3]]])

        await viewer.close(doc.id)
        let reopened = try await ViewerState(renderService: RenderService()).open(url: w.url)
        XCTAssertEqual(reopened.analysis(for: 0), edited, "edits survive close and reopen (Review Focus 4)")
        XCTAssertEqual(reopened.conditionLabel(for: 0), "Bafilomycin")
        XCTAssertFalse(reopened.canUndo, "the undo history is per session")
        XCTAssertFalse(reopened.isAnalysisStale(0))
        reopened.setConditionLabel(nil, for: 0)
        XCTAssertEqual(reopened.conditionLabel(for: 0), "rfp gfp lc3", "the default rule")
    }

    @MainActor
    func testNoSidecarWhenRememberingIsOff() async throws {
        let w = try AnalysisFixture.write(to: dir.appendingPathComponent("off.lif"))
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: w.url)
        doc.analysisService = AnalysisService()
        doc.setAnalysis(AnalysisFixture.truthBase(w), series: 0)
        _ = try await doc.analyze(preset: AnalysisFixture.preset, cells: .existing)
        doc.setConditionLabel("X", for: 0)
        await doc.flushSidecar()
        XCTAssertFalse(FileManager.default.fileExists(atPath: Sidecar.url(for: w.url).path))
    }

    @MainActor
    func testAnAnalysisOfAnotherImageSizeIsNotLoaded() async throws {
        let w = try AnalysisFixture.write(to: dir.appendingPathComponent("resized.lif"))
        var wrong = smallAnalysis()
        wrong.series = 0
        try Sidecar.encode([:], analyses: [0: wrong]).write(to: Sidecar.url(for: w.url))
        let doc = try await ViewerState(renderService: RenderService()).open(url: w.url)
        XCTAssertNil(doc.analysis(for: 0), "10 × 10 cells don't fit the 192 × 160 series")

        // A slice the file no longer has marks the analysis stale (it is kept, and refused for edits).
        var stale = AnalysisFixture.truthBase(w, z: 2)
        stale.z = 7
        try Sidecar.encode([:], analyses: [0: stale]).write(to: Sidecar.url(for: w.url))
        let doc2 = try await ViewerState(renderService: RenderService()).open(url: w.url)
        XCTAssertNotNil(doc2.analysis(for: 0))
        XCTAssertTrue(doc2.isAnalysisStale(0))
        do {
            _ = try await doc2.editCells(.delete([1]))
            XCTFail("edits of a stale analysis are refused")
        } catch let error as AnalysisError {
            XCTAssertEqual(error, .staleAnalysis(series: 0))
        }
    }
}
