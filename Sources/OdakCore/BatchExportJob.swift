import Foundation
import LIFKit
import LIFRender

// Batch export (Task 17): many series, possibly from several .lif files, exported in the background with the
// single-export path (`ExportRunner`: staging folder next to the targets, atomic placement under the conflict
// policy) and the shared render actor. Used by the batch sheet and MCP `export_batch`.

/// How Z-stacks are exported; single planes always export their one plane.
public enum BatchZMode: String, Codable, CaseIterable, Sendable {
    /// The maximum-intensity projection ({mode} = "MIP").
    case maxProjection
    /// One slice: the one shown for the series on screen, the middle one for the others ({mode} = "z03").
    case currentSlice
    /// One file (or one per channel) for every slice.
    case everySlice
}

/// Which display settings a batch renders with.
public enum SettingsSource: Equatable, Sendable {
    /// Each series' own settings: as set in this session, else its sidecar, else the defaults.
    case perSeries
    /// These settings for every series, matched by channel index; channels without a match use the defaults
    /// (the item is flagged with `BatchItem.channelMismatch`).
    case applyCurrent([ChannelSettings])
}

/// Where a batch writes.
public enum BatchDestination: Equatable, Sendable {
    case folder(URL)
    /// Next to each item's .lif file.
    case nextToEachFile

    func folder(for file: URL) -> URL {
        switch self {
        case .folder(let url): return url
        case .nextToEachFile: return file.deletingLastPathComponent()
        }
    }
}

/// Why an item failed, for the UI to word in its language (`BatchItem.Status.failed` carries the English
/// sentence agents read).
public enum BatchFailure: String, Equatable, Sendable {
    case truncated, damaged, missingData, unreadableDescription, notInFile
    case noGraphics, graphicsFailed, unsupportedData, saveFailed
    case fileNotFound, noPermission, folderMissing, cannotWriteFolder, diskFull
    case noVisibleChannels, rawNeedsSlice, unknown

    init(_ error: any Error) {
        switch error {
        case let error as LIFError:
            switch error {
            case .notALIF, .badXML: self = .unreadableDescription
            case .truncated: self = .truncated
            case .badBlockHeader: self = .damaged
            case .missingBlock: self = .missingData
            case .outOfRange: self = .notInFile
            }
        case let error as LIFRenderError:
            switch error {
            case .noDevice: self = .noGraphics
            case .shaderLibraryUnavailable, .pipelineFailed, .textureFailed, .encodeFailed: self = .graphicsFailed
            case .invalidPlane: self = .unsupportedData
            case .exportFailed: self = .saveFailed
            }
        case let error as BatchItemError:
            switch error {
            case .noVisibleChannels: self = .noVisibleChannels
            case .rawNeedsSlice: self = .rawNeedsSlice
            }
        case is ExportRunError: self = .folderMissing
        default:
            let ns = error as NSError
            let codes: (Int) -> Bool = { ns.domain == NSPOSIXErrorDomain && ns.code == $0 }
            if let cocoa = error as? CocoaError {
                switch cocoa.code {
                case .fileWriteNoPermission, .fileWriteVolumeReadOnly, .fileWriteInvalidFileName:
                    self = .cannotWriteFolder; return
                case .fileWriteOutOfSpace: self = .diskFull; return
                case .fileNoSuchFile, .fileReadNoSuchFile: self = .fileNotFound; return
                case .fileReadNoPermission: self = .noPermission; return
                default: break
                }
            }
            if codes(Int(EACCES)) || codes(Int(EPERM)) || codes(Int(EROFS)) {
                self = .cannotWriteFolder
            } else if codes(Int(ENOSPC)) {
                self = .diskFull
            } else if codes(Int(ENOENT)) {
                self = .fileNotFound
            } else {
                self = .unknown
            }
        }
    }
}

/// Item-level refusals (the item fails, the batch goes on).
enum BatchItemError: Error {
    case noVisibleChannels
    case rawNeedsSlice
}

