import Foundation
import CoreGraphics
import LIFRender
import OdakCore

/// The UI side of the MCP tools (`ViewerUIBridge`): viewport snapshots from a window's canvas and viewport
/// models, bringing a document's window forward, and windows for documents an agent opened.
///
/// Windows register the document they show (`WindowModel.attach`). A document opened by an agent waits here
/// until a window claims it (`claim(_:in:)`, called by `WindowModel.load`), so the window adopts the open
/// document instead of opening the file a second time.
@MainActor
public final class AppUIBridge: ViewerUIBridge {
    public static let shared = AppUIBridge()

    private final class WeakWindow {
        weak var model: WindowModel?
        init(_ model: WindowModel) { self.model = model }
    }

    /// Settings key of the canvas's scale bar toggle (`@AppStorage` in the window and the Channels tab).
    static let showScaleBarKey = "showScaleBar"

    private var windows: [DocumentID: WeakWindow] = [:]
    private var adoptable: [URL: OpenDocument] = [:]
    /// Routes a file to its window, or to an empty or new one (the app's `OpenCoordinator`).
    private let route: @MainActor ([URL]) -> Void
    /// Opens a new window for a file whose document no window claimed in time; false when it skipped because
    /// a window for that file is already on its way.
    private let newWindow: @MainActor (URL) -> Bool
    private let defaults: UserDefaults

    /// How long a window may take to claim a document an agent opened before a new window is opened for it.
    public static let defaultClaimTimeout: Duration = .seconds(1)
    let claimTimeout: Duration
    static let maxClaimChecks = 10

    /// `newWindow` defaults to `OpenCoordinator.shared.openNewWindow(for:)` with the default `route`, and to
    /// `route` itself when a custom route is given (tests).
    public init(route: (@MainActor ([URL]) -> Void)? = nil, newWindow: (@MainActor (URL) -> Bool)? = nil,
                claimTimeout: Duration = AppUIBridge.defaultClaimTimeout, defaults: UserDefaults = .standard) {
        if let route {
            self.route = route
            self.newWindow = newWindow ?? { route([$0]); return true }
        } else {
            self.route = { OpenCoordinator.shared.open($0) }
            self.newWindow = newWindow ?? { OpenCoordinator.shared.openNewWindow(for: $0) }
        }
        self.claimTimeout = claimTimeout
        self.defaults = defaults
    }

    // MARK: Window registry

    /// Forgets documents `viewer` closes while they wait for a window (the app observes `ViewerState.shared`).
    public func observe(_ viewer: ViewerState) {
        viewer.onDocumentClosed { [weak self] document in self?.forget(document) }
    }

    /// Drops a closed document from the waiting list, so no window is opened for it.
    func forget(_ document: OpenDocument) {
        let url = document.file.url.standardizedFileURL
        if adoptable[url] === document { adoptable[url] = nil }
    }

    /// True while a document waits for a window (tests).
    func isWaiting(_ url: URL) -> Bool { adoptable[url.standardizedFileURL] != nil }

    func register(_ model: WindowModel, document: DocumentID) {
        windows[document] = WeakWindow(model)
    }

    /// The window showing `document`, if any (results window: Reveal in Viewer).
    func window(for document: DocumentID) -> WindowModel? {
        guard let model = windows[document]?.model, model.document?.id == document else { return nil }
        return model
    }

    func unregister(document: DocumentID) {
        windows[document] = nil
    }

    /// The document an agent opened for `url`, if one is waiting for a window and is still open in `viewer`.
    func claim(_ url: URL, in viewer: ViewerState) -> OpenDocument? {
        guard let doc = adoptable.removeValue(forKey: url.standardizedFileURL),
              viewer.documents.contains(where: { $0 === doc }) else { return nil }
        return doc
    }

    // MARK: ViewerUIBridge

    /// How long `viewportSnapshot` waits for the window to deliver a frame of the current revision.
    static let frameWait: Duration = .seconds(2)

    /// The viewport of the document's window, showing the document's current revision: when the canvas still
    /// shows an older frame (an agent changed something a moment ago), waits up to `frameWait` for the next
    /// delivered frame, then composes the viewport from a fresh `renderCurrent` instead. Nil when no window
    /// shows the document, the canvas has no size yet, the plane is too large to show, or rendering fails.
    public func viewportSnapshot(document id: DocumentID, maxPixels: Int) async -> CGImage? {
        await viewportFrame(document: id, maxPixels: maxPixels)?.image
    }

