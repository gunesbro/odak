import Foundation
import LIFKit
import OdakCore

/// The bottom-left readout: pixel coordinates and raw channel values under the cursor.
public struct PixelReadout: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var values: [Int]
    /// sRGB swatch colour per channel (the channel's display colour).
    public var colors: [SIMD3<Float>]

    public init(x: Int, y: Int, values: [Int], colors: [SIMD3<Float>]) {
        self.x = x
        self.y = y
        self.values = values
        self.colors = colors
    }
}

/// Reads raw values under the cursor off the main actor, at most ~30 times a second, newest point wins.
/// No timer: a short-lived task drains the latest pending point and paces itself with `Task.sleep`, and ends
/// as soon as the pointer stops.
@MainActor
public final class PixelProbe: ObservableObject {
    @Published public private(set) var readout: PixelReadout?

    private struct Query: Equatable {
        let series: Int, z: Int, t: Int, maxProjection: Bool, x: Int, y: Int
    }

    private var pending: Query?
    private var last: Query?
    private var colors: [SIMD3<Float>] = []
    private var ref: FileRef?
    private var task: Task<Void, Never>?
    private var generation = 0
    static let interval: Duration = .milliseconds(33)

    public init() {}

    /// Asks for the values at image pixel (x, y) of the document's current plane; nil hides the readout.
    public func probe(_ document: OpenDocument?, x: Int?, y: Int?) {
        guard let document, let x, let y else {
            pending = nil
            last = nil
            readout = nil
            return
        }
        let info = document.seriesInfo
        guard x >= 0, y >= 0, x < info.width, y < info.height else {
            pending = nil
            last = nil
            readout = nil
            return
        }
        if ref?.file !== document.file { ref = FileRef(file: document.file) }
        colors = document.currentSettings.map(\.color)
        pending = Query(series: document.selectedSeries, z: document.z, t: document.t,
                        maxProjection: document.projection == .max, x: x, y: y)
        if task == nil {
            generation += 1
            let mine = generation
            task = Task { await drain(mine) }
        }
    }

    /// Re-reads the last point (after Z, series or projection changed under a still cursor).
    public func refresh(_ document: OpenDocument?) {
        guard let last else { return }
        probe(document, x: last.x, y: last.y)
    }

    public func stop() {
        generation += 1
        task?.cancel()
        task = nil
        pending = nil
        last = nil
        readout = nil
    }

    private func drain(_ mine: Int) async {
        let clock = ContinuousClock()
        while let query = pending, let ref = self.ref, !Task.isCancelled {
            pending = nil
            let started = clock.now
            if query != last || readout == nil {
                let values = await Task.detached(priority: .userInitiated) { () -> [Int]? in
                    try? PixelSampler.values(ref, series: query.series, z: query.z, t: query.t,
                                             maxProjection: query.maxProjection, x: query.x, y: query.y)
                }.value
                if Task.isCancelled { break }
                last = query
                if let values {
                    readout = PixelReadout(x: query.x, y: query.y, values: values, colors: colors)
                }
            }
            try? await clock.sleep(until: started.advanced(by: Self.interval))
        }
        if generation == mine { task = nil }
    }
}