/// One series of a batch and what happened to it.
public struct BatchItem: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case queued
        case running
        /// The files written (empty when every target existed and the policy was Skip: see `.skipped`).
        case done([URL])
        /// An English sentence (agents read it; the UI words `failure` instead).
        case failed(String)
        /// Every target existed and the conflict policy was Skip.
        case skipped
        /// The job was cancelled before or while this item ran; nothing of it was kept.
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .queued, .running: return false
            case .done, .failed, .skipped, .cancelled: return true
            }
        }
    }

    /// "Apply current settings to all" met a series with another channel count (owner decision 3).
    public struct ChannelMismatch: Equatable, Sendable {
        /// Channels of the settings applied.
        public let sourceChannels: Int
        /// Channels of this series.
        public let seriesChannels: Int
    }

    public let id: UUID
    public let file: URL
    /// Series index in `file`, 0-based.
    public let series: Int
    public var seriesName: String
    /// The slice for `.currentSlice` (nil: the middle slice).
    public var slice: Int?
    public var status: Status
    public var failure: BatchFailure?
    public var channelMismatch: ChannelMismatch?
    /// Targets left alone because they existed (Skip).
    public var skippedFiles = 0
    /// Bytes written for this item.
    public var bytes: Int64 = 0
    /// Files a failed or cancelled multi-file item (every slice, separate channels) had already placed; each is
    /// complete. A retry of the item removes them first, so it never duplicates them.
    public var partialFiles: [URL] = []

    public init(id: UUID = UUID(), file: URL, series: Int, seriesName: String = "", slice: Int? = nil,
                status: Status = .queued) {
        self.id = id
        self.file = file
        self.series = series
        self.seriesName = seriesName
        self.slice = slice
        self.status = status
    }

    /// The files written: all of them when done, those placed before the stop when failed or cancelled.
    public var written: [URL] {
        if case .done(let urls) = status { return urls }
        return partialFiles
    }
}

/// Counts over a batch's items.
public struct BatchCounts: Equatable, Sendable {
    public var total = 0
    public var queued = 0
    public var running = 0
    public var done = 0
    public var failed = 0
    public var skipped = 0
    public var cancelled = 0
    /// Files written.
    public var files = 0
    public var bytes: Int64 = 0

    public init(_ items: [BatchItem]) {
        total = items.count
        for item in items {
            switch item.status {
            case .queued: queued += 1
            case .running: running += 1
            case .done: done += 1
            case .failed: failed += 1
            case .skipped: skipped += 1
            case .cancelled: cancelled += 1
            }
            files += item.written.count
            bytes += item.bytes
        }
    }

    /// Items that reached an end state.
    public var finished: Int { done + failed + skipped + cancelled }
}

