import XCTest
import LIFKit
import LIFMCP
import LIFAnalysis
@testable import OdakCore

/// v1.1 Task D4: batch analysis (`BatchAnalysisJob`, `ViewerState.startBatchAnalysis`) and MCP `analyze_batch` with
/// `get_job` / `cancel_job`.
final class BatchAnalysisJobTests: XCTestCase {
    private var dir: URL!
    private typealias F = AnalysisFixture

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-batch-analysis-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Fixture

    /// A synthetic tandem-LC3 series (`SyntheticLC3`): channels by LUT name ("DAPI" nuclei, "GFP", "mRFP"), 12-bit,
    /// 0.5 µm pixels; slice `sharp` holds the image, the others a quarter of it (out of focus).
    private func lc3(_ name: String, seed: UInt64, depth: Int = 3, sharp: Int = 1,
                     luts: [String] = ["DAPI", "GFP", "mRFP"], blankNuclei: Bool = false,
                     side: Int = 160) -> SyntheticLIFFile.Series {
        let f = SyntheticLC3.make(seed: seed, cells: 4, spots: 6, width: side, height: side, pixelSizeMicrons: 0.5)
        var s = SyntheticLIFFile.Series(name: name, width: side, height: side, channels: luts.count, depth: depth,
                                        bits: 12, luts: luts)
        s.pixelSizeMicrons = 0.5
        s.pixels = { c, z, x, y in
            let lut = luts[c]
            if lut == "DAPI", blankNuclei { return 0 }
            let image = lut == "DAPI" ? f.nuclei : lut == "GFP" ? f.green : f.red
            let v = Int(image[x, y])
            return z == sharp ? v : v / 4
        }
        return s
    }

