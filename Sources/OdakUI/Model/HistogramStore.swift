import Foundation
import LIFKit
import LIFRender
import OdakCore

/// Per-channel histograms (256 bins) of what is on screen, for the channel cards: the current plane, or in
/// max projection the histogram of the projected image (a per-pixel maximum over Z).
///
/// Computed off the main actor and cached per (series, channel, z), with the projection under z = -1, so
/// stepping back is instant. A new request cancels the previous one (the cards call `load` from
/// `.task(id:)`). While a projection histogram is being computed, the current plane's histogram is shown
/// and `isComputingProjection` is true. A histogram that failed to compute is shown empty and not cached.
@MainActor
public final class HistogramStore: ObservableObject {
    public struct Key: Hashable, Sendable {
        public let series: Int
        public let channel: Int
        /// The Z plane, or `HistogramStore.projectionZ` for the max projection.
        public let z: Int
    }

    /// What the cards show.
    public struct Plane: Hashable, Sendable {
        public let series: Int
        public let z: Int
        /// Max projection: the histogram of the projected image.
        public var projected: Bool = false
    }

    public nonisolated static let projectionZ = -1

    /// Bins per channel for `plane`; a channel that is not ready yet keeps its previous bins (no flicker).
    @Published public private(set) var bins: [Int: [Int]] = [:]
    @Published public private(set) var plane: Plane?
    @Published public private(set) var isComputingProjection = false

    /// At most this many histograms are kept (each 256 Ints, about 2 KB).
    static let cacheLimit = 256
    private var cache: [Key: [Int]] = [:]
    private var order: [Key] = []

    public init() {}

    /// Shows the histograms of `plane`: cached ones at once, the rest computed detached. Returns when done
    /// or cancelled (cancelling the caller cancels the work).
    public func load(file: LIFFile, plane: Plane) async {
        guard file.series.indices.contains(plane.series) else { return }
        let channels = Array(file.series[plane.series].channels.indices)
        self.plane = plane
        if isComputingProjection { isComputingProjection = false }
        let projected = plane.projected && file.series[plane.series].depth > 1
        let projectionReady = projected && channels.allSatisfy {
            cache[Key(series: plane.series, channel: $0, z: Self.projectionZ)] != nil
        }
        // The plane itself (needed directly, or shown while the projection is computed).
        if !projectionReady {
            await fill(file: file, plane: plane, z: plane.z, channels: channels)
            guard !Task.isCancelled, self.plane == plane else { return }
        }
        guard projected else { return }
        isComputingProjection = !projectionReady
        defer { if self.plane == plane { isComputingProjection = false } }
        await fill(file: file, plane: plane, z: Self.projectionZ, channels: channels)
    }

    /// Shows cached histograms of `z` (a plane, or `projectionZ`) and computes the missing ones.
    private func fill(file: LIFFile, plane: Plane, z: Int, channels: [Int]) async {
        var next = bins.filter { channels.contains($0.key) }
        var missing: [Int] = []
        for c in channels {
            if let hit = cache[Key(series: plane.series, channel: c, z: z)] {
                next[c] = hit
            } else {
                missing.append(c)
            }
        }
        if next != bins { bins = next }
        guard !missing.isEmpty else { return }

        let ref = FileRef(file: file)
        let series = plane.series
        let work = Task.detached(priority: .userInitiated) { () -> [Int: [Int]?] in
            var out: [Int: [Int]?] = [:]
            for c in missing {
                if Task.isCancelled { break }
                if z == HistogramStore.projectionZ {
                    out[c] = .some(try? HistogramStore.maxProjectionHistogram(ref.file, series: series, channel: c))
                } else {
                    out[c] = .some(try? ref.file.histogram(series: series, channel: c, z: z))
                }
            }
            return out
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, self.plane == plane else { return }
        for (c, h) in result {
            if let h {
                insert(h, for: Key(series: series, channel: c, z: z))
                bins[c] = h
            } else {
                bins[c] = []   // failed: shown empty, computed again next time
            }
        }
    }

    /// 256-bin histogram of the per-pixel maximum over Z (T = 0) of one channel: the image a max projection
    /// shows. Reads one mapped plane at a time into a running maximum; checks for cancellation between planes.
    nonisolated static func maxProjectionHistogram(_ file: LIFFile, series: Int, channel: Int) throws -> [Int] {
        let info = file.series[series]
        let count = info.width * info.height
        var maximum = [UInt16](repeating: 0, count: count)
        var bitDepth = info.channels[channel].bitDepth
        for z in 0..<max(info.depth, 1) {
            try Task.checkCancellation()
            let p = try file.plane(series: series, channel: channel, z: z)
            bitDepth = p.bitDepth
            p.data.withUnsafeBytes { raw in
                maximum.withUnsafeMutableBufferPointer { out in
                    for y in 0..<p.height {
                        let row = y * p.rowBytes
                        for x in 0..<p.width {
                            let o = row + x * p.bytesPerSample
                            guard o + p.bytesPerSample <= raw.count else { continue }
                            let v: UInt16 = p.bytesPerSample == 2
                                ? UInt16(raw[o]) | UInt16(raw[o + 1]) << 8
                                : UInt16(raw[o])
                            let i = y * p.width + x
                            if v > out[i] { out[i] = v }
                        }
                    }
                }
            }
        }
        let shift = max(bitDepth - 8, 0)
        var bins = [Int](repeating: 0, count: 256)
        for v in maximum { bins[min(Int(v) >> shift, 255)] += 1 }
        return bins
    }

    /// Cached histogram, if any (tests).
    func cached(_ key: Key) -> [Int]? { cache[key] }

    func removeAll() {
        cache.removeAll()
        order.removeAll()
        bins = [:]
        plane = nil
        isComputingProjection = false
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