/// A background export of many series. At most `maxConcurrent` series are in flight; each opens its file
/// lazily (memory-mapped, through LIFKit) and its planes are released from the render caches when it is done
/// (unless a window shows the file). Cancelling stops each running series after the plane being written (its
/// staging folder is removed, so no half-written file is left; the planes it already placed are complete and are
/// reported in `BatchItem.partialFiles`); failures never stop the batch.
public actor BatchExportJob {
    public enum State: String, Sendable {
        case idle, running, paused, finished, cancelled
    }

    public nonisolated let id: String
    /// Every item change (status, written files), in order. Finishes when the job ends.
    public nonisolated let updates: AsyncStream<BatchItem>
    private let continuation: AsyncStream<BatchItem>.Continuation

    public private(set) var items: [BatchItem]
    public private(set) var state: State = .idle
    public private(set) var startedAt: Date?
    public private(set) var finishedAt: Date?
    public let options: ExportOptions
    public let settingsSource: SettingsSource
    public let destination: BatchDestination
    public let template: NamingTemplate
    public let conflict: ConflictPolicy
    public let zMode: BatchZMode
    public let maxConcurrent: Int
    public let fileExtension: String

    let renderService: RenderService
    let date: Date
    /// Settings as set in this session, per file and series (the windows' documents).
    let sessionSettings: [URL: [Int: [ChannelSettings]]]
    /// Files the windows already have open: used as they are, and their caches are left alone.
    let openFiles: [URL: SendableLIFFile]
    let readSidecars: Bool
    /// Settings ▸ "Apply auto contrast to new files": series without saved settings are exported with a one-time
    /// 0.1–99.9 % auto contrast instead of the file's defaults. Never saved.
    let autoContrastUnsaved: Bool

    private var files: [URL: SendableLIFFile] = [:]
    private var sidecars: [URL: [Int: [ChannelSettings]]] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var usedNames: Set<String> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight = 0
    /// Most series ever in flight at once (tests).
    private(set) var peakInFlight = 0
    /// Test hook: awaited before each plane of an item, while it counts as in flight.
    private var itemHook: (@Sendable (BatchItem) async -> Void)?

    func setItemHook(_ hook: (@Sendable (BatchItem) async -> Void)?) {
        itemHook = hook
    }

    /// - Parameters:
    ///   - items: the series to export (statuses are reset to queued).
    ///   - destination: the folder for every file.
    ///   - renderService: pass the app's shared render actor (`ViewerState.renderService`).
    public init(items: [BatchItem], options: ExportOptions, settingsSource: SettingsSource, destination: URL,
                template: NamingTemplate, conflict: ConflictPolicy, maxConcurrent: Int = 2,
                zMode: BatchZMode = .maxProjection, renderService: RenderService = RenderService()) {
        self.init(items: items, options: options, settingsSource: settingsSource,
                  destination: .folder(destination), template: template, conflict: conflict,
                  maxConcurrent: maxConcurrent, zMode: zMode, renderService: renderService)
    }

    init(id: String = BatchExportJob.makeID(), items: [BatchItem], options: ExportOptions,
         settingsSource: SettingsSource, destination: BatchDestination, template: NamingTemplate,
         conflict: ConflictPolicy, maxConcurrent: Int = 2, zMode: BatchZMode = .maxProjection,
         renderService: RenderService, date: Date = Date(), sessionSettings: [URL: [Int: [ChannelSettings]]] = [:],
         openFiles: [URL: SendableLIFFile] = [:], readSidecars: Bool = true,
         autoContrastUnsaved: Bool = false) {
        self.id = id
        self.items = items.map { item in
            var fresh = BatchItem(id: item.id, file: item.file, series: item.series, seriesName: item.seriesName,
                                  slice: item.slice)
            fresh.status = .queued
            fresh.partialFiles = item.partialFiles
            return fresh
        }
        self.options = options
        self.settingsSource = settingsSource
        self.destination = destination
        self.template = template
        self.conflict = conflict
        self.maxConcurrent = max(1, maxConcurrent)
        self.zMode = zMode
        self.fileExtension = Self.fileExtension(options.format)
        self.renderService = renderService
        self.date = date
        self.sessionSettings = sessionSettings
        self.openFiles = openFiles
        self.readSidecars = readSidecars
        self.autoContrastUnsaved = autoContrastUnsaved
        let stream = AsyncStream.makeStream(of: BatchItem.self, bufferingPolicy: .unbounded)
        updates = stream.stream
        continuation = stream.continuation
    }

    /// An opaque id: "job-" and 8 hex digits.
    public static func makeID() -> String {
        "job-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
    }

    static func fileExtension(_ format: ExportFormat) -> String {
        switch format {
        case .jpeg: return "jpg"
        case .png: return "png"
        case .tiff8, .tiffRaw: return "tif"
        }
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

    /// Stops: queued items become cancelled, running ones stop after their current plane.
    public func cancel() {
        guard state == .idle || state == .running || state == .paused else { return }
        state = .cancelled
        for i in items.indices where items[i].status == .queued {
            items[i].status = .cancelled
            continuation.yield(items[i])
        }
        for task in tasks.values { task.cancel() }
        advance()
    }

    /// Returns when the job has finished (or was cancelled and its running series stopped).
    public func wait() async {
        if isOver { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// done: items that reached an end state; failed: those that failed.
    public var progress: (done: Int, total: Int, failed: Int) {
        let counts = BatchCounts(items)
        return (counts.finished, counts.total, counts.failed)
    }

    public var counts: BatchCounts { BatchCounts(items) }

    private var isOver: Bool { (state == .finished || state == .cancelled) && tasks.isEmpty && finishedAt != nil }

    // MARK: Scheduling

    private func advance() {
        if state == .running {
            while tasks.count < maxConcurrent, let i = items.firstIndex(where: { $0.status == .queued }) {
                items[i].status = .running
                continuation.yield(items[i])
                let item = items[i]
                tasks[item.id] = Task { await self.process(item) }
            }
        }
        let nothingLeft = !items.contains { $0.status == .queued } || state == .cancelled
        if tasks.isEmpty, nothingLeft, finishedAt == nil, state != .idle {
            if state != .cancelled { state = .finished }
            finishedAt = Date()
            continuation.finish()
            let waiting = waiters
            waiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }

    private func process(_ item: BatchItem) async {
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        var updated = item
        do {
            try Task.checkCancellation()
            let result = try await export(item)
            updated.channelMismatch = result.mismatch
            updated.skippedFiles = result.skipped
            updated.bytes = result.bytes
            updated.status = result.written.isEmpty && result.skipped > 0 ? .skipped : .done(result.written)
        } catch {
            if error is CancellationError || Task.isCancelled {
                updated.status = .cancelled
            } else {
                updated.status = .failed(Self.sentence(for: error))
                updated.failure = BatchFailure(error)
            }
        }
        inFlight -= 1
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            if updated.seriesName.isEmpty { updated.seriesName = items[i].seriesName }
            if updated.channelMismatch == nil { updated.channelMismatch = items[i].channelMismatch }
            if case .done = updated.status { updated.partialFiles = [] } else { updated.partialFiles = items[i].partialFiles }
            items[i] = updated
        }
        continuation.yield(updated)
        tasks[item.id] = nil
        await releaseIfDone(item)
        advance()
    }

    private static func sentence(for error: any Error) -> String {
        switch error {
        case BatchItemError.noVisibleChannels:
            return "Every channel of this series is hidden in the settings used, so there is nothing to export."
        case BatchItemError.rawNeedsSlice:
            return "Raw data (tiff_raw) is exported per Z plane, not as a projection. Choose a slice mode or a "
                + "rendered format."
        default:
            return ToolErrorText.sentence(for: error)
        }
    }

    // MARK: One item

    private struct ItemResult {
        var written: [URL] = []
        var skipped = 0
        var bytes: Int64 = 0
        var mismatch: BatchItem.ChannelMismatch?
    }

    private func export(_ item: BatchItem) async throws -> ItemResult {
        let ref = try await file(item.file)
        let lif = ref.file
        guard lif.series.indices.contains(item.series) else {
            throw LIFError.outOfRange("series \(item.series)")
        }
        let info = lif.series[item.series]
        if let i = items.firstIndex(where: { $0.id == item.id }), items[i].seriesName.isEmpty {
            items[i].seriesName = info.name
        }
        if let error = lif.unreadable[info.id] { throw error }
        var result = ItemResult()
        let settings: [ChannelSettings]
        switch settingsSource {
        case .applyCurrent(let current):
            settings = OpenDocument.conform(current, to: info)
            if current.count != info.channels.count {
                let mismatch = BatchItem.ChannelMismatch(sourceChannels: current.count,
                                                         seriesChannels: info.channels.count)
                result.mismatch = mismatch
                // Kept also when the item then fails (flagged either way).
                if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].channelMismatch = mismatch }
            }
        case .perSeries:
            let saved = await savedSettings(item.file, series: item.series, lif: lif)
            var chosen = saved
            if chosen == nil, autoContrastUnsaved {
                // As the open path: the projection's histogram in max-projection mode, else the plane exported.
                let projected = zMode == .maxProjection && info.depth > 1
                let z = min(max(item.slice ?? info.depth / 2, 0), max(info.depth - 1, 0))
                let defaults = OpenDocument.defaultSettings(for: info)
                chosen = try? await Task.detached(priority: .utility) {
                    try OpenDocument.autoContrasted(defaults, file: ref.file, series: item.series,
                                                    projected: projected, z: z)
                }.value   // on failure the file's defaults stay
            }
            settings = OpenDocument.conform(chosen ?? OpenDocument.defaultSettings(for: info), to: info)
        }
        guard settings.contains(where: \.visible) else { throw BatchItemError.noVisibleChannels }

        let raw = options.format == .tiffRaw
        typealias Plane = (projection: ProjectionMode, z: Int)
        let views: [Plane]
        if info.depth <= 1 {
            views = [(projection: ProjectionMode.none, z: 0)]
        } else {
            switch zMode {
            case .maxProjection:
                if raw { throw BatchItemError.rawNeedsSlice }
                views = [(projection: ProjectionMode.max, z: 0)]
            case .currentSlice:
                let z = min(max(item.slice ?? info.depth / 2, 0), info.depth - 1)
                views = [(projection: ProjectionMode.none, z: z)]
            case .everySlice:
                views = (0..<info.depth).map { z -> Plane in (projection: ProjectionMode.none, z: z) }
            }
        }
        let folder = destination.folder(for: item.file)
        let separate = options.channels == .separate
        let index = items.firstIndex { $0.id == item.id }
        if !item.partialFiles.isEmpty {
            // A retry: drop the files the failed attempt left, so they are written again, not duplicated.
            let stale = item.partialFiles
            await Task.detached(priority: .utility) {
                for url in stale { try? FileManager.default.removeItem(at: url) }
            }.value
        }
        if let index { items[index].partialFiles = [] }
        let placed = PlacedFiles()
        for view in views {
            if let itemHook { await itemHook(item) }
            // Cancellation stops between planes; a plane being written is abandoned with its staging folder.
            try Task.checkCancellation()
            let request = RenderRequest(file: lif, series: item.series, z: view.z, t: 0, projection: view.projection,
                                        settings: settings)
            let snapshot = ExportSnapshot(request: request)
            let names = reserve(ExportPlacement.names(for: snapshot, template: template, separate: separate,
                                                      panel: options.channels == .panel, date: date,
                                                      fileExtension: fileExtension), in: folder)
            var plan = ExportPlan(folder: folder, names: names, fileExtension: fileExtension, policy: conflict,
                                  options: options, createFolderIfMissing: false, defaultFolder: folder)
            plan.onPlaced = { placed.add($0) }
            let run: ExportRunResult
            do {
                run = try await ExportRunner.run(service: renderService, snapshot: snapshot, plan: plan)
            } catch {
                // Keep what landed before the stop (separate channels: the channel files already placed).
                if let index { items[index].partialFiles = result.written + placed.urls }
                throw error
            }
            placed.reset()
            result.written += run.outcome.written
            result.skipped += run.outcome.skipped
            if let index { items[index].partialFiles = result.written }
        }
        let written = result.written
        result.bytes = await Task.detached(priority: .utility) { () -> Int64 in
            written.reduce(Int64(0)) { sum, url in
                sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }.value
        return result
    }

    /// Names already given to another series of this job get " 2", " 3", … (two files can hold series of the
    /// same name; with Replace the second would otherwise overwrite the first).
    private func reserve(_ names: [String], in folder: URL) -> [String] {
        names.map { name in
            var candidate = name
            var n = 2
            while usedNames.contains(Self.nameKey(candidate, folder)) {
                candidate = "\(name) \(n)"
                n += 1
            }
            usedNames.insert(Self.nameKey(candidate, folder))
            return candidate
        }
    }

    private static func nameKey(_ name: String, _ folder: URL) -> String {
        folder.standardizedFileURL.path + "/" + name.lowercased()
    }

    // MARK: Files

    /// The item's file: a window's document file, or opened now (header parse and memory map, off the actor).
    private func file(_ url: URL) async throws -> SendableLIFFile {
        if let open = openFiles[url] ?? files[url] { return open }
        let opened = try await Task.detached(priority: .utility) { SendableLIFFile(file: try LIFFile(url: url)) }.value
        if let raced = files[url] { return raced }
        files[url] = opened
        return opened
    }

    private func savedSettings(_ url: URL, series: Int, lif: LIFFile) async -> [ChannelSettings]? {
        if let session = sessionSettings[url]?[series] { return session }
        guard readSidecars else { return nil }
        if let cached = sidecars[url] { return cached[series] }
        let ref = SendableLIFFile(file: lif)
        let loaded = await Task.detached(priority: .utility) {
            Sidecar.load(for: url, series: ref.file.series) ?? [:]
        }.value
        sidecars[url] = loaded
        return loaded[series]
    }

    /// After an item: release its series' textures and projections (files no window shows), and drop the
    /// file once no item of it is left.
    private func releaseIfDone(_ item: BatchItem) async {
        guard openFiles[item.file] == nil, let ref = files[item.file] else { return }
        await renderService.release(ref, series: item.series)
        let pending = items.contains { $0.file == item.file && !$0.status.isFinished }
        if !pending {
            files[item.file] = nil
            sidecars[item.file] = nil
        }
    }
}

/// Files placed by the export running now (filled from the placement's thread).
final class PlacedFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [URL] = []

    var urls: [URL] {
        lock.lock(); defer { lock.unlock() }
        return list
    }

    func add(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        list.append(url)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        list.removeAll()
    }
}
