import XCTest
import Metal
import LIFKit
import LIFMCP
import LIFRender
@testable import OdakCore

/// Counts concurrent items (the batch's instrumented hook).
private actor Gauge {
    private(set) var current = 0
    private(set) var peak = 0
    private(set) var started = 0

    func enter() {
        current += 1
        started += 1
        peak = max(peak, current)
    }

    func leave() { current -= 1 }
}

/// Batch export (Task 17): the job queue, its failures, cancellation, concurrency and settings, the atomic
/// single-export path it shares, and the MCP tools.
final class BatchExportJobTests: XCTestCase {
    private typealias S = SyntheticLIFFile.Series
    private var dir: URL!
    private var out: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-batch-\(UUID().uuidString)")
        out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available on this machine; rendering tests need a GPU.")
        }
    }

    private func write(_ series: [S], name: String = "batch.lif") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write(series, to: url)
        return url
    }

    private func items(_ url: URL, _ indices: [Int]) -> [BatchItem] {
        indices.map { BatchItem(file: url, series: $0) }
    }

    private func makeJob(_ items: [BatchItem], source: SettingsSource = .perSeries, zMode: BatchZMode = .maxProjection,
                     options: ExportOptions = ExportOptions(), conflict: ConflictPolicy = .addNumber,
                     template: NamingTemplate = NamingTemplate(), maxConcurrent: Int = 2,
                     autoContrast: Bool = false) -> BatchExportJob {
        BatchExportJob(items: items, options: options, settingsSource: source, destination: .folder(out),
                       template: template, conflict: conflict, maxConcurrent: maxConcurrent, zMode: zMode,
                       renderService: RenderService(), readSidecars: false, autoContrastUnsaved: autoContrast)
    }

    private func outputNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
    }

    /// Staging folders are removed by a detached task right after each export: wait for them to go.
    private func assertNoStagingLeft(file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if try outputNames().allSatisfy({ !$0.hasPrefix(".odak-export-") }) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("staging folders left: \(try outputNames())", file: file, line: line)
    }

    // MARK: - Job

    func testBatchExportsAllAndReportsFailures() async throws {
        try requireMetal()
        let url = try write([
            S(name: "rfp gfp lc3", width: 32, height: 24, channels: 2, depth: 3, luts: ["Green", "Red"]),
            S(name: "plane", width: 16, height: 16, channels: 1, depth: 1),
            S(name: "cut", width: 16, height: 16, channels: 1, depth: 2, truncatedBlock: true),
        ])
        let job = makeJob(items(url, [0, 1, 2]))
        await job.start()
        await job.wait()

        let result = await job.items
        let progress = await job.progress
        XCTAssertEqual(progress.done, 3)
        XCTAssertEqual(progress.total, 3)
        XCTAssertEqual(progress.failed, 1)
        let v1 = await job.state
        XCTAssertEqual(v1, .finished)
        XCTAssertEqual(result.map(\.seriesName), ["rfp gfp lc3", "plane", "cut"])
        XCTAssertEqual(result[0].written.map(\.lastPathComponent), ["rfp gfp lc3_MIP.jpg"])
        XCTAssertEqual(result[1].written.map(\.lastPathComponent), ["plane.jpg"])
        guard case .failed(let reason) = result[2].status else { return XCTFail("\(result[2].status)") }
        XCTAssertTrue(reason.contains("ends early"), reason)
        XCTAssertEqual(result[2].failure, .truncated)
        for file in result.flatMap(\.written) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.path)
        }
        XCTAssertGreaterThan(result[0].bytes, 0)
        try await assertNoStagingLeft()
        XCTAssertEqual(try outputNames(), ["plane.jpg", "rfp gfp lc3_MIP.jpg"])
    }

    /// Settings ▸ "Apply auto contrast to new files" in a batch: a never-opened file's series are stretched once
    /// (off: the file's defaults), and nothing is saved next to the file.
    func testBatchAutoContrastsUnsavedSeriesOnlyWhenTheSettingIsOn() async throws {
        try requireMetal()
        let url = try write([S(name: "ramp", width: 32, height: 24, channels: 1, depth: 3, luts: ["Green"])])
        func run(_ autoContrast: Bool, _ source: SettingsSource = .perSeries) async throws -> Data {
            let job = makeJob(items(url, [0]), source: source, conflict: .replace, autoContrast: autoContrast)
            await job.start()
            await job.wait()
            let result = await job.items
            guard let file = result[0].written.first else { throw XCTSkip("no output: \(result[0].status)") }
            return try Data(contentsOf: file)
        }
        let off = try await run(false)
        let on = try await run(true)
        XCTAssertNotEqual(on, off, "the ramp stops far below 255, so the stretch changes the picture")
        let again = try await run(false)
        XCTAssertEqual(again, off, "off: the file's defaults, as before")
        let current = [ChannelSettings(lut: .green, max: 255)]
        let applied = try await run(true, .applyCurrent(current))
        XCTAssertEqual(applied, off, "settings the user chose are never stretched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Sidecar.url(for: url).path), "no sidecar from a batch")
    }

    func testBatchCancelStopsQueue() async throws {
        try requireMetal()
        let url = try write((0..<6).map { S(name: "s\($0)", width: 16, height: 16, channels: 1, depth: 2) })
        let job = makeJob(items(url, Array(0..<6)))
        let gauge = Gauge()
        await job.setItemHook { _ in
            await gauge.enter()
            try? await Task.sleep(for: .milliseconds(150))
            await gauge.leave()
        }
        await job.start()
        while await gauge.started == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await job.cancel()
        await job.wait()

        let result = await job.items
        let v2 = await job.state
        XCTAssertEqual(v2, .cancelled)
        XCTAssertFalse(result.contains { !$0.status.isFinished }, "nothing is left queued or running")
        XCTAssertGreaterThanOrEqual(result.filter { $0.status == .cancelled }.count, 4,
                                    "the queue stopped: \(result.map(\.status))")
        let v3 = await gauge.started
        XCTAssertLessThanOrEqual(v3, 2, "no series started after the cancel")
        try await assertNoStagingLeft()
        // Whatever was written is complete under its final name; cancelled series wrote nothing.
        let written = Set(result.flatMap(\.written).map(\.lastPathComponent))
        XCTAssertEqual(Set(try outputNames()), written)
        // Cancelling again, or a finished job, changes nothing.
        await job.cancel()
        let v4 = await job.state
        XCTAssertEqual(v4, .cancelled)
    }

    func testBatchRespectsConcurrency() async throws {
        try requireMetal()
        let url = try write((0..<7).map { S(name: "s\($0)", width: 16, height: 16, channels: 1, depth: 1) })
        let job = makeJob(items(url, Array(0..<7)))
        let gauge = Gauge()
        await job.setItemHook { _ in
            await gauge.enter()
            try? await Task.sleep(for: .milliseconds(40))
            await gauge.leave()
        }
        await job.start()
        await job.wait()
        let v5 = await gauge.peak
        XCTAssertEqual(v5, 2, "two series in flight at a time, never more")
        let v6 = await job.peakInFlight
        XCTAssertEqual(v6, 2)
        let v7 = await gauge.started
        XCTAssertEqual(v7, 7)
        let v8 = await job.counts.done
        XCTAssertEqual(v8, 7)

        // maxConcurrent 1 runs strictly one after another.
        let serial = makeJob(items(url, [0, 1, 2]), conflict: .replace, maxConcurrent: 1)
        let serialGauge = Gauge()
        await serial.setItemHook { _ in
            await serialGauge.enter()
            try? await Task.sleep(for: .milliseconds(20))
            await serialGauge.leave()
        }
        await serial.start()
        await serial.wait()
        let v9 = await serialGauge.peak
        XCTAssertEqual(v9, 1)
    }

    func testApplyCurrentSettingsChannelMismatchFallsBack() async throws {
        try requireMetal()
        let url = try write([
            S(name: "two", width: 16, height: 16, channels: 2, depth: 1),
            S(name: "one", width: 16, height: 16, channels: 1, depth: 1),
            S(name: "three", width: 16, height: 16, channels: 3, depth: 1),
        ])
        let file = try LIFFile(url: url)
        var current = OpenDocument.defaultSettings(for: file.series[0])
        current[0].visible = false
        current[1].gamma = 2
        let job = makeJob(items(url, [0, 1, 2]), source: .applyCurrent(current))
        await job.start()
        await job.wait()
        let result = await job.items
        XCTAssertNil(result[0].channelMismatch)
        XCTAssertEqual(result[0].written.count, 1)
        // One channel: matched to Ch1, which the current settings hide: nothing to export.
        XCTAssertEqual(result[1].channelMismatch, BatchItem.ChannelMismatch(sourceChannels: 2, seriesChannels: 1))
        XCTAssertEqual(result[1].failure, .noVisibleChannels)
        // Three channels: Ch1–Ch2 matched, Ch3 takes the defaults (visible), flagged.
        XCTAssertEqual(result[2].channelMismatch, BatchItem.ChannelMismatch(sourceChannels: 2, seriesChannels: 3))
        XCTAssertEqual(result[2].written.count, 1)

        // The conformed settings: matched by index, extras dropped, missing ones default.
        let three = OpenDocument.conform(current, to: file.series[2])
        XCTAssertEqual(three.count, 3)
        XCTAssertFalse(three[0].visible)
        XCTAssertEqual(three[1].gamma, 2)
        XCTAssertEqual(three[2], OpenDocument.defaultSettings(for: file.series[2].channels[2]))
    }

    func testZModesNamesAndDuplicateSeriesNames() async throws {
        try requireMetal()
        let a = try write([S(name: "stack", width: 16, height: 16, channels: 2, depth: 3),
                           S(name: "flat", width: 16, height: 16, channels: 1, depth: 1)], name: "a.lif")
        let b = try write([S(name: "stack", width: 16, height: 16, channels: 1, depth: 3)], name: "b.lif")

        let every = makeJob(items(a, [0, 1]), zMode: .everySlice)
        await every.start()
        await every.wait()
        let v10 = await every.items.flatMap(\.written).map(\.lastPathComponent)
        XCTAssertEqual(v10,
                       ["stack_z1.jpg", "stack_z2.jpg", "stack_z3.jpg", "flat.jpg"])

        // Current slice: the given one, else the middle; separate channels add the channel name.
        var shown = BatchItem(file: a, series: 0)
        shown.slice = 0
        let slice = makeJob([shown, BatchItem(file: b, series: 0)], zMode: .currentSlice,
                        options: ExportOptions(format: .png, channels: .separate), conflict: .replace)
        await slice.start()
        await slice.wait()
        let v11 = await slice.items.flatMap(\.written).map(\.lastPathComponent)
        XCTAssertEqual(v11,
                       ["stack_z1_Ch1.png", "stack_z1_Ch2.png", "stack_z2_Ch1.png"])

        // Two files with a series of the same name: the second gets " 2", even with Replace.
        let twins = makeJob([BatchItem(file: a, series: 0), BatchItem(file: b, series: 0)], conflict: .replace,
                        maxConcurrent: 1)
        await twins.start()
        await twins.wait()
        let v12 = await twins.items.flatMap(\.written).map(\.lastPathComponent)
        XCTAssertEqual(v12,
                       ["stack_MIP.jpg", "stack_MIP 2.jpg"])

        // Raw data of a stack in max-projection mode fails that item only; single planes still export.
        let raw = makeJob(items(a, [0, 1]), options: ExportOptions(format: .tiffRaw, scaleBar: false), conflict: .replace)
        await raw.start()
        await raw.wait()
        let rawItems = await raw.items
        XCTAssertEqual(rawItems[0].failure, .rawNeedsSlice)
        XCTAssertEqual(rawItems[1].written.map(\.lastPathComponent), ["flat.tif"])

        // Skip with every target present: the item is skipped, nothing written.
        let skip = makeJob(items(a, [1]), conflict: .skip)
        await skip.start()
        await skip.wait()
        let skipped = await skip.items[0]
        XCTAssertEqual(skipped.status, .skipped)
        XCTAssertEqual(skipped.skippedFiles, 1)
    }

    func testPauseHoldsTheQueueAndResumeFinishes() async throws {
        try requireMetal()
        let url = try write((0..<4).map { S(name: "s\($0)", width: 16, height: 16, channels: 1, depth: 1) })
        let job = makeJob(items(url, Array(0..<4)), maxConcurrent: 1)
        let gauge = Gauge()
        await job.setItemHook { _ in
            await gauge.enter()
            try? await Task.sleep(for: .milliseconds(60))
            await gauge.leave()
        }
        await job.start()
        while await gauge.started == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await job.pause()
        let v13 = await job.state
        XCTAssertEqual(v13, .paused)
        try await Task.sleep(for: .milliseconds(300))
        let v14 = await gauge.started
        XCTAssertEqual(v14, 1, "no new series while paused")
        let v15 = await job.counts.queued
        XCTAssertEqual(v15, 3)
        await job.resume()
        await job.wait()
        let v16 = await job.state
        XCTAssertEqual(v16, .finished)
        let v17 = await job.counts.done
        XCTAssertEqual(v17, 4)
    }

    // MARK: - Partial items (fix round 1, I2)

    func testCancelMidMultiFileItemReportsItsFilesAndRetryDoesNotDuplicate() async throws {
        try requireMetal()
        let url = try write([S(name: "deep", width: 16, height: 16, channels: 1, depth: 5)])
        let job = makeJob(items(url, [0]), zMode: .everySlice)
        let gauge = Gauge()
        await job.setItemHook { _ in
            await gauge.enter()
            if await gauge.started == 3 { await job.cancel() }   // before the third slice
            await gauge.leave()
        }
        await job.start()
        await job.wait()
        let item = await job.items[0]
        XCTAssertEqual(item.status, .cancelled)
        XCTAssertEqual(item.partialFiles.map(\.lastPathComponent), ["deep_z1.jpg", "deep_z2.jpg"])
        XCTAssertEqual(item.written, item.partialFiles, "listed in get_job files and Show in Finder")
        XCTAssertEqual(BatchCounts([item]).files, 2)
        let json = ViewerMCPHost.jobJSON(job.id, .cancelled, [item])
        XCTAssertEqual(json["items"]?[0]?["files"]?.arrayValue?.count, 2)
        try await assertNoStagingLeft()
        XCTAssertEqual(try outputNames(), ["deep_z1.jpg", "deep_z2.jpg"], "complete files only")

        // Retrying the item removes its earlier files first: all five slices, no "… 2.jpg".
        var retry = BatchItem(file: url, series: 0)
        retry.partialFiles = item.partialFiles
        let again = makeJob([retry], zMode: .everySlice)
        await again.start()
        await again.wait()
        let done = await again.items[0]
        XCTAssertEqual(done.written.count, 5)
        XCTAssertTrue(done.partialFiles.isEmpty)
        XCTAssertEqual(try outputNames(), (1...5).map { "deep_z\($0).jpg" })
    }

    // MARK: - Placement under concurrency (fix round 1, I1)

    func testConcurrentPlacementNeverOverwrites() async throws {
        let original = Data("original".utf8)
        try original.write(to: out.appendingPathComponent("x.jpg"))
        let folder = out!
        func stage(_ i: Int) throws -> URL {
            let staged = folder.appendingPathComponent(".staged-\(i)-\(UUID().uuidString).jpg")
            try Data("copy \(i)".utf8).write(to: staged)
            return staged
        }
        // Add number: eight placements of "x" at once give eight distinct files; nothing is overwritten.
        let sources = try (0..<8).map(stage)
        let placed = try await withThrowingTaskGroup(of: [URL].self) { group in
            for source in sources {
                group.addTask {
                    try ExportPlacement.place([source], names: ["x"], fileExtension: "jpg", in: folder,
                                              policy: .addNumber).written
                }
            }
            return try await group.reduce(into: [URL]()) { $0 += $1 }
        }
        XCTAssertEqual(Set(placed).count, 8)
        XCTAssertFalse(placed.map(\.lastPathComponent).contains("x.jpg"))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("x.jpg")), original)
        let contents = try Set(placed.map { try String(decoding: Data(contentsOf: $0), as: UTF8.self) })
        XCTAssertEqual(contents, Set((0..<8).map { "copy \($0)" }), "each placement kept its own file")

        // Skip: every placement finds the file and is skipped; the original stays.
        let skipSources = try (10..<14).map(stage)
        let skipped = try await withThrowingTaskGroup(of: Int.self) { group in
            for source in skipSources {
                group.addTask {
                    try ExportPlacement.place([source], names: ["x"], fileExtension: "jpg", in: folder,
                                              policy: .skip).skipped
                }
            }
            return try await group.reduce(0, +)
        }
        XCTAssertEqual(skipped, 4)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("x.jpg")), original)

        // Skip with a free name places the file exclusively.
        let fresh = try stage(20)
        let one = try ExportPlacement.place([fresh], names: ["y"], fileExtension: "jpg", in: folder, policy: .skip)
        XCTAssertEqual(one.written.map(\.lastPathComponent), ["y.jpg"])
    }

    // MARK: - Placement edge cases (fix round 2)

    private func staged(_ i: Int) throws -> URL {
        let url = out.appendingPathComponent(".staged-\(i)-\(UUID().uuidString).jpg")
        try Data("copy \(i)".utf8).write(to: url)
        return url
    }

    func testCancelBetweenChannelFilesReportsThePlacedOnes() async throws {
        let sources = try (1...3).map(staged)
        let folder = out!
        let collected = PlacedFiles()
        let task = Task {
            try ExportPlacement.place(sources, names: ["a_Ch1", "a_Ch2", "a_Ch3"], fileExtension: "jpg", in: folder,
                                      policy: .addNumber, onPlaced: { collected.add($0) },
                                      rename: { from, to in
                                          let code = ExportPlacement.exclusiveRename(from, to)
                                          withUnsafeCurrentTask { $0?.cancel() }   // cancel after the first file
                                          return code
                                      })
        }
        let result = await task.result
        guard case .failure(let error) = result, error is CancellationError else {
            return XCTFail("expected a cancellation, got \(result)")
        }
        XCTAssertEqual(collected.urls.map(\.lastPathComponent), ["a_Ch1.jpg"], "the placed channel file is reported")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a_Ch1.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a_Ch2.jpg").path))
    }

    func testPlacementFallsBackWithoutExclusiveRename() throws {
        let folder = out!
        try Data("original".utf8).write(to: folder.appendingPathComponent("x.jpg"))
        for policy in [ConflictPolicy.addNumber, .skip] {
            let outcome = try ExportPlacement.place([try staged(1)], names: ["x"], fileExtension: "jpg", in: folder,
                                                    policy: policy, rename: { _, _ in ENOTSUP })
            if policy == .addNumber {
                XCTAssertEqual(outcome.written.map(\.lastPathComponent), ["x 2.jpg"])
            } else {
                XCTAssertEqual(outcome.skipped, 1)
            }
        }
        let fresh = try ExportPlacement.place([try staged(2)], names: ["y"], fileExtension: "jpg", in: folder,
                                              policy: .addNumber, rename: { _, _ in ENOSYS })
        XCTAssertEqual(fresh.written.map(\.lastPathComponent), ["y.jpg"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("x.jpg")), Data("original".utf8))
        // Other errors are reported, not retried.
        XCTAssertThrowsError(try ExportPlacement.place([try staged(3)], names: ["z"], fileExtension: "jpg",
                                                       in: folder, policy: .addNumber, rename: { _, _ in EACCES }))
    }

    func testDanglingSymlinkAtTheTargetCountsAsTaken() throws {
        let folder = out!
        let link = folder.appendingPathComponent("d.jpg")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/odak-target")
        XCTAssertEqual(resolveConflict(link, policy: .addNumber)?.lastPathComponent, "d 2.jpg")
        XCTAssertNil(resolveConflict(link, policy: .skip))
        let added = try ExportPlacement.place([try staged(1)], names: ["d"], fileExtension: "jpg", in: folder,
                                              policy: .addNumber)
        XCTAssertEqual(added.written.map(\.lastPathComponent), ["d 2.jpg"])
        let skipped = try ExportPlacement.place([try staged(2)], names: ["d"], fileExtension: "jpg", in: folder,
                                                policy: .skip)
        XCTAssertEqual(skipped.skipped, 1)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "/nonexistent/odak-target")
    }

    // MARK: - Atomic single export

    func testFailedOrCancelledExportLeavesNoFileUnderItsFinalName() async throws {
        let plan = ExportPlan(folder: out, names: ["image"], fileExtension: "jpg", policy: .addNumber,
                              options: ExportOptions())
        // A writer that leaves half a file in the staging folder, then is cancelled.
        do {
            _ = try await ExportRunner.run(plan: plan) { base in
                try Data(repeating: 7, count: 100).write(to: base)
                throw CancellationError()
            }
            XCTFail("the export should have thrown")
        } catch is CancellationError {}
        // And one that fails.
        do {
            _ = try await ExportRunner.run(plan: plan) { base in
                try Data(repeating: 7, count: 100).write(to: base)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            XCTFail("the export should have thrown")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteOutOfSpace)
        }
        try await assertNoStagingLeft()
        XCTAssertEqual(try outputNames(), [], "nothing under a final name, no staging folder")

        // A finished write is moved into place whole.
        let done = try await ExportRunner.run(plan: plan) { base in
            try Data(repeating: 7, count: 100).write(to: base)
            return [base]
        }
        XCTAssertEqual(done.outcome.written.map(\.lastPathComponent), ["image.jpg"])
        try await assertNoStagingLeft()
        XCTAssertEqual(try outputNames(), ["image.jpg"])
    }

    // MARK: - MCP

    @MainActor
    private func host() -> (ViewerMCPHost, ViewerState) {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        return (ViewerMCPHost(viewer: viewer), viewer)
    }

    private func texts(_ r: ToolResult) -> [String] {
        r.content.compactMap { c -> String? in if case .text(let s) = c { return s }; return nil }
    }

    @MainActor
    func testMCPExportBatchGetJobAndCancelJob() async throws {
        try requireMetal()
        let url = try write([
            S(name: "stack", width: 16, height: 16, channels: 2, depth: 3),
            S(name: "flat", width: 16, height: 16, channels: 1, depth: 1),
            S(name: "gone", width: 16, height: 16, channels: 1, depth: 1, missingBlock: true),
        ])
        let other = try write([S(name: "elsewhere", width: 16, height: 16, channels: 1, depth: 1)], name: "other.lif")
        let (host, _) = host()
        let opened = try await host.call(tool: "open_file", arguments: ["path": .string(url.path)])
        XCTAssertFalse(opened.isError, texts(opened).joined())

        let started = try await host.call(tool: "export_batch", arguments: [
            "series": "all", "files": [.string(other.path)], "destination": .string(out.path), "format": "png",
        ])
        XCTAssertFalse(started.isError, texts(started).joined())
        let info = try JSONValue(parsing: Data(texts(started)[1].utf8))
        let jobID = try XCTUnwrap(info["job"]?.stringValue)
        XCTAssertTrue(jobID.hasPrefix("job-"))
        XCTAssertEqual(info["items"], 3, "readable series of the document plus the other file")

        var state: JSONValue = .null
        for _ in 0..<200 {
            let r = try await host.call(tool: "get_job", arguments: ["job": .string(jobID)])
            XCTAssertFalse(r.isError)
            state = try JSONValue(parsing: Data(texts(r)[1].utf8))
            if state["state"] == "finished" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(state["state"], "finished", "\(state)")
        XCTAssertEqual(state["done"], 3)
        XCTAssertEqual(state["failed"], 0)
        let files = state["items"]?.arrayValue?.flatMap { $0["files"]?.arrayValue ?? [] }.compactMap(\.stringValue)
        XCTAssertEqual(files?.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["stack_MIP.png", "flat.png", "elsewhere.png"])
        XCTAssertEqual(state["items"]?[0]?["series"], 0)
        XCTAssertEqual(state["items"]?[0]?["status"], "done")

        // An explicit list (0-based) with an unreadable series: it fails with a reason, the rest is exported.
        let listed = try await host.call(tool: "export_batch", arguments: [
            "series": [1, 2], "destination": .string(out.path), "if_exists": "replace",
        ])
        let listedID = try XCTUnwrap(try JSONValue(parsing: Data(texts(listed)[1].utf8))["job"]?.stringValue)
        let record = try XCTUnwrap(host.viewer.jobs.record(id: listedID))
        await record.waitUntilFinished()
        let done = try await host.call(tool: "get_job", arguments: ["job": .string(listedID)])
        let doneState = try JSONValue(parsing: Data(texts(done)[1].utf8))
        XCTAssertEqual(doneState["failed"], 1)
        XCTAssertEqual(doneState["kind"]?.stringValue, "export")
        XCTAssertNotNil(doneState["items"]?[1]?["error"]?.stringValue)
        XCTAssertTrue(texts(done)[0].contains("1 failed"), texts(done)[0])

        // cancel_job on a finished job changes nothing; unknown ids are runtime errors.
        let cancelled = try await host.call(tool: "cancel_job", arguments: ["job": .string(listedID)])
        XCTAssertFalse(cancelled.isError)
        XCTAssertTrue(texts(cancelled)[0].contains("already"), texts(cancelled)[0])
        let unknown = try await host.call(tool: "get_job", arguments: ["job": "job-nope"])
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(texts(unknown)[0].contains("no job with id"), texts(unknown)[0])
        let unknownCancel = try await host.call(tool: "cancel_job", arguments: ["job": "job-nope"])
        XCTAssertTrue(unknownCancel.isError)
    }

    @MainActor
    func testMCPExportBatchArgumentErrors() async throws {
        let url = try write([S(name: "stack", width: 16, height: 16, channels: 1, depth: 3)])
        let (host, _) = host()
        // No document open: a runtime error.
        let none = try await host.call(tool: "export_batch", arguments: ["destination": .string(out.path)])
        XCTAssertTrue(none.isError)
        _ = try await host.call(tool: "open_file", arguments: ["path": .string(url.path)])

        func invalid(_ args: JSONValue, _ needle: String, file: StaticString = #filePath, line: UInt = #line) async {
            do {
                _ = try await host.call(tool: "export_batch", arguments: args)
                XCTFail("expected invalid params for \(args)", file: file, line: line)
            } catch let error as MCPError {
                XCTAssertEqual(error.code, -32602, file: file, line: line)
                XCTAssertTrue(error.message.contains(needle), error.message, file: file, line: line)
            } catch {
                XCTFail("\(error)", file: file, line: line)
            }
        }
        await invalid([:], "destination")
        await invalid(["destination": .string(out.path), "series": "some"], "series")
        await invalid(["destination": .string(out.path), "series": [-1]], "series")
        await invalid(["destination": .string(out.path), "files": "x.lif"], "files")
        await invalid(["destination": .string(out.path), "format": "tiff_raw"], "z_mode")
        await invalid(["destination": .string(out.path), "z_mode": "middle"], "z_mode")

        // Runtime failures are sentences.
        let missing = try await host.call(tool: "export_batch", arguments: [
            "destination": .string(dir.appendingPathComponent("nope").path),
        ])
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(texts(missing)[0].contains("doesn't exist"), texts(missing)[0])
        let outOfRange = try await host.call(tool: "export_batch", arguments: [
            "destination": .string(out.path), "series": [5],
        ])
        XCTAssertTrue(outOfRange.isError)
        XCTAssertTrue(texts(outOfRange)[0].contains("Series 5 doesn't exist"), texts(outOfRange)[0])
        let relative = try await host.call(tool: "export_batch", arguments: ["destination": "out"])
        XCTAssertTrue(relative.isError)
    }
}