    private func write(_ series: [SyntheticLIFFile.Series],
                       name: String = "20261201_sample experiment.lif") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write(series, to: url)
        return url
    }

    @MainActor
    private func open(_ url: URL) async throws -> (ViewerState, OpenDocument) {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: url)
        doc.analysisService = AnalysisService()
        return (viewer, doc)
    }

    /// Five series: two analysable, one without a nuclear stain, one with an empty nuclear channel, one with a single
    /// channel.
    private func mixedFile() throws -> URL {
        var single = SyntheticLIFFile.Series(name: "one channel", width: 32, height: 32, channels: 1, depth: 3,
                                             luts: ["Red"])
        single.pixelSizeMicrons = 0.5
        return try write([
            lc3("rfp gfp lc3", seed: 7),
            lc3("rfp gfp lc3 1", seed: 11, sharp: 2),
            lc3("no nuclear stain", seed: 13, luts: ["GFP", "mRFP"]),
            lc3("empty nuclei", seed: 17, blankNuclei: true),
            single,
        ])
    }

    @MainActor
    private func waitUntil(_ seconds: TimeInterval = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: - Job

    /// Each series is analysed exactly as the Analyze tab does it (same cells and spots) and saved; series that can't
    /// be analysed are reported per item and never stop the batch.
    @MainActor
    func testBatchAnalysesLikeOneSeriesAndReportsTheOthersPerItem() async throws {
        let (viewer, doc) = try await open(try mixedFile())
        let spec = BatchAnalysisSpec(series: [0, 1, 2, 3, 4], policy: .middle, preset: F.preset)
        let job = try XCTUnwrap(viewer.startBatchAnalysis(spec, document: doc))
        XCTAssertNil(viewer.startBatchAnalysis(spec, document: doc), "one batch analysis per document at a time")
        XCTAssertTrue(viewer.jobs.currentAnalyses[doc.id] === job)
        XCTAssertTrue(viewer.jobs.analysisJob(id: job.id) === job)
        await job.wait()

        XCTAssertEqual(job.state, .finished)
        XCTAssertEqual(job.items.map(\.status), [.done, .done, .skipped, .skipped, .failed])
        XCTAssertEqual(job.items.map(\.slice), [1, 1, 1, 1, 1], "middle slice of 3")
        XCTAssertEqual(job.items[2].error, .noNuclearChannel)
        XCTAssertEqual(job.items[3].error, .noCells)
        XCTAssertEqual(job.items[4].error, .missingRole(.green))
        for item in job.items[2...] { XCTAssertTrue(item.message?.hasSuffix(".") ?? false, "\(item)") }
        XCTAssertLessThanOrEqual(job.peakInFlight, 2, "bounded concurrency")
        XCTAssertEqual(job.fraction, 1)
        XCTAssertNil(viewer.jobs.runningAnalysis(of: doc.id))

        // Stored and saved like a run in the tab; the same numbers as analysing the series alone.
        for item in job.items[0...1] {
            let batch = try XCTUnwrap(doc.analysis(for: item.series))
            XCTAssertEqual(batch.z, 1)
            XCTAssertGreaterThan(batch.cells.count, 0)
            let c = batch.counts()
            XCTAssertEqual([item.cells, item.yellow, item.red, item.black], [batch.cells.count, c.yellow, c.red, c.black])
            let single = try await doc.analyze(series: item.series, z: 1, preset: F.preset)
            XCTAssertEqual(single.cells, batch.cells)
            XCTAssertEqual(single.spots, batch.spots)
        }
        XCTAssertNil(doc.analysis(for: 2), "refused before any pixel was read")
        XCTAssertEqual(doc.analysis(for: 3)?.cells.count, 0, "zero nuclei: kept on its slice for cells marked by hand")
        XCTAssertNil(doc.analysis(for: 4))
        XCTAssertTrue(doc.analysesRunning.isEmpty)
        let counts = job.counts
        XCTAssertEqual([counts.done, counts.skipped, counts.failed, counts.finished], [2, 2, 1, 5])
        XCTAssertEqual(counts.cells, job.items[0].cells + job.items[1].cells)

        // A finished batch can be followed by another one.
        XCTAssertNotNil(viewer.startBatchAnalysis(BatchAnalysisSpec(series: [0], policy: .middle, preset: F.preset),
                                                  document: doc))
        viewer.jobs.dismiss(job)
    }

    /// Current: the slice each series was last shown on; middle: ⌈n/2⌉; best focus: the sharpest mRFP slice, read off
    /// the main actor and analysed without a second pass over the stack.
    @MainActor
    func testSlicePolicies() async throws {
        let url = try write([lc3("a", seed: 7, depth: 5, sharp: 3), lc3("b", seed: 11, depth: 5, sharp: 0),
                             lc3("plane", seed: 13, depth: 1, sharp: 0)])
        let (viewer, doc) = try await open(url)
        try doc.selectSeries(1)
        try doc.setZ(4)
        try doc.selectSeries(0)
        try doc.setZ(2)
        XCTAssertEqual((0...2).map { doc.plannedSlice(.current, series: $0) }, [2, 4, 0])
        XCTAssertEqual((0...2).map { doc.plannedSlice(.middle, series: $0) }, [2, 2, 0])
        XCTAssertEqual((0...2).map { doc.plannedSlice(.bestFocus, series: $0) }, [nil, nil, 0])

        _ = HeavyWorkProbe.drainMainThreadHits()
        let heartbeat = Heartbeat()
        heartbeat.start()
        let best = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1, 2], policy: .bestFocus, preset: F.preset), document: doc))
        XCTAssertEqual(best.items.map(\.slice), [nil, nil, 0], "best focus is chosen when the series' turn comes")
        await best.wait()
        await heartbeat.stop()
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [], "heavy entry points ran on the main thread")
        let failures = MainActorGapCheck.failures(heartbeat.gaps)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "; "))
        XCTAssertEqual(best.items.map(\.status), [.done, .done, .done])
        XCTAssertEqual(best.items.map(\.slice), [3, 0, 0])
        XCTAssertEqual(doc.analysis(for: 0)?.z, 3)
        XCTAssertEqual(doc.analysis(for: 0)?.focus?.relative, 1, "the best slice is its own best")
        XCTAssertTrue(best.items.allSatisfy { $0.warnings.isEmpty }, "\(best.items.map(\.warnings))")

        let current = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1], policy: .current, preset: F.preset), document: doc))
        await current.wait()
        XCTAssertEqual(current.items.map(\.slice), [2, 4])
        XCTAssertEqual([doc.analysis(for: 0)?.z, doc.analysis(for: 1)?.z], [2, 4])
        // Slice 4 of series "b" is out of focus (its sharp slice is 0): a warning, not a failure.
        XCTAssertEqual(current.items[1].status, .done)
        XCTAssertTrue(current.items[1].warnings.contains { if case .outOfFocus = $0 { return true }; return false })
        XCTAssertEqual(current.counts.warned, current.items.filter { !$0.warnings.isEmpty }.count)
    }

    /// Cancelling keeps the series already analysed, stores nothing for the one starting and never starts the queued
    /// ones; pause starts no new series until resumed.
    @MainActor
    func testCancelKeepsFinishedSeriesAndPauseHolds() async throws {
        let url = try write((0..<4).map { lc3("rfp gfp lc3 \($0)", seed: UInt64(7 + $0)) })
        let (_, doc) = try await open(url)
        let spec = BatchAnalysisSpec(series: [0, 1, 2, 3], policy: .middle, preset: F.preset)

        let job = BatchAnalysisJob(document: doc, spec: spec, maxConcurrent: 1)
        job.itemHook = { series in if series == 2 { job.cancel() } }
        job.start()
        await job.wait()
        XCTAssertEqual(job.state, .cancelled)
        XCTAssertEqual(job.items.map(\.status), [.done, .done, .cancelled, .cancelled])
        XCTAssertNotNil(doc.analysis(for: 0))
        XCTAssertNotNil(doc.analysis(for: 1))
        XCTAssertNil(doc.analysis(for: 2), "nothing half-written")
        XCTAssertNil(doc.analysis(for: 3))
        XCTAssertTrue(doc.analysesRunning.isEmpty)

        doc.removeAnalysis(series: 0)
        doc.removeAnalysis(series: 1)
        let paused = BatchAnalysisJob(document: doc, spec: spec, maxConcurrent: 1)
        paused.itemHook = { series in if series == 1 { paused.pause() } }
        paused.start()
        await waitUntil { paused.items[1].status == .done }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.items.map(\.status), [.done, .done, .queued, .queued], "no new series while paused")
        XCTAssertFalse(paused.isFinished)
        paused.resume()
        await paused.wait()
        XCTAssertEqual(paused.items.map(\.status), [.done, .done, .done, .done])
        XCTAssertEqual(paused.state, .finished)
    }

    /// Closing the document cancels its batch (queued series never start on a closed document).
    @MainActor
    func testClosingTheDocumentEndsItsBatch() async throws {
        let url = try write((0..<3).map { lc3("s\($0)", seed: UInt64(20 + $0)) })
        let (viewer, doc) = try await open(url)
        let job = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1, 2], policy: .middle, preset: F.preset), document: doc, maxConcurrent: 1))
        job.itemHook = { series in
            if series == 1 { await viewer.close(doc.id) }
        }
        await job.wait()
        XCTAssertEqual(job.state, .cancelled)
        XCTAssertEqual(job.items.map(\.status), [.done, .cancelled, .cancelled])
    }

    // MARK: - Existing analyses (C1)

    /// "Only Series Without Results" leaves analysed series as they are; "Re-analyse All" keeps hand-edited outlines
    /// (puncta recounted inside them with the batch's parameters, on their own slice), re-segments the others, and
    /// every replaced analysis is a "Batch Analysis" undo step.
    @MainActor
    func testExistingAnalysesAreKeptOrReanalysedWithHandEditsKept() async throws {
        let url = try write([lc3("a", seed: 7), lc3("b", seed: 11), lc3("c", seed: 13)])
        let (viewer, doc) = try await open(url)
        let first = try await doc.analyze(series: 0, z: 2, preset: F.preset)
        XCTAssertGreaterThan(first.cells.count, 1)
        let edited = try await doc.editCells(.delete([first.cells[0].id]), series: 0)
        XCTAssertEqual(edited.edits.deleted, 1)
        let untouched = try await doc.analyze(series: 1, z: 0, preset: F.preset)

        let skip = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1, 2], policy: .middle, preset: F.preset, existing: .skip),
            document: doc, maxConcurrent: 1))
        await skip.wait()
        XCTAssertEqual(skip.items.map(\.status), [.kept, .kept, .done])
        XCTAssertEqual(skip.items.map(\.note), [.alreadyAnalysed, .alreadyAnalysed, nil])
        XCTAssertEqual(skip.items.map(\.slice), [2, 0, 1])
        XCTAssertEqual(skip.counts.kept, 2)
        XCTAssertEqual(doc.analysis(for: 0), edited)
        XCTAssertEqual(doc.analysis(for: 1), untouched)
        let third = try XCTUnwrap(doc.analysis(for: 2))

        var parameters = F.preset.puncta
        parameters.rThresh = 3
        let all = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1, 2], policy: .middle, preset: F.preset, parameters: parameters),
            document: doc, maxConcurrent: 1))
        await all.wait()
        XCTAssertEqual(all.items.map(\.status), [.done, .done, .done])
        XCTAssertEqual(all.items.map(\.keptHandEditedCells), [true, false, false])
        let a = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(a.cellMasks(), edited.cellMasks(), "hand-edited outlines survive")
        XCTAssertEqual(a.cells.map(\.id), edited.cells.map(\.id))
        XCTAssertEqual(a.edits, edited.edits)
        XCTAssertEqual(a.z, 2, "recounted on the slice the cells were edited on")
        XCTAssertEqual(all.items[0].slice, 2)
        XCTAssertEqual(a.parameters.rThresh, 3, "the batch's parameters")
        XCTAssertEqual(doc.analysis(for: 1)?.z, 1, "an unedited analysis is replaced on the batch's slice")
        XCTAssertEqual(doc.analysis(for: 1)?.parameters.rThresh, 3)
        XCTAssertTrue(all.items.allSatisfy { $0.note == nil }, "\(all.items.map(\.note))")

        // Each replaced analysis is a named undo step (newest first), then the cell edit before them.
        XCTAssertEqual(doc.undoAction, .batchAnalysis)
        XCTAssertEqual(doc.undo(), .batchAnalysis)
        XCTAssertEqual(doc.analysis(for: 2), third)
        XCTAssertEqual(doc.undo(), .batchAnalysis)
        XCTAssertEqual(doc.analysis(for: 1), untouched)
        XCTAssertEqual(doc.undo(), .batchAnalysis)
        XCTAssertEqual(doc.analysis(for: 0), edited)
        XCTAssertEqual(doc.undo(), .deleteCell)
        XCTAssertEqual(doc.analysis(for: 0), first)
        XCTAssertEqual(doc.redo(), .deleteCell)
        XCTAssertEqual(doc.redo(), .batchAnalysis)
        XCTAssertEqual(doc.analysis(for: 0), a)
    }

    // MARK: - Cancel and close in the middle of the work (I1, I4)

    /// Cancelling while a series is inside the analysis service stores nothing of it; the job ends.
    @MainActor
    func testCancelWhileASeriesIsInsideTheServiceStoresNothing() async throws {
        let url = try write((0..<2).map { lc3("s\($0)", seed: UInt64(30 + $0)) })
        let (_, doc) = try await open(url)
        let latch = BlockingLatch()
        defer { latch.release() }
        let job = BatchAnalysisJob(document: doc, spec: BatchAnalysisSpec(series: [0, 1], policy: .middle,
                                                                           preset: F.preset), maxConcurrent: 1)
        job.progressHook = { series, p in if series == 0, p.stage == .detectingPuncta { latch.block() } }
        job.start()
        await waitUntil { latch.reached }
        XCTAssertTrue(latch.reached, "series 0 reached puncta detection")
        XCTAssertTrue(doc.analysesRunning.contains(0))
        job.cancel()
        latch.release()
        await job.wait()
        XCTAssertEqual(job.state, .cancelled)
        XCTAssertEqual(job.items.map(\.status), [.cancelled, .cancelled])
        XCTAssertNil(doc.analysis(for: 0), "nothing half-written")
        XCTAssertNil(doc.analysis(for: 1))
        XCTAssertTrue(doc.analysesRunning.isEmpty)
    }

    /// Closing the document while a series is inside the service, or while best focus scores its stack, stops the
    /// batch: no new run starts on the closed document, finished series stay, the toolbar entry goes.
    @MainActor
    func testClosingTheDocumentMidSeriesStopsTheBatch() async throws {
        for bestFocus in [false, true] {
            let url = try write((0..<3).map { lc3("c\($0)", seed: UInt64(40 + $0), depth: 4) },
                                name: "20261201_sample experiment \(bestFocus ? 2 : 1).lif")
            let (viewer, doc) = try await open(url)
            let latch = BlockingLatch()
            defer { latch.release() }
            let stages = StageLog()
            let job = try XCTUnwrap(viewer.startBatchAnalysis(
                BatchAnalysisSpec(series: [0, 1, 2], policy: bestFocus ? .bestFocus : .middle, preset: F.preset),
                document: doc, maxConcurrent: 1))
            job.progressHook = { series, p in
                stages.append(series, p.stage)
                if !bestFocus, series == 1, p.stage == .detectingPuncta { latch.block() }
            }
            job.focusHook = { series in if bestFocus, series == 1 { latch.block() } }
            await waitUntil { latch.reached }
            XCTAssertTrue(latch.reached, "series 1 is being worked on (best focus \(bestFocus))")
            XCTAssertEqual(job.items[0].status, .done)
            await viewer.close(doc.id)
            XCTAssertEqual(job.state, .cancelled, "closing cancels the batch at once")
            XCTAssertNil(viewer.jobs.currentAnalyses[doc.id], "the toolbar entry goes with the document")
            latch.release()
            await job.wait()
            XCTAssertEqual(job.items.map(\.status), [.done, .cancelled, .cancelled])
            XCTAssertNotNil(doc.analysis(for: 0), "finished series stay")
            XCTAssertNil(doc.analysis(for: 1))
            XCTAssertTrue(doc.analysesRunning.isEmpty)
            if bestFocus {
                XCTAssertEqual(stages.stages(for: 1), [], "no run started on the closed document")
            } else {
                XCTAssertFalse(stages.stages(for: 1).contains(.measuring), "the run stopped")
            }
            XCTAssertEqual(stages.stages(for: 2), [])
        }
    }

    // MARK: - Runs outside the batch (I5)

    /// A series already being analysed outside the batch is left to that run ("analysed separately"); a newer run
    /// that replaces the batch's is reported the same way, not as cancelled; a threshold changed while the batch's
    /// run is going flags the series.
    @MainActor
    func testRunsOutsideTheBatchAreReportedNotAdopted() async throws {
        let url = try write((0..<3).map { lc3("o\($0)", seed: UInt64(50 + $0)) })
        let (viewer, doc) = try await open(url)

        // 1. The user's run of series 0 is going when the batch reaches it.
        let userLatch = BlockingLatch()
        defer { userLatch.release() }
        let userRun = Task { @MainActor in
            try await doc.analyze(series: 0, z: 0, preset: F.preset, progress: { p in
                if p.stage == .detectingPuncta { userLatch.block() }
            })
        }
        await waitUntil { userLatch.reached }
        XCTAssertTrue(userLatch.reached)
        let first = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1], policy: .middle, preset: F.preset), document: doc, maxConcurrent: 1))
        await first.wait()
        XCTAssertEqual(first.state, .finished)
        XCTAssertEqual(first.items.map(\.status), [.skipped, .done])
        XCTAssertEqual(first.items[0].note, .analysedSeparately)
        userLatch.release()
        let users = try await userRun.value
        XCTAssertEqual(users.z, 0, "the user's run was not cancelled")
        XCTAssertEqual(doc.analysis(for: 0), users)

        // 2. A newer run replaces the batch's run of series 2.
        let latch = BlockingLatch()
        defer { latch.release() }
        let second = BatchAnalysisJob(document: doc, spec: BatchAnalysisSpec(series: [2], policy: .middle,
                                                                              preset: F.preset))
        second.progressHook = { _, p in if p.stage == .detectingPuncta { latch.block() } }
        second.start()
        await waitUntil { latch.reached }
        let newer = try await doc.analyze(series: 2, z: 0, preset: F.preset)
        latch.release()
        await second.wait()
        XCTAssertEqual(second.state, .finished)
        XCTAssertEqual(second.items[0].status, .skipped, "superseded, not cancelled by the user")
        XCTAssertEqual(second.items[0].note, .analysedSeparately)
        XCTAssertEqual(doc.analysis(for: 2), newer)

        // 3. A threshold change while the batch's run is going: applied, and the series is flagged.
        let thresholdLatch = BlockingLatch()
        defer { thresholdLatch.release() }
        let third = BatchAnalysisJob(document: doc, spec: BatchAnalysisSpec(series: [1], policy: .middle,
                                                                             preset: F.preset))
        third.progressHook = { _, p in if p.stage == .detectingPuncta { thresholdLatch.block() } }
        third.start()
        await waitUntil { thresholdLatch.reached }
        var changed = F.preset.puncta
        changed.rThresh = 4
        _ = try doc.reclassify(series: 1, parameters: changed)
        thresholdLatch.release()
        await third.wait()
        XCTAssertEqual(third.items[0].status, .done)
        XCTAssertEqual(third.items[0].note, .parametersChanged)
        XCTAssertTrue(third.items[0].isFlagged)
        XCTAssertEqual(third.counts.warned, 1)
    }

    // MARK: - MCP

    private func texts(_ r: ToolResult) -> [String] {
        r.content.compactMap { c -> String? in if case .text(let s) = c { return s }; return nil }
    }

    private func json(_ r: ToolResult, _ index: Int) throws -> JSONValue {
        let t = texts(r)
        XCTAssertTrue(t.indices.contains(index), "no text content \(index) in \(t)")
        return try JSONValue(parsing: Data(t[index].utf8))
    }

    @MainActor
    private func openHost(_ url: URL) async throws -> (ViewerMCPHost, ViewerState, OpenDocument) {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("support"))
        store.save(F.preset)
        let host = ViewerMCPHost(viewer: viewer, analysisPresets: store)
        let opened = try await host.call(tool: "open_file", arguments: ["path": .string(url.path)])
        XCTAssertFalse(opened.isError, texts(opened).joined())
        let doc = try XCTUnwrap(viewer.documents.first)
        doc.analysisService = AnalysisService()
        return (host, viewer, doc)
    }

    @MainActor
    func testAnalyzeBatchOverMCP() async throws {
        let (host, viewer, doc) = try await openHost(try mixedFile())
        let started = try await host.call(tool: "analyze_batch", arguments: [
            "series": [0, 1, 2], "slice": "best_focus", "preset": .string(F.preset.name),
        ])
        XCTAssertFalse(started.isError, texts(started).joined())
        XCTAssertTrue(texts(started)[0].hasPrefix("Started analysis job"), texts(started)[0])
        XCTAssertTrue(texts(started)[0].contains("get_analysis"), "results are read with get_analysis")
        let id = try XCTUnwrap(try json(started, 1)["job"]?.stringValue)
        XCTAssertEqual(try json(started, 1)["items"]?.intValue, 3)

        // Progress while it runs, then the result.
        let running = try await host.call(tool: "get_job", arguments: ["job": .string(id)])
        XCTAssertEqual(try json(running, 1)["kind"]?.stringValue, "analysis")
        XCTAssertNotNil(try json(running, 1)["progress"]?.doubleValue)
        await viewer.jobs.analysisJob(id: id)?.wait()
        let done = try await host.call(tool: "get_job", arguments: ["job": .string(id)])
        let j = try json(done, 1)
        XCTAssertEqual(j["state"]?.stringValue, "finished")
        XCTAssertEqual(j["slice_policy"]?.stringValue, "best_focus")
        XCTAssertEqual(j["progress"]?.doubleValue, 1)
        XCTAssertEqual(j["done"]?.intValue, 2)
        XCTAssertEqual(j["skipped"]?.intValue, 1)
        XCTAssertTrue(j["results"]?.stringValue?.contains("get_analysis") ?? false)
        XCTAssertTrue(texts(done)[0].contains("get_analysis"), texts(done)[0])
        let items = try XCTUnwrap(j["items"]?.arrayValue)
        XCTAssertEqual(items.map { $0["status"]?.stringValue }, ["done", "done", "skipped"])
        XCTAssertEqual(items.map { $0["slice"]?.intValue }, [1, 2, nil], "the sharp slices; none for a refused series")
        XCTAssertGreaterThan(items[0]["cells"]?.intValue ?? 0, 0)
        XCTAssertNotNil(items[0]["yellow_red_ratio"])
        XCTAssertEqual(items[0]["warnings"]?.arrayValue?.count, 0)
        XCTAssertTrue(items[2]["error"]?.stringValue?.contains("nuclear") ?? false, "\(items[2])")
        XCTAssertNil(items[2]["cells"])
        let summary = try XCTUnwrap(j["summary"])
        XCTAssertEqual(summary["cells"]?.intValue, (items[0]["cells"]?.intValue ?? 0) + (items[1]["cells"]?.intValue ?? 0))

        // get_analysis has the series' cells on the slice the batch used.
        let analysis = try json(try await host.call(tool: "get_analysis", arguments: ["series": 1]), 0)
        XCTAssertEqual(analysis["slice"]?.intValue, 2)
        XCTAssertEqual(analysis["summary"]?["cells"]?.intValue, items[1]["cells"]?.intValue)

        // if_analysed "skip": an analysed series is kept as it is and reported as such.
        let before = doc.analysis(for: 0)
        let again = try await host.call(tool: "analyze_batch", arguments: [
            "series": [0, 1], "preset": .string(F.preset.name), "if_analysed": "skip",
        ])
        let againID = try XCTUnwrap(try json(again, 1)["job"]?.stringValue)
        await viewer.jobs.analysisJob(id: againID)?.wait()
        let kept = try json(try await host.call(tool: "get_job", arguments: ["job": .string(againID)]), 1)
        XCTAssertEqual(kept["kept"]?.intValue, 2)
        XCTAssertEqual(kept["items"]?[0]?["status"]?.stringValue, "kept")
        XCTAssertTrue(kept["items"]?[0]?["note"]?.stringValue?.contains("left as it is") ?? false, "\(kept)")
        XCTAssertEqual(doc.analysis(for: 0), before)

        let late = try await host.call(tool: "cancel_job", arguments: ["job": .string(id)])
        XCTAssertTrue(texts(late)[0].contains("had already finished"), texts(late)[0])
        let unknown = try await host.call(tool: "get_job", arguments: ["job": "job-nope"])
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(texts(unknown)[0].contains("no job with id"), texts(unknown)[0])
    }

    @MainActor
    func testAnalyzeBatchRefusalsAndCancel() async throws {
        let (host, viewer, doc) = try await openHost(try mixedFile())
        for args: JSONValue in [
            ["series": "some"], ["series": [-1]], ["series": [0.5]], ["slice": "top"], ["slice": 2],
            ["params": ["r_thresh": 0]], ["params": ["size": 1]], ["roles": ["red": -1]], ["cells": "drawn"],
            ["document": 0], ["nope": true], ["series": []], ["if_analysed": "maybe"],
            ["files": ["a.lif", "b.lif"]], ["document": [1, 2]],
        ] {
            do {
                let r = try await host.call(tool: "analyze_batch", arguments: args)
                XCTFail("expected -32602 for \(args), got \(texts(r))")
            } catch let e as MCPError {
                XCTAssertEqual(e.code, -32602, e.message)
            }
        }
        // Several documents in one call: a clear refusal (one document per batch in v1.1).
        do {
            _ = try await host.call(tool: "analyze_batch", arguments: ["documents": [1, 2]])
            XCTFail("expected a refusal")
        } catch let e as MCPError {
            XCTAssertTrue(e.message.contains("one open document"), e.message)
        }
        for (args, needle) in [(["series": [9]] as JSONValue, "doesn't exist"),
                               (["preset": "nope"], "nope"),
                               (["document": 42], "no open document")] {
            let r = try await host.call(tool: "analyze_batch", arguments: args)
            XCTAssertTrue(r.isError, "\(args): \(texts(r))")
            XCTAssertTrue(texts(r).joined().contains(needle), texts(r).joined())
        }

        // One batch per document; cancel_job stops it and keeps what finished.
        let gate = AsyncGate()
        let job = try XCTUnwrap(viewer.startBatchAnalysis(
            BatchAnalysisSpec(series: [0, 1], policy: .middle, preset: F.preset), document: doc, maxConcurrent: 1))
        job.itemHook = { series in if series == 1 { await gate.wait() } }
        await waitUntil { job.items[0].status == .done }
        let busy = try await host.call(tool: "analyze_batch", arguments: ["preset": .string(F.preset.name)])
        XCTAssertTrue(busy.isError)
        XCTAssertTrue(texts(busy)[0].contains("already running (job \(job.id))"), texts(busy)[0])
        let cancelled = try await host.call(tool: "cancel_job", arguments: ["job": .string(job.id)])
        XCTAssertTrue(texts(cancelled)[0].contains("is cancelled: 1 series were analysed"), texts(cancelled)[0])
        await gate.open()
        await job.wait()
        let j = try json(try await host.call(tool: "get_job", arguments: ["job": .string(job.id)]), 1)
        XCTAssertEqual(j["state"]?.stringValue, "cancelled")
        XCTAssertEqual(j["items"]?.arrayValue?.map { $0["status"]?.stringValue }, ["done", "cancelled"])
        XCTAssertNotNil(doc.analysis(for: 0))
        XCTAssertNil(doc.analysis(for: 1))

        // Roles override every series: series 2 (no stain) gets the "one channel" problem instead.
        let roles = try await host.call(tool: "analyze_batch", arguments: [
            "series": [2], "preset": .string(F.preset.name), "roles": ["nuclei": 0, "red": 1, "green": 0],
        ])
        let rolesID = try XCTUnwrap(try json(roles, 1)["job"]?.stringValue)
        await viewer.jobs.analysisJob(id: rolesID)?.wait()
        let r = try json(try await host.call(tool: "get_job", arguments: ["job": .string(rolesID)]), 1)
        XCTAssertEqual(r["items"]?[0]?["status"]?.stringValue, "failed")
        XCTAssertTrue(r["items"]?[0]?["error"]?.stringValue?.contains("channel") ?? false, "\(r)")
    }
}

/// An async gate: `wait()` suspends until `open()`.
actor AsyncGate {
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

/// Blocks a worker thread (an analysis run or best-focus scoring) until `release()`; `reached` tells the main actor
/// that it got there.
final class BlockingLatch: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var isReached = false
    private var isReleased = false

    var reached: Bool {
        lock.lock(); defer { lock.unlock() }
        return isReached
    }

    func block() {
        lock.lock()
        isReached = true
        let released = isReleased
        lock.unlock()
        if !released { semaphore.wait() }
    }

    func release() {
        lock.lock()
        let wasReleased = isReleased
        isReleased = true
        lock.unlock()
        if !wasReleased { semaphore.signal() }
    }
}

/// The progress stages each series reported (from worker threads).
final class StageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(Int, AnalysisProgress.Stage)] = []

    func append(_ series: Int, _ stage: AnalysisProgress.Stage) {
        lock.lock(); defer { lock.unlock() }
        log.append((series, stage))
    }

    func stages(for series: Int) -> [AnalysisProgress.Stage] {
        lock.lock(); defer { lock.unlock() }
        return log.filter { $0.0 == series }.map(\.1)
    }
}
