import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import LIFAnalysis
@testable import OdakCore
@testable import OdakUI

/// v1.1 Task D4: the Analyze tab in multi-select (batch analysis), its toolbar popover and the selection grid's tile
/// status, the board's Turkish wording.
final class BatchAnalysisUITests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-batch-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Wording

    func testTurkishNumberSuffixesAndBoardWording() {
        let cases: [(Int, TurkishNumber.Form, String)] = [
            (3, .possessive, "3’ü"), (5, .possessive, "5’i"), (6, .possessive, "6’sı"), (2, .possessive, "2’si"),
            (9, .possessive, "9’u"), (100, .possessive, "100’ü"), (6, .ablative, "6’dan"), (29, .ablative, "29’dan"),
            (3, .ablative, "3’ten"), (1, .ablative, "1’den"), (10, .ablative, "10’dan"), (4, .locative, "4’te"),
            (40, .locative, "40’ta"), (8, .locative, "8’de"), (4, .ordinalPossessive, "4.’sü"),
            (6, .ordinalPossessive, "6.’sı"), (5, .ordinalPossessive, "5.’si"),
            (6, .possessiveLocative, "6’sında"), (3, .possessiveLocative, "3’ünde"),
        ]
        for (n, form, expected) in cases { XCTAssertEqual(TurkishNumber.word(n, form), expected, "\(n) \(form)") }

        let en = L10n(code: "en"), tr = L10n(code: "tr")
        func both(_ key: String, _ args: (L10n) -> [CVarArg]) -> [String] {
            [en, tr].map { String(format: $0[key], locale: $0.locale, arguments: args($0)) }
        }
        XCTAssertEqual(both("Analysing… %@ of %@") { [$0.count(3, .possessive), $0.count(6, .ablative)] },
                       ["Analysing… 3 of 6", "Analiz ediliyor… 6’dan 3’ü"])
        XCTAssertEqual(both("Analysis progress — %@ of %@") { [$0.count(3, .possessive), $0.count(6, .ablative)] },
                       ["Analysis progress — 3 of 6", "Analiz ilerlemesi — 6’dan 3’ü"])
        XCTAssertEqual(both("%@ of %@ (series)") { [$0.count(3, .possessive), $0.count(6, .ablative)] },
                       ["3 of 6", "6’dan 3’ü"])
        XCTAssertEqual(both("Analysed %@ of %@ series") { [$0.count(5, .possessive), "6"] },
                       ["Analysed 5 of 6 series", "6 serinin 5’i analiz edildi"])
        XCTAssertEqual(both("Middle: slice %@ of %lld in every series.") { [$0.count(4, .ordinalPossessive), 8] },
                       ["Middle: slice 4 of 8 in every series.", "Orta: her seride 8 kesitin 4.’sü."])
        XCTAssertEqual(both("No nuclei found on slice %@.") { [$0.count(4, .locative)] },
                       ["No nuclei found on slice 4.", "Kesit 4’te çekirdek bulunamadı."])
        XCTAssertEqual(both("Nuclei %@ · mRFP %@ · GFP %@ — same in all %@") {
            [ViewerFormat.channelName(0, l10n: $0) + " DAPI", ViewerFormat.channelName(2, l10n: $0),
             ViewerFormat.channelName(1, l10n: $0), $0.count(6, .possessiveLocative)]
        }, ["Nuclei Ch1 DAPI · mRFP Ch3 · GFP Ch2 — same in all 6",
            "Çekirdek Kn1 DAPI · mRFP Kn3 · GFP Kn2 — 6’sında da aynı"])
        XCTAssertEqual(both("%@ %lld%% (stage)") { [$0["Finding cells"], 45] },
                       ["Finding cells 45%", "Hücreler bulunuyor %45"])
        XCTAssertEqual([en["Done (status)"], tr["Done (status)"]], ["Done", "Bitti"])
        XCTAssertEqual([en["Done (batch analysis)"], tr["Done (batch analysis)"]], ["Done", "Bitti"])
        XCTAssertEqual([en["Current (slice policy)"], tr["Current (slice policy)"]], ["Current", "Geçerli"])
    }

    // MARK: - Tab and command

    @MainActor
    private func openWindow(_ options: [LC3Sample.Options]) async throws -> (WindowModel, OpenDocument) {
        _ = try LC3Sample.write(to: dir.appendingPathComponent("20261201_sample experiment.lif"), series: options)
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("presets"))
        store.save(AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: LC3Sample.spotSizeMicrons),
                                  rThreshConfirmed: true))
        let defaults = UserDefaults(suiteName: "odak-batch-ui-\(UUID().uuidString)")!
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()), recents: RecentFiles(defaults: defaults),
                                exportStore: ExportSettingsStore(defaults: defaults))
        model.viewer.sidecarEnabled = false
        model.analysis.presetStore = store
        model.analysis.reloadPresets()
        await model.load(dir.appendingPathComponent("20261201_sample experiment.lif"))
        let doc = try XCTUnwrap(model.document)
        doc.analysisService = AnalysisService()
        model.analysis.selectPreset("Test LC3")
        model.analysis.livePreview = false
        return (model, doc)
    }

    private static func series(_ count: Int, sharp: [Int] = []) -> [LC3Sample.Options] {
        (0..<count).map { i in
            var o = LC3Sample.Options()
            o.name = i == 0 ? "rfp gfp lc3" : "rfp gfp lc3 \(i)"
            o.seed = UInt64(7 + i)
            o.sharpSlice = i < sharp.count ? sharp[i] : 1
            return o
        }
    }

    /// ⌥⌘A in multi-select analyses the selection in the background with the tab's preset, fields and roles; while
    /// the batch shows in the toolbar it toggles the popover instead.
    @MainActor
    func testAnalyzeInMultiSelectRunsTheBatch() async throws {
        let (model, doc) = try await openWindow(Self.series(3, sharp: [1, 2, 0]))
        model.setSelection([0, 1, 2])
        XCTAssertTrue(model.isMultiSelect)
        let batch = model.batchAnalysis
        batch.policy = .bestFocus
        batch.openResultsWhenDone = false   // no results window from a unit test
        XCTAssertNil(batch.blocker(model))
        let spec = try XCTUnwrap(batch.spec(model))
        XCTAssertEqual(spec.series, [0, 1, 2])
        XCTAssertEqual(spec.preset.name, "Test LC3")
        XCTAssertEqual(spec.parameters, model.analysis.draftParameters)
        XCTAssertEqual(spec.roles[1], model.analysis.roles(for: 1))
        XCTAssertTrue(AppCommands.analysisIsAvailable(AnalysisCommandID.analyze, model), "⌥⌘A works in multi-select")

        // Blockers: the series on screen in max projection, a bad field.
        doc.setProjection(.max)
        XCTAssertEqual(batch.blocker(model), .maxProjection)
        doc.setProjection(.none)
        model.analysis.setText("x", for: .spotSize)
        XCTAssertEqual(batch.blocker(model), .parameter(.spotSize))
        model.analysis.setValue(LC3Sample.spotSizeMicrons, for: .spotSize)
        XCTAssertNil(batch.blocker(model))

        model.inspectorTab = .channels
        model.analyzePuncta()
        XCTAssertEqual(model.inspectorTab, .analyze)
        XCTAssertTrue(batch.showProgress, "the popover opens")
        let job = try XCTUnwrap(model.jobs.currentAnalyses[doc.id])
        let gate = HoldGate()
        job.itemHook = { series in if series == 0 { await gate.wait() } }
        XCTAssertFalse(batch.start(model), "one batch at a time")
        model.analyzePuncta()
        XCTAssertFalse(batch.showProgress, "while the batch runs, ⌥⌘A toggles its popover")
        XCTAssertTrue(model.jobs.currentAnalyses[doc.id] === job, "no second batch")
        await gate.open()
        await job.wait()
        XCTAssertEqual(job.items.map(\.status), [.done, .done, .done])
        XCTAssertEqual(job.items.map(\.slice), [1, 2, 0], "each series' sharpest slice")
        XCTAssertEqual((0...2).compactMap { doc.analysis(for: $0)?.z }, [1, 2, 0])
        model.jobs.dismiss(job)
        XCTAssertNil(model.jobs.currentAnalyses[doc.id])

        // Existing results: what the sheet says, and "Only Series Without Results".
        XCTAssertEqual(batch.existingResults(model).analysed, 3)
        XCTAssertEqual(batch.existingResults(model).handEdited, 0)
        let cell = try XCTUnwrap(doc.analysis(for: 0)?.cells.first?.id)
        let edited = try await doc.editCells(.delete([cell]), series: 0)
        XCTAssertEqual(batch.existingResults(model).handEdited, 1)
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(BatchAnalysisModel.existingTitle(3, of: 3, l10n: en), "All 3 selected series already have results.")
        XCTAssertEqual(BatchAnalysisModel.existingTitle(2, of: 6, l10n: en), "2 of 6 selected series already have results.")
        XCTAssertEqual(BatchAnalysisModel.existingTitle(2, of: 6, l10n: tr), "Seçili 6 seriden 2 tanesinin zaten sonucu var.")
        XCTAssertTrue(BatchAnalysisModel.existingMessage(handEdited: 1, l10n: en)
            .hasPrefix("1 of them has hand-edited cells. Re-analysing keeps hand-edited cell outlines"))
        XCTAssertTrue(batch.start(model, existing: .skip))
        let skip = try XCTUnwrap(model.jobs.currentAnalyses[doc.id])
        await skip.wait()
        XCTAssertEqual(skip.items.map(\.status), [.kept, .kept, .kept])
        XCTAssertEqual(doc.analysis(for: 0), edited)
        model.jobs.dismiss(skip)
        await model.close()
    }
}

