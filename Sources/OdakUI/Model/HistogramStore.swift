import Foundation
import LIFKit
import LIFRender
import OdakCore

/// Per-channel histograms (256 bins) of the plane on screen, for the channel cards.
///
/// Computed off the main actor, one plane at a time, and cached per (series, channel, z), so stepping back to
/// a plane is instant. A new plane request cancels the previous one (the cards call `load` from
/// `.task(id:)`). In max projection the histogram of the current Z plane is shown (the projection's own
/// histogram would need a GPU read-back; noted for Task 14).
@MainActor
public final class HistogramStore: ObservableObject {
    public struct Key: Hashable, Sendable {
        public let series: Int
        public let channel: Int
        public let z: Int
    }

    /// The plane the cards show.
    public struct Plane: Hashable, Sendable {
        public let series: Int
        public let z: Int
    }

    /// Bins per channel for `plane`; a channel that is not ready yet keeps its previous bins (no flicker).
    @Published public private(set) var bins: [Int: [Int]] = [:]
    @Published public private(set) var plane: Plane?

    /// At most this many histograms are kept (each 256 Ints, about 2 KB).
    static let cacheLimit = 256
    private var cache: [Key: [Int]] = [:]
    private var order: [Key] = []

    public init() {}

    /// Shows the histograms of `plane`: cached ones at once, the rest computed detached. Returns when done
    /// or cancelled (cancelling the caller cancels the work).
    public func load(file: LIFFile, plane: Plane) async {
        guard file.series.indices.contains(plane.series) else { return }
        let channels = file.series[plane.series].channels.indices
        self.plane = plane
        var next = bins.filter { channels.contains($0.key) }
        var missing: [Int] = []
        for c in channels {
            if let hit = cache[Key(series: plane.series, channel: c, z: plane.z)] {
                next[c] = hit
            } else {
                missing.append(c)
            }
        }
        if next != bins { bins = next }
        guard !missing.isEmpty else { return }

        let ref = FileRef(file: file)
        let work = Task.detached(priority: .userInitiated) { () -> [Int: [Int]] in
            var out: [Int: [Int]] = [:]
            for c in missing {
                if Task.isCancelled { break }
                out[c] = (try? ref.file.histogram(series: plane.series, channel: c, z: plane.z)) ?? []
            }
            return out
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, self.plane == plane else { return }
        for (c, h) in result {
            insert(h, for: Key(series: plane.series, channel: c, z: plane.z))
            bins[c] = h
        }
    }

    /// Cached histogram, if any (tests).
    func cached(_ key: Key) -> [Int]? { cache[key] }

    func removeAll() {
        cache.removeAll()
        order.removeAll()
        bins = [:]
        plane = nil
    }

    private func insert(_ value: [Int], for key: Key) {
        if cache[key] == nil { order.append(key) }
        cache[key] = value
        while order.count > Self.cacheLimit {
            cache[order.removeFirst()] = nil
        }
    }
}

/// Channel-panel state that is not document state: the solo / composite-off isolation per series
/// (`ChannelIsolation`; Task 14 replaces it with the real solo stack and undo).
@MainActor
public final class ChannelPanelModel: ObservableObject {
    @Published public private(set) var isolation: [Int: ChannelIsolation] = [:]

    public init() {}

    public func isComposite(series: Int) -> Bool { isolation[series] == nil }

    public func solo(_ c: Int, in document: OpenDocument) {
        let current = document.currentSettings.map(\.visible)
        let result = ChannelIsolation.solo(c, current: current, state: isolation[document.selectedSeries])
        isolation[document.selectedSeries] = result.state
        Self.apply(result.visibility, to: document)
    }

    public func setComposite(_ on: Bool, in document: OpenDocument) {
        let current = document.currentSettings.map(\.visible)
        let result = ChannelIsolation.setComposite(on, current: current, state: isolation[document.selectedSeries])
        isolation[document.selectedSeries] = result.state
        Self.apply(result.visibility, to: document)
    }

    public func hideOthers(_ c: Int, in document: OpenDocument) {
        isolation[document.selectedSeries] = nil
        Self.apply(ChannelIsolation.hideOthers(c, current: document.currentSettings.map(\.visible)), to: document)
    }

    /// A checkbox was ticked by hand: the isolation no longer describes what is shown.
    public func setVisible(_ c: Int, _ visible: Bool, in document: OpenDocument) {
        isolation[document.selectedSeries] = nil
        try? document.setChannel(c, visible: visible)
    }

    static func apply(_ visibility: [Bool], to document: OpenDocument) {
        let current = document.currentSettings
        for (c, v) in visibility.enumerated() where current.indices.contains(c) && current[c].visible != v {
            try? document.setChannel(c, visible: v)
        }
    }
}
