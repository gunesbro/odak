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
    private let defaults: UserDefaults

    public init(route: (@MainActor ([URL]) -> Void)? = nil, defaults: UserDefaults = .standard) {
        self.route = route ?? { OpenCoordinator.shared.open($0) }
        self.defaults = defaults
    }

    // MARK: Window registry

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

    public func viewportSnapshot(document id: DocumentID, maxPixels: Int) async -> CGImage? {
        guard let model = windows[id]?.model, let doc = model.document, doc.id == id,
              let image = model.canvas.image else { return nil }
        let viewSize = model.viewport.viewSize
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let showScaleBar = defaults.object(forKey: Self.showScaleBarKey) as? Bool ?? true
        let input = ViewportSnapshot(image: image, viewSize: viewSize, transform: model.viewport.transform,
                                     maxPixels: maxPixels,
                                     scaleBarPixelSize: showScaleBar ? doc.seriesInfo.pixelSizeMicrons.x : nil)
        // Drawing (and the scale bar) off the main actor.
        return await Task.detached(priority: .userInitiated) { input.render() }.value?.image
    }

    public func bringToFront(document id: DocumentID) {
        guard let model = windows[id]?.model, let url = model.document?.file.url else { return }
        route([url])   // a file that is already open brings its window forward
    }

    public func openWindow(for document: OpenDocument) {
        if windows[document.id]?.model != nil {
            bringToFront(document: document.id)
            return
        }
        adoptable[document.file.url.standardizedFileURL] = document
        route([document.file.url])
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