    /// `viewportSnapshot` with the revision the image shows.
    func viewportFrame(document id: DocumentID, maxPixels: Int) async -> (image: CGImage, revision: UInt64)? {
        guard let model = windows[id]?.model, let doc = model.document, doc.id == id,
              model.viewport.viewSize.width > 0, model.viewport.viewSize.height > 0,
              !CanvasModel.isTooLarge(width: doc.seriesInfo.width, height: doc.seriesInfo.height) else { return nil }
        let revision = doc.revision
        var image: CGImage?
        var tiles: [TileImage] = []
        var shown = revision
        if await model.canvas.waitForFrame(revision: revision, timeout: Self.frameWait),
           let current = model.canvas.image, let delivered = model.canvas.imageRevision {
            image = current
            tiles = model.canvas.tiles
            shown = delivered
        } else if let fresh = try? await doc.renderCurrent() {
            image = fresh.image
            tiles = fresh.tiles
            shown = fresh.revision
        }
        if doc.viewMode != .split { tiles = [] }
        // The window may have closed or changed document while waiting.
        guard let image, model.document === doc else { return nil }
        let viewSize = model.viewport.viewSize
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let showScaleBar = defaults.object(forKey: Self.showScaleBarKey) as? Bool ?? true
        var input = ViewportSnapshot(image: image, viewSize: viewSize, transform: model.viewport.transform,
                                     maxPixels: maxPixels,
                                     scaleBarPixelSize: showScaleBar ? doc.seriesInfo.pixelSizeMicrons.x : nil)
        if !tiles.isEmpty {
            // The split view: every tile in the window's grid, with its label; the scale bar on the last tile.
            let settings = doc.currentSettings
            let l10n = L10n(AppLanguage(rawValue: defaults.string(forKey: AppLanguage.storageKey) ?? "") ?? .system)
            input.tiles = tiles.map { tile in
                let swatches: [SIMD3<Float>] = tile.tile.channel.map { settings.indices.contains($0) ? [ViewerFormat.swatch(settings[$0])] : [] }
                    ?? settings.filter(\.visible).map(ViewerFormat.swatch)
                let label = tile.tile.channel.map { ViewerFormat.channelName($0, l10n: l10n) } ?? l10n["Merge"]
                return PanelTile(image: tile.image, label: doc.splitShowsLabels ? label : "", swatches: swatches)
            }
            let canvas = model.viewport.canvasSize
            input.canvasSize = canvas.width > 0 && canvas.height > 0 ? canvas : viewSize
        }
        // Drawing (and the scale bar) off the main actor.
        guard let output = await Task.detached(priority: .userInitiated, operation: { input.render() }).value else {
            return nil
        }
        return (output.image, shown)
    }

    /// The window's zoom (points per image pixel), or nil when no window shows the document.
    public func viewportZoom(document id: DocumentID) -> Double? {
        guard let model = windows[id]?.model, model.document?.id == id else { return nil }
        return Double(model.viewport.transform.scale)
    }

    public func bringToFront(document id: DocumentID) {
        guard let model = windows[id]?.model, let url = model.document?.file.url else { return }
        route([url])   // a file that is already open brings its window forward
    }

    /// Never leaves a document invisible: when no window has claimed the document `claimTimeout` after the
    /// request (no window could take it, or the request waited for a window that never appeared), a new
    /// window is opened for it, which then claims it.
    public func openWindow(for document: OpenDocument) {
        if windows[document.id]?.model != nil {
            bringToFront(document: document.id)
            return
        }
        let url = document.file.url.standardizedFileURL
        adoptable[url] = document
        route([document.file.url])
        let timeout = claimTimeout
        Task { @MainActor [weak self, weak document] in
            // Checked every `claimTimeout` for a while: a window that was requested but is slow to appear is
            // not doubled (the coordinator skips a URL whose window is on its way), and a lost one is retried.
            for _ in 0..<Self.maxClaimChecks {
                try? await Task.sleep(for: timeout)
                guard let self, let document, self.isUnclaimed(document) else { return }
                _ = self.newWindow(url)
            }
        }
    }

    /// True while the agent-opened document still waits for a window: no window shows it and it has not
    /// been claimed.
    func isUnclaimed(_ document: OpenDocument) -> Bool {
        guard !document.isClosed else {
            forget(document)   // closed by the agent while waiting: never reopen it
            return false
        }
        return windows[document.id]?.model == nil && adoptable[document.file.url.standardizedFileURL] === document
    }
}

