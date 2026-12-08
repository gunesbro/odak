import Foundation
import LIFKit
import LIFAnalysis

// Batch analysis (v1.1 Task D4): many series of an open document analysed in the background, each on the slice
// its slice policy picks, through `OpenDocument.analyze` (so `AnalysisService`, latest wins, sidecar and undo
// behave exactly as for one series). Used by the Analyze tab in multi-select and MCP `analyze_batch`; followed
// with `get_job` / `cancel_job` like a batch export.

/// Everything a batch analysis needs, taken on the main actor when it starts.
public struct BatchAnalysisSpec: Sendable, Equatable {
    /// Series indices of the document, in the order they run.
    public var series: [Int]
    public var policy: SlicePolicy
    public var preset: AnalysisPreset
    /// Parameters instead of the preset's (nil: the preset's).
    public var parameters: PunctaParameters?
    /// Roles per series instead of the preset's or guessed ones (series not listed: `resolvedRoles`).
    public var roles: [Int: ChannelRoles]
    /// `.nuclei`: cells from the nuclear channel; `.existing`: count again in each series' current cells.
    public var cells: AnalysisCellSource

    public init(series: [Int], policy: SlicePolicy, preset: AnalysisPreset, parameters: PunctaParameters? = nil,
                roles: [Int: ChannelRoles] = [:], cells: AnalysisCellSource = .nuclei) {
        self.series = series
        self.policy = policy
        self.preset = preset
        self.parameters = parameters
        self.roles = roles
        self.cells = cells
    }
}

/// One series of a batch analysis and what happened to it.
public struct BatchAnalysisItem: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case queued, running, done
        /// Nothing could be counted, by the nature of the series (no nuclear channel, no nuclei found, no cells
        /// to count again): the user marks cells by hand.
        case skipped
        /// The analysis was refused or reading failed.
        case failed
        /// The batch was cancelled before or while this series ran; nothing of it was kept.
        case cancelled

        public var isFinished: Bool { self != .queued && self != .running }
    }

    /// The series index (unique within a batch).
    public var id: Int { series }
    public let series: Int
    public let seriesName: String
    /// The slice analysed, 0-based (nil until chosen: best focus is chosen when the series' turn comes).
    public var slice: Int?
    public var status: Status = .queued
    /// Where a running series is.
    public var progress: AnalysisProgress?
    /// Why it was skipped or failed (the UI words it); `message` is the English sentence agents read.
    public var error: AnalysisError?
    public var message: String?
    public var cells = 0
    public var yellow = 0
    public var red = 0
    public var black = 0
    /// Warnings of its analysis (saturation, focus, no puncta).
    public var warnings: [AnalysisWarning] = []

    public init(series: Int, seriesName: String, slice: Int? = nil) {
        self.series = series
        self.seriesName = seriesName
        self.slice = slice
    }
}

/// Counts over a batch analysis' items.
public struct BatchAnalysisCounts: Equatable, Sendable {
    public var total = 0, queued = 0, running = 0, done = 0, skipped = 0, failed = 0, cancelled = 0
    /// Done series with a warning.
    public var warned = 0
    public var cells = 0, yellow = 0, red = 0, black = 0

    public init(_ items: [BatchAnalysisItem]) {
        total = items.count
        for item in items {
            switch item.status {
            case .queued: queued += 1
            case .running: running += 1
            case .done: done += 1
            case .skipped: skipped += 1
            case .failed: failed += 1
            case .cancelled: cancelled += 1
            }
            guard item.status == .done else { continue }
            if !item.warnings.isEmpty { warned += 1 }
            cells += item.cells
            yellow += item.yellow
            red += item.red
            black += item.black
        }
    }

    /// Items that reached an end state.
    public var finished: Int { total - queued - running }
}

/// A background analysis of many series of one open document. At most `maxConcurrent` series run at once (each
/// run holds a few image-sized planes only while it runs). Every finished series is stored and saved at once, as
/// an analysis made in the Analyze tab; cancelling stops the running series (their runs store nothing) and the
/// queued ones never start. A series that can't be analysed is reported in its item; the batch goes on.
@MainActor
public final class BatchAnalysisJob: ObservableObject, Identifiable {
    public typealias State = BatchExportJob.State

