import Foundation
import CoreGraphics
import LIFKit
import LIFRender

/// Sidebar thumbnails of one document, cached by series. Rows ask for theirs from `.task`, so scrolling a
/// row away cancels its work; rendering runs detached at utility priority.
@MainActor
public final class ThumbnailStore: ObservableObject {
    @Published public private(set) var images: [Int: CGImage] = [:]
    /// Series that have a thumbnail or are known to have none (unreadable).
    @Published public private(set) var finished: Set<Int> = []
    /// Thumbnails being drawn right now (drives the sidebar footer's progress).
    @Published public private(set) var loadingCount = 0
    private var settingsUsed: [Int: [ChannelSettings]] = [:]
    private var inFlight: [Int: Task<Void, Never>] = [:]
    private let ref: FileRef
    public let seriesCount: Int

    public init(file: LIFFile) {
        ref = FileRef(file: file)
        seriesCount = file.series.count
        finished = Set(file.series.indices.filter { file.unreadable[file.series[$0].id] != nil })
    }

    /// Ensures a thumbnail for `series` drawn with `settings` (nil: defaults). Returns when it is done or
    /// when the caller is cancelled (the row scrolled away), which cancels the work.
    public func load(_ series: Int, settings: [ChannelSettings]?) async {
        if images[series] != nil, settingsUsed[series] == settings { return }
        if finished.contains(series), images[series] == nil { return }   // unreadable
        inFlight[series]?.cancel()
        loadingCount += 1
        defer { loadingCount = max(0, loadingCount - 1) }
        let ref = self.ref
        let work = Task.detached(priority: .utility) { () -> SendableImage? in
            (try? Thumbnailer.render(ref, series: series, settings: settings)).map(SendableImage.init)
        }
        let task = Task { [weak self] in
            let image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            if let image { self.images[series] = image.image }
            self.settingsUsed[series] = settings
            self.finished.insert(series)
            self.inFlight[series] = nil
        }
        inFlight[series] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Redraws the thumbnail of a series whose display settings changed (the current one), if cached.
    public func settingsChanged(series: Int, settings: [ChannelSettings]) {
        guard images[series] != nil, settingsUsed[series] != settings else { return }
        Task { await load(series, settings: settings) }
    }

    /// Drops everything (window closing).
    public func removeAll() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        images.removeAll()
        loadingCount = 0
        settingsUsed.removeAll()
    }
}
