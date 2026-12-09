import Foundation
import LIFKit
import LIFRender

/// Everything needed to (re)create a batch job: the batch sheet and MCP `export_batch` build one, "Retry
/// Failed" copies it with the failed items.
public struct BatchJobSpec: Sendable {
    public var items: [BatchItem]
    public var options: ExportOptions
    public var settingsSource: SettingsSource
    public var destination: BatchDestination
    public var template: NamingTemplate
    public var conflict: ConflictPolicy
    public var zMode: BatchZMode
    /// Display settings as set in this session when the batch was set up, per file and series.
    public var sessionSettings: [URL: [Int: [ChannelSettings]]]

    public init(items: [BatchItem], options: ExportOptions, settingsSource: SettingsSource,
                destination: BatchDestination, template: NamingTemplate, conflict: ConflictPolicy,
                zMode: BatchZMode, sessionSettings: [URL: [Int: [ChannelSettings]]] = [:]) {
        self.items = items
        self.options = options
        self.settingsSource = settingsSource
        self.destination = destination
        self.template = template
        self.conflict = conflict
        self.zMode = zMode
        self.sessionSettings = sessionSettings
    }
}

/// A started batch as the UI sees it: the job's items, updated from its `updates` stream at most every
/// `coalescing` interval (a batch of hundreds of series never pushes a SwiftUI update per item, let alone per
/// plane). MCP `get_job` asks the job itself.
@MainActor
public final class BatchJobRecord: ObservableObject, Identifiable {
    public nonisolated let id: String
    public let spec: BatchJobSpec
    public let job: BatchExportJob
    @Published public private(set) var items: [BatchItem]
    @Published public private(set) var state: BatchExportJob.State = .running
    @Published public private(set) var finishedAt: Date?
    public let startedAt = Date()

    static let coalescing: Duration = .milliseconds(150)
    private var pending: [UUID: BatchItem] = [:]
    private var flushTask: Task<Void, Never>?
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    init(job: BatchExportJob, spec: BatchJobSpec) {
        self.id = job.id
        self.job = job
        self.spec = spec
        self.items = spec.items.map {
            var item = $0
            item.status = .queued
            return item
        }
    }

    public var counts: BatchCounts { BatchCounts(items) }
    public var isFinished: Bool { finishedAt != nil }

    /// Finished items as a fraction of all (0…1).
    public var fraction: Double {
        let c = counts
        return c.total == 0 ? 1 : Double(c.finished) / Double(c.total)
    }

    /// Seconds left, from the average time per finished item; nil before the first one finishes.
    public func secondsLeft(now: Date = Date()) -> Double? {
        let c = counts
        guard c.finished > 0, c.finished < c.total, !isFinished else { return nil }
        let perItem = now.timeIntervalSince(startedAt) / Double(c.finished)
        return perItem * Double(c.total - c.finished)
    }

    public func pause() {
        state = .paused
        Task {
            await job.pause()
            await refreshState()
        }
    }

    public func resume() {
        state = .running
        Task {
            await job.resume()
            await refreshState()
        }
    }

    public func cancel() {
        Task {
            await job.cancel()
            await refreshState()
        }
    }

    /// Returns when the job has ended and every update has been applied.
    public func waitUntilFinished() async {
        if isFinished { return }
        await withCheckedContinuation { finishWaiters.append($0) }
    }

    func follow() {
        let job = self.job
        Task { [weak self] in
            for await item in job.updates {
                self?.receive(item)
            }
            await self?.ended()
        }
    }