// MARK: - Snapshots

/// An async gate for holding a batch at one series.
private actor HoldGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for w in waiters { w.resume() }
        waiters.removeAll()
    }
}

extension SnapshotTests {
    @MainActor
    private func openBatchWindow(_ options: [LC3Sample.Options]) throws -> WindowModel {
        let url = dir.appendingPathComponent("20261201_sample experiment \(UUID().uuidString).lif")
        _ = try LC3Sample.write(to: url, series: options)
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("presets-\(UUID().uuidString)"))
        store.save(AnalysisPreset(name: "Test LC3", puncta: PunctaParameters(spotSizeMicrons: LC3Sample.spotSizeMicrons),
                                  rThreshConfirmed: true))
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-snap-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService(), autoContrastOnOpen: true),
                                recents: recents, exportStore: ExportSettingsStore(defaults: defaults))
        model.viewer.sidecarEnabled = false
        model.analysis.presetStore = store
        let done = expectation(description: "open")
        Task { @MainActor in
            await model.load(url)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        let doc = try XCTUnwrap(model.document)
        doc.analysisService = AnalysisService()
        model.analysis.selectPreset("Test LC3")
        model.analysis.livePreview = false
        model.inspectorTab = .analyze
        model.setSelection(Set(options.indices))
        return model
    }

    @MainActor
    private func spinBatch(_ seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    private static func boardSeries() -> [LC3Sample.Options] {
        (0..<6).map { i in
            var o = LC3Sample.Options()
            o.name = i == 0 ? "rfp gfp lc3" : "rfp gfp lc3 \(i)"
            o.seed = UInt64(7 + i)
            return o
        }
    }

    /// BatchAnalysis board: the Analyze tab in multi-select, the progress popover (3 done, 1 analysing, 2 queued) and
    /// the selection grid's tiles; then the finished popover (BatchAnalysisDone, all analysed).
    @MainActor
    func testBatchAnalysis() throws {
        let model = try openBatchWindow(Self.boardSeries())
        let doc = try XCTUnwrap(model.document)
        model.batchAnalysis.policy = .bestFocus
        try snapshot("batch-analysis-tab", size: CGSize(width: 320, height: 820), settle: 0.8) {
            InspectorView(model: model, document: doc)
        }

        let gate = HoldGate()
        let spec = try XCTUnwrap(model.batchAnalysis.spec(model))
        let job = try XCTUnwrap(model.viewer.startBatchAnalysis(spec, document: doc, maxConcurrent: 1))
        job.itemHook = { series in if series == 3 { await gate.wait() } }
        spinBatch(60) { job.items[2].status == .done && job.items[3].status == .running }
        XCTAssertEqual(job.items.map(\.status), [.done, .done, .done, .running, .queued, .queued])
        try snapshot("batch-analysis-progress", size: CGSize(width: 396, height: 420), settle: 0.4) {
            BatchAnalysisPopover(job: job, window: model, document: doc) {}
        }
        try snapshot("batch-analysis-running-tab", size: CGSize(width: 320, height: 820), settle: 0.4) {
            InspectorView(model: model, document: doc)
        }
        try snapshot("batch-analysis-grid", size: CGSize(width: 820, height: 560), settle: 1.0) {
            SelectionGrid(model: model, document: doc, thumbnails: model.thumbnails!)
        }

        Task { await gate.open() }
        spinBatch(60) { job.isFinished }
        XCTAssertEqual(job.counts.done, 6)
        try snapshot("batch-analysis-done", size: CGSize(width: 396, height: 400), settle: 0.4) {
            BatchAnalysisPopover(job: job, window: model, document: doc) {}
        }
        closeModel(model)
    }

    /// BatchAnalysisDone board, second state: a saturation warning and a skipped series (no nuclear channel).
    @MainActor
    func testBatchAnalysisDoneWithWarning() throws {
        var options = Self.boardSeries()
        options[3].saturatedFraction = 0.05
        options[5].blankNuclei = true   // the board's "No nuclei found on slice 4"
        let model = try openBatchWindow(options)
        let doc = try XCTUnwrap(model.document)
        let spec = try XCTUnwrap(model.batchAnalysis.spec(model))
        let job = try XCTUnwrap(model.viewer.startBatchAnalysis(spec, document: doc))
        spinBatch(60) { job.isFinished }
        XCTAssertEqual(job.items[5].status, .skipped)
        XCTAssertEqual(job.items[5].error, .noCells)
        XCTAssertTrue(job.items[3].warnings.contains { if case .saturated = $0 { return true }; return false },
                      "\(job.items[3].warnings)")
        try snapshot("batch-analysis-done-warning", size: CGSize(width: 396, height: 460), settle: 0.4) {
            BatchAnalysisPopover(job: job, window: model, document: doc) {}
        }
        closeModel(model)
    }
}