/// The viewport drawn as the canvas shows it: the image placed by the zoom/pan transform on black, plus the
/// scale bar (bottom-right, about 1/8 of the visible width). Pure; runs off the main actor.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created; the rest is value data.
struct ViewportSnapshot: @unchecked Sendable {
    let image: CGImage
    /// The canvas size in points.
    let viewSize: CGSize
    let transform: ViewportTransform
    let maxPixels: Int
    /// µm per image pixel, or nil for no scale bar.
    let scaleBarPixelSize: Double?
    /// The split view's tiles (labels empty when hidden); `viewSize` is then one tile's size.
    var tiles: [PanelTile] = []
    /// The split view's grid area in points.
    var canvasSize: CGSize = .zero

    struct Output: @unchecked Sendable {
        let image: CGImage
    }

    /// Output pixels per view point: the longer side fills `maxPixels`, at most 2 (a Retina backing store).
    var pixelsPerPoint: CGFloat {
        let size = tiles.isEmpty ? viewSize : canvasSize
        return min(2, CGFloat(maxPixels) / max(size.width, size.height))
    }

    func render() -> Output? {
        tiles.isEmpty ? renderComposite() : renderSplit()
    }

    /// The split view as the window shows it: the grid of tiles on black, gutters in the grid colour.
    private func renderSplit() -> Output? {
        let k = pixelsPerPoint
        let width = max(1, Int((canvasSize.width * k).rounded()))
        let height = max(1, Int((canvasSize.height * k).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let first = tiles.first?.image else { return nil }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let aspect = first.height > 0 ? CGFloat(first.width) / CGFloat(first.height) : nil
        // Grid frames (top-left origin) in output pixels, flipped to the context's bottom-left origin.
        let frames = SplitGrid.frames(count: tiles.count, in: canvasSize, gutter: SplitGrid.gutter, aspect: aspect)
            .map { CGRect(x: $0.minX * k, y: (canvasSize.height - $0.maxY) * k, width: $0.width * k,
                          height: $0.height * k) }
        if let union = frames.first.map({ frames.dropFirst().reduce($0) { $0.union($1) } }) {
            context.setFillColor(SplitGrid.gutterColor)
            context.fill(union)
        }
        context.interpolationQuality = transform.scale * k >= 1 ? .none : .high
        for (i, (tile, frame)) in zip(tiles, frames).enumerated() where frame.width >= 1 && frame.height >= 1 {
            context.saveGState()
            context.clip(to: frame)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(frame)
            let local = transform.imageFrame(image: CGSize(width: tile.image.width, height: tile.image.height),
                                             view: CGSize(width: frame.width / k, height: frame.height / k))
            context.draw(tile.image, in: CGRect(x: frame.minX + local.minX * k, y: frame.minY + local.minY * k,
                                                width: local.width * k, height: local.height * k))
            context.restoreGState()
            if !tile.label.isEmpty {
                // The 22-point chip, 8 points in from the tile's top left.
                PanelComposer.drawLabel(tile.label, swatches: tile.swatches,
                                        in: frame.insetBy(dx: 8 * k - 11 * 0.72 * k, dy: 8 * k - 11 * 0.72 * k),
                                        context: context, fontSize: 11 * k)
            }
            if i == tiles.count - 1, let pixel = scaleBarPixelSize, pixel > 0, transform.scale > 0,
               let snapshot = context.makeImage(),
               let crop = snapshot.cropping(to: CGRect(x: frame.minX, y: CGFloat(height) - frame.maxY,
                                                      width: frame.width, height: frame.height)) {
                let barred = ScaleBar.draw(on: crop, pixelSizeMicrons: pixel / Double(transform.scale * k))
                context.draw(barred, in: frame)
            }
        }
        return context.makeImage().map(Output.init(image:))
    }

    private func renderComposite() -> Output? {
        let k = pixelsPerPoint
        let width = max(1, Int((viewSize.width * k).rounded()))
        let height = max(1, Int((viewSize.height * k).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // View coordinates have their origin bottom-left, as a bitmap context does.
        let frame = transform.imageFrame(image: CGSize(width: image.width, height: image.height), view: viewSize)
        let scaled = CGRect(x: frame.minX * k, y: frame.minY * k, width: frame.width * k, height: frame.height * k)
        context.interpolationQuality = transform.scale * k >= 1 ? .none : .high
        context.draw(image, in: scaled)
        guard var out = context.makeImage() else { return nil }
        if let pixel = scaleBarPixelSize, pixel > 0, transform.scale > 0 {
            out = ScaleBar.draw(on: out, pixelSizeMicrons: pixel / Double(transform.scale * k))
        }
        return Output(image: out)
    }
}