    public nonisolated let id: String
    public let spec: BatchAnalysisSpec
    public let documentID: DocumentID
    public let fileURL: URL
    public let maxConcurrent: Int
    @Published public private(set) var items: [BatchAnalysisItem]
    @Published public private(set) var state: State = .idle
    @Published public private(set) var finishedAt: Date?
    public private(set) var startedAt: Date?

    private weak var document: OpenDocument?
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Most series ever in flight at once (tests).
    private(set) var peakInFlight = 0
    /// Test hook: awaited when a series starts, before its slice is chosen.
    var itemHook: (@MainActor (Int) async -> Void)?
    /// Called once when the job ends (the job center republishes, so views listing running jobs update).
    var onFinish: (@MainActor () -> Void)?

    public init(document: OpenDocument, spec: BatchAnalysisSpec, maxConcurrent: Int = 2,
                id: String = BatchExportJob.makeID()) {
        self.id = id
        self.spec = spec
        self.document = document
        documentID = document.id
        fileURL = document.file.url
        self.maxConcurrent = max(1, maxConcurrent)
        let series = document.file.series
        items = spec.series.map { index in
            var item = BatchAnalysisItem(series: index, seriesName: series.indices.contains(index) ? series[index].name : "")
            item.slice = document.plannedSlice(spec.policy, series: index)
            return item
        }
    }

    public var counts: BatchAnalysisCounts { BatchAnalysisCounts(items) }
    public var isFinished: Bool { finishedAt != nil }

    /// Finished series plus the running ones' progress, as a fraction of all (0…1).
    public var fraction: Double {
        guard !items.isEmpty else { return 1 }
        let partial = items.reduce(0.0) { sum, item in
            sum + (item.status.isFinished ? 1 : item.status == .running ? (item.progress?.fraction ?? 0) : 0)
        }
        return min(1, partial / Double(items.count))
    }

    /// Seconds left, from the time per finished series; nil before the first one finishes.
    public func secondsLeft(now: Date = Date()) -> Double? {
        let c = counts
        guard let startedAt, c.finished > 0, c.finished < c.total, !isFinished else { return nil }
        return now.timeIntervalSince(startedAt) / Double(c.finished) * Double(c.total - c.finished)
    }

    // MARK: Control

    public func start() {
        guard state == .idle else { return }
        state = .running
        startedAt = Date()
        advance()
    }

    /// Starts no new series; the running ones finish.
    public func pause() {
        guard state == .running else { return }
        state = .paused
    }

    public func resume() {
        guard state == .paused else { return }
        state = .running
        advance()
    }

    /// Stops: queued series become cancelled, running ones are cancelled at once (nothing of them is stored).
    public func cancel() {
        guard state == .idle || state == .running || state == .paused else { return }
        state = .cancelled
        for i in items.indices where items[i].status == .queued { items[i].status = .cancelled }
        for task in tasks.values { task.cancel() }
        advance()
    }

