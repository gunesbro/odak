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
        var shown = revision
        if await model.canvas.waitForFrame(revision: revision, timeout: Self.frameWait),
           let current = model.canvas.image, let delivered = model.canvas.imageRevision {
            image = current
            shown = delivered
        } else if let fresh = try? await doc.renderCurrent() {
            image = fresh.image
            shown = fresh.revision
        }
        // The window may have closed or changed document while waiting.
        guard let image, model.document === doc else { return nil }
        let viewSize = model.viewport.viewSize
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let showScaleBar = defaults.object(forKey: Self.showScaleBarKey) as? Bool ?? true
        let input = ViewportSnapshot(image: image, viewSize: viewSize, transform: model.viewport.transform,
                                     maxPixels: maxPixels,
                                     scaleBarPixelSize: showScaleBar ? doc.seriesInfo.pixelSizeMicrons.x : nil)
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

    struct Output: @unchecked Sendable {
        let image: CGImage
    }

    /// Output pixels per view point: the longer side fills `maxPixels`, at most 2 (a Retina backing store).
    var pixelsPerPoint: CGFloat {
        min(2, CGFloat(maxPixels) / max(viewSize.width, viewSize.height))
    }

    func render() -> Output? {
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
