import Foundation

/// The export staging folders (`.odak-export-<UUID>`, next to the targets) and the export runs in flight, so
/// quitting during an export can remove what it would otherwise leave behind, and the next export into a folder
/// sweeps staging folders that a crash or a force quit left there. Thread-safe; its file system work is meant
/// for background tasks (quitting waits for it off the main actor).
final class ExportStaging: @unchecked Sendable {
    static let shared = ExportStaging()
    static let prefix = ".odak-export-"
    /// Staging folders older than this, and not owned by a running export, are left-overs.
    static let staleAge: TimeInterval = 3600

    private let lock = NSLock()
    private var live: Set<URL> = []
    private var runs = 0
    private var shuttingDown = false

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// True while an export run (a single export or a batch item) is in flight.
    var isActive: Bool { locked { runs > 0 } }

    /// Counts a run in. Throws `CancellationError` once the app is quitting, so no new staging appears.
    func beginRun() throws {
        try locked {
            guard !shuttingDown else { throw CancellationError() }
            runs += 1
        }
    }

    func endRun() { locked { runs -= 1 } }

    /// Sweeps stale left-overs in `folder`, then creates and registers a new staging folder there.
    func create(in folder: URL, now: Date = Date()) throws -> URL {
        sweepStale(in: folder, now: now)
        let staging = folder.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        try locked {
            guard !shuttingDown else { throw CancellationError() }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            _ = live.insert(staging)
        }
        return staging
    }

    /// Removes a staging folder and forgets it.
    func remove(_ staging: URL) {
        locked {
            live.remove(staging)
            try? FileManager.default.removeItem(at: staging)
        }
    }

    /// Removes `.odak-export-*` folders in `folder` last modified more than `staleAge` ago that no running export
    /// owns. Returns what it removed.
    @discardableResult
    func sweepStale(in folder: URL, now: Date = Date()) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        var removed: [URL] = []
        for name in names where name.hasPrefix(Self.prefix) {
            let url = folder.appendingPathComponent(name, isDirectory: true)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > Self.staleAge else { continue }
            let owned = locked { live.contains(url) }
            if !owned, (try? fm.removeItem(at: url)) != nil { removed.append(url) }
        }
        return removed
    }

    /// For quitting: refuses new runs, waits up to `timeout` for the running ones to stop (they were cancelled),
    /// then removes every live staging folder. Returns the folders it removed.
    @discardableResult
    func shutdown(timeout: TimeInterval) async -> [URL] {
        locked { shuttingDown = true }
        let deadline = Date().addingTimeInterval(timeout)
        while isActive, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return locked {
            let folders = live.sorted { $0.path < $1.path }
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
            live = []
            return folders
        }
    }
}

extension ViewerState {
    /// True while a single export or a batch job (running or paused) is unfinished: quitting asks first.
    public var exportsInProgress: Bool {
        ExportStaging.shared.isActive || jobs.records.contains { !$0.isFinished }
    }

    /// Quitting during an export: cancels every batch job, stops new exports, waits up to `timeout` for running
    /// ones to stop, and removes their staging folders (off the main actor), so no hidden `.odak-export-*`
    /// folder stays in a destination.
    public func cancelExportsForQuit(timeout: TimeInterval = 2) async {
        for record in jobs.records where !record.isFinished { record.cancel() }
        let staging = ExportStaging.shared
        _ = await Task.detached(priority: .userInitiated) { await staging.shutdown(timeout: timeout) }.value
    }
}