    private func receive(_ item: BatchItem) {
        pending[item.id] = item
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.coalescing)
            self?.flush()
        }
    }

    private func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        var updated = items
        for (i, item) in updated.enumerated() {
            if let fresh = pending[item.id] { updated[i] = fresh }
        }
        pending.removeAll()
        items = updated
    }

    private func refreshState() async {
        let current = await job.state
        if finishedAt == nil, state != current { state = current }
    }

    private func ended() async {
        flush()
        items = await job.items
        state = await job.state
        finishedAt = await job.finishedAt ?? Date()
        let waiting = finishWaiters
        finishWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

/// The batch exports of this app session, newest last. Windows show the newest one in their toolbar (a
/// progress ring and a popover); MCP finds jobs by id.
@MainActor
public final class BatchJobCenter: ObservableObject {
    /// Jobs kept for `get_job` and the toolbar (older ones are forgotten).
    public static let keep = 20

    @Published public private(set) var records: [BatchJobRecord] = []
    /// The job the toolbar shows: the newest one, until it is dismissed with Done.
    @Published public private(set) var current: BatchJobRecord?

    public init() {}

    public func record(id: String) -> BatchJobRecord? {
        records.first { $0.id == id }
    }

    func add(_ record: BatchJobRecord) {
        records.append(record)
        while records.count > Self.keep, let oldest = records.firstIndex(where: { $0.isFinished }) {
            records.remove(at: oldest)
        }
        current = record
        record.follow()
    }

    /// Done: the toolbar stops showing the job (it stays available to `get_job`).
    public func dismiss(_ record: BatchJobRecord) {
        if current === record { current = nil }
    }

    // MARK: Batch analyses (v1.1 Task D4)

    /// Batch analyses of this session, newest last (kept like `records`).
    @Published public private(set) var analysisJobs: [BatchAnalysisJob] = []
    /// Per document: the batch analysis its windows show in the toolbar, until dismissed with Done.
    @Published public private(set) var currentAnalyses: [DocumentID: BatchAnalysisJob] = [:]

    public func analysisJob(id: String) -> BatchAnalysisJob? {
        analysisJobs.first { $0.id == id }
    }

    /// The batch analysis of `document` that is still running or paused, if any.
    public func runningAnalysis(of document: DocumentID) -> BatchAnalysisJob? {
        analysisJobs.last { $0.documentID == document && !$0.isFinished }
    }

    func add(_ job: BatchAnalysisJob) {
        analysisJobs.append(job)
        while analysisJobs.count > Self.keep, let oldest = analysisJobs.firstIndex(where: { $0.isFinished }) {
            analysisJobs.remove(at: oldest)
        }
        currentAnalyses[job.documentID] = job
        job.onFinish = { [weak self] in self?.objectWillChange.send() }
    }

    /// The document closed: its running batch analysis is cancelled and leaves the toolbar (it stays available to
    /// `get_job`).
    func documentClosed(_ id: DocumentID) {
        for job in analysisJobs where job.documentID == id && !job.isFinished { job.cancel() }
        currentAnalyses[id] = nil
    }

    /// Done: the toolbar stops showing the batch analysis (it stays available to `get_job`).
    public func dismiss(_ job: BatchAnalysisJob) {
        if currentAnalyses[job.documentID] === job { currentAnalyses[job.documentID] = nil }
    }
}

extension ViewerState {
    /// Display settings as set in this session, per open file and series.
    public func sessionSettings() -> [URL: [Int: [ChannelSettings]]] {
        var result: [URL: [Int: [ChannelSettings]]] = [:]
        for document in documents {
            result[document.file.url, default: [:]].merge(document.channelSettings) { current, _ in current }
        }
        return result
    }

    /// Creates the job for `spec` with the shared render actor and the open documents' files, starts it and
    /// lists it in `jobs`.
    @discardableResult
    public func startBatch(_ spec: BatchJobSpec, maxConcurrent: Int = 2) -> BatchJobRecord {
        var open: [URL: SendableLIFFile] = [:]
        for document in documents { open[document.file.url] = SendableLIFFile(file: document.file) }
        let job = BatchExportJob(items: spec.items, options: spec.options, settingsSource: spec.settingsSource,
                                 destination: spec.destination, template: spec.template, conflict: spec.conflict,
                                 maxConcurrent: maxConcurrent, zMode: spec.zMode, renderService: renderService,
                                 sessionSettings: spec.sessionSettings, openFiles: open, readSidecars: sidecarEnabled,
                                 autoContrastUnsaved: autoContrastOnOpen)
        let record = BatchJobRecord(job: job, spec: spec)
        jobs.add(record)
        Task { await job.start() }
        return record
    }

    /// Starts a batch analysis of `document`'s series and lists it in `jobs`. Nil when a batch analysis of that
    /// document is still running (one at a time: two would cancel each other's runs).
    @discardableResult
    public func startBatchAnalysis(_ spec: BatchAnalysisSpec, document: OpenDocument,
                                   maxConcurrent: Int = 2) -> BatchAnalysisJob? {
        guard jobs.runningAnalysis(of: document.id) == nil else { return nil }
        let job = BatchAnalysisJob(document: document, spec: spec, maxConcurrent: maxConcurrent)
        jobs.add(job)
        job.start()
        return job
    }

    /// "Retry Failed": a new job with the failed items of `record` and the same settings; nil when none failed.
    @discardableResult
    public func retryFailed(_ record: BatchJobRecord) -> BatchJobRecord? {
        let failed = record.items.filter {
            if case .failed = $0.status { return true }
            return false
        }
        guard !failed.isEmpty else { return nil }
        var spec = record.spec
        spec.items = failed.map {
            var item = BatchItem(file: $0.file, series: $0.series, seriesName: $0.seriesName, slice: $0.slice)
            item.partialFiles = $0.partialFiles   // removed by the retry before it writes again
            return item
        }
        jobs.dismiss(record)
        return startBatch(spec)
    }
}

/// Finds .lif files for a batch: the given files, and the .lif files inside given folders (hidden files and packages
/// skipped). File system only; call it off the main actor.
public enum LIFFileScan {
    public struct Result: Sendable {
        /// Standardised, sorted by path, without duplicates.
        public var files: [URL] = []
        /// Paths where nothing exists.
        public var missing: [URL] = []
        /// Files that are not .lif files.
        public var notLIF: [URL] = []
    }

    public static func find(_ urls: [URL], limit: Int = 500) -> Result {
        let fm = FileManager.default
        var result = Result()
        var found = Set<URL>()
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                result.missing.append(url)
                continue
            }
            if isDirectory.boolValue {
                let walk = fm.enumerator(at: url, includingPropertiesForKeys: nil,
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let next = walk?.nextObject() as? URL, found.count < limit {
                    if next.pathExtension.lowercased() == "lif" { found.insert(next.standardizedFileURL) }
                }
            } else if url.pathExtension.lowercased() == "lif" {
                found.insert(url.standardizedFileURL)
            } else {
                result.notLIF.append(url)
            }
        }
        result.files = found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return result
    }
}
