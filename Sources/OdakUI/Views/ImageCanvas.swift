import SwiftUI
import AppKit
import QuartzCore

/// Keys the canvas handles itself while it has keyboard focus (the View menu offers the same commands and
/// shows these single-key shortcuts only while the canvas is focused, owner decision 1).
enum CanvasKey: Equatable {
    case previousSlice, nextSlice, toggleProjection, zoomIn, toggleClipping, exitSolo

    /// Plain keys the canvas handles while it is first responder (the menu's single-key shortcuts' fallback).
    static func plainKey(keyCode: UInt16, characters: String?, flags: NSEvent.ModifierFlags) -> CanvasKey? {
        let flags = flags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad, .capsLock])
        guard flags.isEmpty else { return nil }
        switch keyCode {
        case 123: return .previousSlice
        case 124: return .nextSlice
        case 53: return .exitSolo   // Esc
        default:
            switch characters?.lowercased() {
            case "m": return .toggleProjection
            case "s": return .toggleClipping
            default: return nil
            }
        }
    }

    /// ⌘= zooms in, a hidden alias of View ▸ Zoom In (⌘+), as in Preview: on most layouts "+" needs Shift.
    static func keyEquivalent(characters: String?, flags: NSEvent.ModifierFlags) -> CanvasKey? {
        let flags = flags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad, .capsLock])
        return flags == .command && characters == "=" ? .zoomIn : nil
    }
}

/// Whether the canvas has keyboard focus in the key window: (first responder, window is key, sheet attached).
typealias CanvasFocusHandler = (_ firstResponder: Bool, _ windowIsKey: Bool, _ hasAttachedSheet: Bool) -> Void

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
    var onFocusChange: CanvasFocusHandler = { _, _, _ in }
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
    var onFocusChange: CanvasFocusHandler = { _, _, _ in }
    var onPointer: (CGPoint?) -> Void = { _ in }
    var onKey: (CanvasKey) -> Void = { _ in }

    private let imageLayer = CALayer()
    private var image: CGImage?
    private var transform = ViewportTransform()
    private var lastDragPoint: CGPoint?
    private var tracking: NSTrackingArea?
    private var isFirstResponder = false
    private weak var observedWindow: NSWindow?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.magnificationFilter = .nearest
        // Trilinear (mipmapped) when zoomed out, so dense puncta do not alias into noise.
        imageLayer.minificationFilter = .trilinear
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
        isFirstResponder = true
        reportFocus()
        return true
    }

    override func resignFirstResponder() -> Bool {
        isFirstResponder = false
        reportFocus()
        return true
    }

    /// Reports focus as the menu needs it: first responder in a key window without a sheet. A sheet (the Open
    /// panel, an export sheet) or another window becoming key turns the single-key shortcuts off.
    private func reportFocus() {
        onFocusChange(isFirstResponder, window?.isKeyWindow ?? false, window?.attachedSheet != nil)
    }

    private static let windowNotifications: [Notification.Name] = [
        NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
    ]

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let observedWindow, observedWindow !== newWindow {
            for name in Self.windowNotifications {
                NotificationCenter.default.removeObserver(self, name: name, object: observedWindow)
            }
            self.observedWindow = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            isFirstResponder = false
            reportFocus()
            return
        }
        if window !== observedWindow {
            observedWindow = window
            for name in Self.windowNotifications {
                NotificationCenter.default.addObserver(self, selector: #selector(windowStateChanged(_:)),
                                                       name: name, object: window)
            }
        }
        // Take keyboard focus when the window opens so ←/→/M work at once.
        if window.firstResponder === window || window.firstResponder == nil {
            window.makeFirstResponder(self)
        }
        reportFocus()
    }

    @objc private func windowStateChanged(_ notification: Notification) {
        // willBeginSheet arrives before `attachedSheet` is set: the sheet is about to be attached.
        if notification.name == NSWindow.willBeginSheetNotification {
            onFocusChange(isFirstResponder, false, true)
        } else {
            reportFocus()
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

    // MARK: Keys

    /// Fallback for ←/→/M/S when the menu does not claim them, and Esc (leave solo).
    override func keyDown(with event: NSEvent) {
        if let key = CanvasKey.plainKey(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
                                        flags: event.modifierFlags) {
            onKey(key)
        } else {
            super.keyDown(with: event)
        }
    }

    /// The hidden ⌘= alias for Zoom In. Key equivalents reach every view of the key window, so it works
    /// wherever focus is in the window, and never while a sheet or another window is key.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, image != nil,
           let key = CanvasKey.keyEquivalent(characters: event.charactersIgnoringModifiers, flags: event.modifierFlags) {
            onKey(key)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