    /// Returns when the job has ended (finished, or cancelled and its running series stopped).
    public func wait() async {
        if isFinished { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    // MARK: Scheduling

    private func advance() {
        if state == .running {
            if document == nil || document?.isClosed == true {
                cancel()
                return
            }
            while tasks.count < maxConcurrent, let i = items.firstIndex(where: { $0.status == .queued }) {
                items[i].status = .running
                let series = items[i].series
                tasks[series] = Task { await self.process(series) }
                peakInFlight = max(peakInFlight, tasks.count)
            }
        }
        let nothingLeft = !items.contains { $0.status == .queued } || state == .cancelled
        if tasks.isEmpty, nothingLeft, finishedAt == nil, state != .idle {
            if state != .cancelled { state = .finished }
            finishedAt = Date()
            onFinish?()
            onFinish = nil
            let waiting = waiters
            waiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }

    private func update(_ series: Int, _ change: (inout BatchAnalysisItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.series == series }) else { return }
        change(&items[i])
    }

    private func process(_ series: Int) async {
        if let itemHook { await itemHook(series) }
        do {
            guard let doc = document, !doc.isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            let roles = spec.roles[series] ?? doc.resolvedRoles(series: series, preset: spec.preset)
            // Refused roles (no nuclear channel, …) before any pixel is read.
            if doc.file.series.indices.contains(series),
               let problem = roles.problem(channelCount: doc.file.series[series].channels.count,
                                           needsNuclei: spec.cells == .nuclei) {
                throw problem
            }
            let z = try await slice(series, roles: roles, in: doc)
            update(series) { $0.slice = z }
            let progress: @Sendable (AnalysisProgress) -> Void = { [weak self] p in
                Task { @MainActor in
                    guard let self else { return }
                    // Coarse stages only (a handful of updates per series).
                    self.update(series) { item in
                        if item.status == .running, item.progress?.stage != p.stage { item.progress = p }
                    }
                }
            }
            // Best focus already chose the sharpest slice: no second pass over the stack.
            let result = try await doc.analyze(series: series, z: z, preset: spec.preset, parameters: spec.parameters,
                                               roles: roles, cells: spec.cells, stackFocus: spec.policy != .bestFocus,
                                               progress: progress)
            let c = result.counts()
            update(series) { item in
                item.progress = nil
                item.cells = result.cells.count
                (item.yellow, item.red, item.black) = (c.yellow, c.red, c.black)
                item.warnings = result.warnings.filter { $0 != .noCells }
                if result.cells.isEmpty {
                    // Zero nuclei: the (empty) analysis is kept on its slice, so cells can be marked there by hand.
                    item.status = .skipped
                    item.error = .noCells
                    item.message = "No nuclei were found on slice \(result.z) (0-based). Open the series and mark "
                        + "cells by hand (click or draw), then count again with cells \"existing\"."
                } else {
                    item.status = .done
                }
            }
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled
            update(series) { item in
                item.progress = nil
                if cancelled {
                    item.status = .cancelled
                    return
                }
                let analysisError = error as? AnalysisError
                item.error = analysisError
                item.message = analysisError?.message ?? ToolErrorText.sentence(for: error)
                switch analysisError {
                case .noNuclearChannel?, .noCells?: item.status = .skipped
                default: item.status = .failed
                }
            }
        }
        tasks[series] = nil
        advance()
    }

    /// The slice for `series` under the job's policy; best focus scores every slice of the red channel off the
    /// main actor.
    private func slice(_ series: Int, roles: ChannelRoles, in doc: OpenDocument) async throws -> Int {
        if let planned = doc.plannedSlice(spec.policy, series: series) { return planned }
        guard doc.file.series.indices.contains(series) else {
            throw AnalysisError.seriesOutOfRange(series: series, count: doc.file.series.count)
        }
        let info = doc.file.series[series]
        guard info.depth > 1 else { return 0 }
        // Without a usable red channel the analysis refuses the series anyway (with the right reason).
        guard let red = roles.red, info.channels.indices.contains(red), doc.file.unreadable[info.id] == nil else {
            return SlicePolicy.middleSlice(depth: info.depth)
        }
        let source = AnalysisFile(doc.file)
        let work = Task.detached(priority: .userInitiated) { () throws -> [Double]? in
            try SlicePolicy.focusScores(source.file, series: series, channel: red, isCancelled: { Task.isCancelled })
        }
        let scores = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard let scores else { throw CancellationError() }
        return SlicePolicy.best(scores)
    }
}

extension OpenDocument {
    /// The slice `series` was last shown on in this session (the one on screen for the selected series), else the
    /// slice it opens on (`depth / 2`), 0-based.
    public func lastViewedSlice(_ series: Int) -> Int {
        guard file.series.indices.contains(series) else { return 0 }
        if series == selectedSeries { return z }
        let depth = file.series[series].depth
        if let viewed = viewedSlices[series], viewed < depth { return viewed }
        return depth / 2
    }

    /// The slice `policy` picks for `series` without reading pixels (0-based); nil for best focus of a Z-stack,
    /// which is chosen when the series is analysed.
    public func plannedSlice(_ policy: SlicePolicy, series: Int) -> Int? {
        guard file.series.indices.contains(series) else { return nil }
        let depth = file.series[series].depth
        guard depth > 1 else { return 0 }
        switch policy {
        case .current: return lastViewedSlice(series)
        case .middle: return SlicePolicy.middleSlice(depth: depth)
        case .bestFocus: return nil
        }
    }
}
