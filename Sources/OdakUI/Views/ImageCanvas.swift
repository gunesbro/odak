import SwiftUI
import AppKit
import QuartzCore

/// Keys the canvas handles itself while it has keyboard focus (the View menu offers the same commands and
/// shows these single-key shortcuts only while the canvas is focused, owner decision 1).
enum CanvasKey {
    case previousSlice, nextSlice, toggleProjection, zoomIn
}

/// The viewport: shows the latest rendered composite and handles zoom and pan.
///
/// Implementation choice: one `CALayer` whose `contents` is the rendered `CGImage`, positioned by the zoom/pan
/// transform, with `magnificationFilter = .nearest` so magnified pixels stay square (scientific accuracy).
/// Core Animation uploads the image to the GPU once per new image and composites zoom/pan changes without any
/// drawing on our side: no `MTKView`, no shaders, no display link, nothing runs while the image is idle.
/// (Rendering itself already happens on the GPU in `RenderService`; an `MTKView` here would only add a second
/// upload path and a draw loop for what is a textured quad.)
struct ImageCanvas: NSViewRepresentable {
    let image: CGImage?
    @ObservedObject var viewport: ViewportModel
    var accessibilityLabel: String
    var onFocusChange: (Bool) -> Void = { _ in }
    var onPointer: (CGPoint?) -> Void = { _ in }
    var onKey: (CanvasKey) -> Void = { _ in }

    func makeNSView(context: Context) -> CanvasNSView {
        CanvasNSView(frame: .zero)
    }

    func updateNSView(_ view: CanvasNSView, context: Context) {
        view.viewport = viewport
        view.onFocusChange = onFocusChange
        view.onPointer = onPointer
        view.onKey = onKey
        view.setAccessibilityLabel(accessibilityLabel)
        view.show(image, transform: viewport.transform)
    }
}

final class CanvasNSView: NSView {
    var viewport: ViewportModel?
    var onFocusChange: (Bool) -> Void = { _ in }
    var onPointer: (CGPoint?) -> Void = { _ in }
    var onKey: (CanvasKey) -> Void = { _ in }

    private let imageLayer = CALayer()
    private var image: CGImage?
    private var transform = ViewportTransform()
    private var lastDragPoint: CGPoint?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.magnificationFilter = .nearest
        imageLayer.minificationFilter = .linear
        imageLayer.contentsGravity = .resize
        imageLayer.isOpaque = true
        layer?.addSublayer(imageLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Updates the layer only when the image or the transform actually changed.
    func show(_ newImage: CGImage?, transform newTransform: ViewportTransform) {
        let imageChanged = newImage !== image
        guard imageChanged || newTransform != transform else { return }
        image = newImage
        transform = newTransform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if imageChanged { imageLayer.contents = newImage }
        imageLayer.isHidden = newImage == nil
        if let newImage {
            imageLayer.frame = transform.imageFrame(image: CGSize(width: newImage.width, height: newImage.height),
                                                    view: bounds.size)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        // Publish outside AppKit's layout pass (it can run inside a SwiftUI update).
        Task { @MainActor [weak self] in self?.viewport?.setViewSize(size) }
        if let image {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.frame = transform.imageFrame(image: CGSize(width: image.width, height: image.height), view: size)
            CATransaction.commit()
        }
    }

    // MARK: Focus

    override func becomeFirstResponder() -> Bool {
        onFocusChange(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        onFocusChange(false)
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Take keyboard focus when the window opens so ←/→/M work at once.
        if let window, window.firstResponder === window || window.firstResponder == nil {
            window.makeFirstResponder(self)
        }
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow,
                                                         .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func point(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func reportPointer(_ event: NSEvent) {
        guard let image else { return onPointer(nil) }
        let q = transform.imagePoint(fromView: point(event), view: bounds.size)
        let inside = q.x >= 0 && q.y >= 0 && q.x < CGFloat(image.width) && q.y < CGFloat(image.height)
        onPointer(inside ? q : nil)
    }

    override func mouseMoved(with event: NSEvent) { reportPointer(event) }
    override func mouseExited(with event: NSEvent) { onPointer(nil) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            viewport?.zoomToFit()
            return
        }
        lastDragPoint = point(event)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(event)
        if let last = lastDragPoint {
            if last == p { return }
            NSCursor.closedHand.set()
            viewport?.pan(by: CGSize(width: p.x - last.x, height: p.y - last.y))
        }
        lastDragPoint = p
        reportPointer(event)
    }

    override func mouseUp(with event: NSEvent) {
        lastDragPoint = nil
        NSCursor.arrow.set()
    }

    /// Trackpad two-finger scroll pans (as everywhere on the Mac); a mouse wheel, or scrolling with ⌘ or ⌥
    /// held, zooms around the pointer.
    override func scrollWheel(with event: NSEvent) {
        let zoomModifiers = !event.modifierFlags.intersection([.command, .option]).isEmpty
        if event.hasPreciseScrollingDeltas && !zoomModifiers {
            viewport?.pan(by: CGSize(width: event.scrollingDeltaX, height: -event.scrollingDeltaY))
        } else {
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 8)
            guard delta != 0 else { return }
            viewport?.zoom(by: pow(1.01, delta), anchor: point(event))
        }
        reportPointer(event)
    }

    override func magnify(with event: NSEvent) {
        viewport?.zoom(by: 1 + event.magnification, anchor: point(event))
        reportPointer(event)
    }

    override func smartMagnify(with event: NSEvent) {
        guard let viewport else { return }
        if viewport.isFitting {
            viewport.zoom(to: 1, anchor: point(event))
        } else {
            viewport.zoomToFit()
        }
    }

    // MARK: Keys (fallback when the menu does not claim them)

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 123 where flags.subtracting([.function, .numericPad]).isEmpty: onKey(.previousSlice)
        case 124 where flags.subtracting([.function, .numericPad]).isEmpty: onKey(.nextSlice)
        default:
            let chars = event.charactersIgnoringModifiers?.lowercased()
            if flags.isEmpty, chars == "m" {
                onKey(.toggleProjection)
            } else if flags == .command, chars == "=" {
                onKey(.zoomIn)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}
