import Foundation
import CoreGraphics
import Combine

/// Zoom and pan of the canvas as plain math (tested). Coordinates:
/// - view: points, origin bottom-left (AppKit, non-flipped);
/// - image: pixels, origin top-left (row 0 is the top row).
/// `center` is the image point shown at the middle of the view; `scale` is points per image pixel.
public struct ViewportTransform: Equatable, Sendable {
    public static let minScale: CGFloat = 1.0 / 64
    public static let maxScale: CGFloat = 64

    public var scale: CGFloat = 1
    public var center: CGPoint = .zero

    public init(scale: CGFloat = 1, center: CGPoint = .zero) {
        self.scale = scale
        self.center = center
    }

    /// Whole image visible and centred.
    public static func fit(image: CGSize, in view: CGSize) -> ViewportTransform {
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0 else {
            return ViewportTransform(scale: 1, center: CGPoint(x: image.width / 2, y: image.height / 2))
        }
        let s = min(view.width / image.width, view.height / image.height)
        return ViewportTransform(scale: clampScale(s), center: CGPoint(x: image.width / 2, y: image.height / 2))
    }

    public static func clampScale(_ s: CGFloat) -> CGFloat {
        guard s.isFinite, s > 0 else { return 1 }
        return min(max(s, minScale), maxScale)
    }

    /// The image's frame in view coordinates.
    public func imageFrame(image: CGSize, view: CGSize) -> CGRect {
        let w = image.width * scale, h = image.height * scale
        let x = view.width / 2 - center.x * scale
        let top = view.height / 2 + center.y * scale
        return CGRect(x: x, y: top - h, width: w, height: h)
    }

    /// View point → image pixel coordinates (fractional).
    public func imagePoint(fromView p: CGPoint, view: CGSize) -> CGPoint {
        CGPoint(x: center.x + (p.x - view.width / 2) / scale,
                y: center.y - (p.y - view.height / 2) / scale)
    }

    /// Image pixel coordinates → view point.
    public func viewPoint(fromImage q: CGPoint, view: CGSize) -> CGPoint {
        CGPoint(x: view.width / 2 + (q.x - center.x) * scale,
                y: view.height / 2 - (q.y - center.y) * scale)
    }

    /// Zooms to `newScale` keeping the image point under `anchor` (view coordinates) fixed.
    public func zoomed(to newScale: CGFloat, anchor: CGPoint, view: CGSize, image: CGSize) -> ViewportTransform {
        let s = Self.clampScale(newScale)
        let q = imagePoint(fromView: anchor, view: view)
        let c = CGPoint(x: q.x - (anchor.x - view.width / 2) / s,
                        y: q.y + (anchor.y - view.height / 2) / s)
        return ViewportTransform(scale: s, center: c).clamped(image: image)
    }

    /// Moves the image by a view-space delta (dy up is positive, as AppKit reports it).
    public func panned(by delta: CGSize, image: CGSize) -> ViewportTransform {
        ViewportTransform(scale: scale, center: CGPoint(x: center.x - delta.width / scale,
                                                        y: center.y + delta.height / scale)).clamped(image: image)
    }

    /// Keeps the view centre over the image so it can never be panned out of sight.
    public func clamped(image: CGSize) -> ViewportTransform {
        var t = self
        t.center.x = min(max(center.x, 0), max(image.width, 0))
        t.center.y = min(max(center.y, 0), max(image.height, 0))
        return t
    }
}

/// The canvas's zoom/pan state, observed only by the canvas and its overlays so that scrolling and pinching
/// never re-render the rest of the window.
@MainActor
public final class ViewportModel: ObservableObject {
    @Published public private(set) var transform = ViewportTransform()
    /// True while the transform follows the window size (after ⌘0 or opening a series).
    @Published public private(set) var isFitting = true
    /// The size the image is fitted into: the canvas, or one tile of the split view.
    @Published public private(set) var viewSize: CGSize = .zero
    public private(set) var imageSize: CGSize = .zero
    /// The whole canvas (the split view's grid area); equal to `viewSize` for the composite. Not published.
    public private(set) var canvasSize: CGSize = .zero

    public init() {}

    /// Called when a new image arrives. A size change (another series) re-fits.
    public func setImageSize(_ size: CGSize) {
        guard size != imageSize else { return }
        imageSize = size
        zoomToFit()
    }

    public func setViewSize(_ size: CGSize) {
        guard size != viewSize else { return }
        viewSize = size
        if isFitting { transform = .fit(image: imageSize, in: viewSize) }
    }

    /// The canvas size, and the size of one tile in it (the canvas itself for the composite). `refit`: the tile
    /// layout changed (view mode, tile count), so the image is fitted again.
    public func setLayout(canvas: CGSize, tile: CGSize, refit: Bool) {
        canvasSize = canvas
        if refit {
            viewSize = tile
            zoomToFit()
        } else {
            setViewSize(tile)
        }
    }

    public func zoomToFit() {
        isFitting = true
        transform = .fit(image: imageSize, in: viewSize)
    }

    /// One image pixel per point (⌥⌘0).
    public func actualSize() {
        zoom(to: 1, anchor: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2))
    }

    public func zoomIn() { zoomStep(by: 2) }
    public func zoomOut() { zoomStep(by: 0.5) }

    private func zoomStep(by factor: CGFloat) {
        zoom(to: transform.scale * factor, anchor: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2))
    }

    public func zoom(to scale: CGFloat, anchor: CGPoint) {
        guard imageSize.width > 0 else { return }
        isFitting = false
        transform = transform.zoomed(to: scale, anchor: anchor, view: viewSize, image: imageSize)
    }

    public func zoom(by factor: CGFloat, anchor: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        zoom(to: transform.scale * factor, anchor: anchor)
    }

    /// Shows image point `q` at the middle of the view, at the current scale (Reveal in Viewer).
    public func centre(on q: CGPoint) {
        guard imageSize.width > 0 else { return }
        isFitting = false
        transform = ViewportTransform(scale: transform.scale, center: q).clamped(image: imageSize)
    }

    public func pan(by delta: CGSize) {
        guard imageSize.width > 0 else { return }
        isFitting = false
        transform = transform.panned(by: delta, image: imageSize)
    }
}
