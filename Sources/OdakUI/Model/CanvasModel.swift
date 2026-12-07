import Foundation
import CoreGraphics
import OdakCore

/// What the canvas shows: the latest rendered image, the slow-render pill and a render failure.
///
/// Kept apart from `WindowModel` on purpose: a new frame arrives for every Z step or settings change, and only
/// the viewport observes this object, so a frame never re-evaluates the toolbar, sidebar, footer, title or
/// menu bar.
@MainActor
public final class CanvasModel: ObservableObject {
    /// Largest plane side the canvas shows in one piece (Metal's texture limit on Apple GPUs; no tiling yet).
    public nonisolated static let maxPlaneSide = RenderService.maxPlaneSide

    /// The latest delivered render of the current view; released when the window closes. In the split view, the
    /// last tile.
    @Published public internal(set) var image: CGImage?
    /// The split view's tiles of the latest delivered render (empty for a composite).
    @Published public internal(set) var tiles: [TileImage] = []
    /// Shown when a render has taken longer than `WindowModel.pillDelay` (never a modal spinner).
    @Published public internal(set) var isRenderingSlowly = false
    /// Why the current view could not be drawn, worded for people by the view.
    @Published public internal(set) var failure: UserFacingError?

    /// The document revision `image` shows (`RenderResult.revision`); nil without an image.
    public private(set) var imageRevision: UInt64?
    /// `waitForFrame` callers, resumed when a frame of their revision (or newer) arrives, or on timeout.
    private var frameWaiters: [UUID: (revision: UInt64, continuation: CheckedContinuation<Bool, Never>)] = [:]

    public init() {}

    /// Shows a delivered render and wakes callers waiting for its revision.
    func deliver(_ image: CGImage, tiles: [TileImage] = [], revision: UInt64) {
        self.image = image
        if !(tiles.isEmpty && self.tiles.isEmpty) { self.tiles = tiles }
        imageRevision = revision
        for (id, waiter) in frameWaiters where waiter.revision <= revision {
            frameWaiters[id] = nil
            waiter.continuation.resume(returning: true)
        }
    }

    /// Clears the image (a plane too large to show).
    func clearImage() {
        if image != nil { image = nil }
        if !tiles.isEmpty { tiles = [] }
        imageRevision = nil
    }

    /// Waits until the canvas shows `revision` or newer; false after `timeout` (or when the canvas is reset).
    func waitForFrame(revision: UInt64, timeout: Duration) async -> Bool {
        if let shown = imageRevision, shown >= revision { return true }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resumeWaiter(id, false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            frameWaiters[id] = (revision, continuation)
        }
    }

    private func resumeWaiter(_ id: UUID, _ value: Bool) {
        frameWaiters.removeValue(forKey: id)?.continuation.resume(returning: value)
    }

    /// True when a plane of this size is too large to show (either side above `maxPlaneSide`).
    public nonisolated static func isTooLarge(width: Int, height: Int) -> Bool {
        width > maxPlaneSide || height > maxPlaneSide
    }

    func reset() {
        if image != nil { image = nil }
        if !tiles.isEmpty { tiles = [] }
        imageRevision = nil
        for id in Array(frameWaiters.keys) { resumeWaiter(id, false) }
        if isRenderingSlowly { isRenderingSlowly = false }
        if failure != nil { failure = nil }
    }
}

/// Whether the canvas has keyboard focus in the key window: the View menu attaches the single-key shortcuts
/// (←, →, M) only while this is true. Its own tiny object so that the menu bar observes nothing else that
/// changes often.
@MainActor
public final class CanvasFocus: ObservableObject {
    @Published public private(set) var isActive = false

    public init() {}

    /// The decision, as a pure function: single-key shortcuts are live only when the canvas is the first
    /// responder of a window that is key and has no sheet attached. A sheet (the Open panel, an export sheet)
    /// takes key status from its parent, so typing "m" or an arrow there never reaches the viewer's menu.
    public nonisolated static func shortcutsEnabled(canvasIsFirstResponder: Bool, windowIsKey: Bool,
                                                    hasAttachedSheet: Bool) -> Bool {
        canvasIsFirstResponder && windowIsKey && !hasAttachedSheet
    }

    func update(canvasIsFirstResponder: Bool, windowIsKey: Bool, hasAttachedSheet: Bool) {
        let active = Self.shortcutsEnabled(canvasIsFirstResponder: canvasIsFirstResponder, windowIsKey: windowIsKey,
                                           hasAttachedSheet: hasAttachedSheet)
        if active != isActive { isActive = active }
    }
}

/// The clipping overlay's latest numbers (canvas legend, channel cards). Rounded to 0.01 % so frames that do not
/// change what is shown publish nothing; its own object so that only the legend and the Channels tab observe it.
@MainActor
public final class ClippingReadout: ObservableObject {
    @Published public private(set) var stats: ClippingStats?

    public init() {}

    /// The counts of a delivered frame (nil: the overlay was off).
    func update(_ new: ClippingStats?) {
        let rounded = new.map(Self.rounded)
        if rounded != stats { stats = rounded }
    }

    nonisolated static func rounded(_ stats: ClippingStats) -> ClippingStats {
        func r(_ f: Double) -> Double { (f * 10_000).rounded() / 10_000 }
        return ClippingStats(below: r(stats.below), atOrAbove: r(stats.atOrAbove),
                             channels: stats.channels.mapValues {
                                 ClippingStats.Channel(below: r($0.below), atOrAbove: r($0.atOrAbove))
                             })
    }
}
