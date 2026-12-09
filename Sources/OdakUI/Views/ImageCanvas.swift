import SwiftUI
import AppKit
import QuartzCore
import LIFRender

/// Keys the canvas handles itself while it has keyboard focus (the View menu offers the same commands and
/// shows these single-key shortcuts only while the canvas is focused, owner decision 1).
enum CanvasKey: Equatable {
    case previousSlice, nextSlice, toggleProjection, zoomIn, toggleClipping, exitSolo, toggleAnalysisOverlay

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
            case "a": return .toggleAnalysisOverlay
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

/// A pointer event on the image for cell editing and selection (CellEditing board).
enum CanvasPointerPhase: Equatable {
    case move, down, drag, up
    /// A press the editor did not take, released without panning.
    case click
}

/// Takes pointer events (image coordinates, pixels, y down; may lie outside the image) and keys before the canvas
/// pans or handles them itself.
@MainActor
protocol CanvasEditing: AnyObject {
    /// `.down` returns true to take the gesture (no pan); the taken gesture's `.drag` and `.up` follow.
    func canvasPointer(_ phase: CanvasPointerPhase, at q: CGPoint, clickCount: Int, modifiers: NSEvent.ModifierFlags) -> Bool
    /// True when the key was handled.
    func canvasKey(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool
    /// The pointer over the image (nil: the arrow).
    var canvasCursor: NSCursor? { get }
}

/// Whether the canvas has keyboard focus in the key window: (first responder, window is key, sheet attached).
typealias CanvasFocusHandler = (_ firstResponder: Bool, _ windowIsKey: Bool, _ hasAttachedSheet: Bool) -> Void

/// The viewport: shows the latest rendered composite, or the split view's tiles, and handles zoom and pan.
///
/// Implementation choice: one `CALayer` per tile whose `contents` is the rendered `CGImage` (one tile, the whole
/// view, for the composite), positioned by the shared zoom/pan transform, with `magnificationFilter = .nearest` so
/// magnified pixels stay square (scientific accuracy). Core Animation uploads each image to the GPU once per new
/// image and composites zoom/pan changes without any drawing on our side: no `MTKView`, no shaders, no display
/// link, nothing runs while the image is idle. (Rendering itself already happens on the GPU in `RenderService`; an
/// `MTKView` here would only add a second upload path and a draw loop for what are textured quads.) The split view
/// is the same view with more tiles, so keyboard focus and the single-key shortcuts survive switching modes.
struct ImageCanvas: NSViewRepresentable {
    let image: CGImage?
    /// The split view's tile images in grid order; nil for the composite.
    var tiles: [CGImage]? = nil
    @ObservedObject var viewport: ViewportModel
    var accessibilityLabel: String
    var onFocusChange: CanvasFocusHandler = { _, _, _ in }
    var onPointer: (CGPoint?) -> Void = { _ in }
    /// The split tile under the pointer (nil: the composite, or no tile); reported just before `onPointer`.
    var onPointerTile: (Int?) -> Void = { _ in }
    var onKey: (CanvasKey) -> Void = { _ in }
    /// A double-click on split tile `index`.
    var onTileDoubleClick: (Int) -> Void = { _ in }
    /// Cell editing and selection on the image.
    var editing: CanvasEditing? = nil

    func makeNSView(context: Context) -> CanvasNSView {
        CanvasNSView(frame: .zero)
    }

    func updateNSView(_ view: CanvasNSView, context: Context) {
        view.viewport = viewport
        view.onFocusChange = onFocusChange
        view.onPointer = onPointer
        view.onPointerTile = onPointerTile
        view.onKey = onKey
        view.onTileDoubleClick = onTileDoubleClick
        view.editing = editing
        view.setAccessibilityLabel(accessibilityLabel)
        if let tiles {
            view.show(tiles: tiles, transform: viewport.transform)
        } else {
            view.show(image, transform: viewport.transform)
        }
    }
}

final class CanvasNSView: NSView {
    static let gutter = SplitGrid.gutter

    var viewport: ViewportModel?
    var onFocusChange: CanvasFocusHandler = { _, _, _ in }
    var onPointer: (CGPoint?) -> Void = { _ in }
    var onPointerTile: (Int?) -> Void = { _ in }
    var onKey: (CanvasKey) -> Void = { _ in }
    var onTileDoubleClick: (Int) -> Void = { _ in }
    weak var editing: CanvasEditing?
    /// The current press was taken by `editing`; and whether the canvas panned during it.
    private var editGesture = false
    private var panned = false
    private var editCursorShown = false

    /// One tile: a clipping container at the tile's frame, the image inside it, the mirrored hover marker.
    private final class Tile {
        let container = CALayer()
        let imageLayer = CALayer()
        let marker = CAShapeLayer()
        let markerShadow = CAShapeLayer()
        var image: CGImage?

        init() {
            container.masksToBounds = true
            container.backgroundColor = NSColor.black.cgColor
            imageLayer.magnificationFilter = .nearest
            // Trilinear (mipmapped) when zoomed out, so dense puncta do not alias into noise.
            imageLayer.minificationFilter = .trilinear
            imageLayer.contentsGravity = .resize
            imageLayer.isOpaque = true
            container.addSublayer(imageLayer)
            // The mirrored crosshair (SplitView board): a 15-point plus with a gap, white over a black outline.
            let path = CGMutablePath()
            for (a, b) in [((7.5, 1.0), (7.5, 6.0)), ((7.5, 9.0), (7.5, 14.0)), ((1.0, 7.5), (6.0, 7.5)),
                           ((9.0, 7.5), (14.0, 7.5))] {
                path.move(to: CGPoint(x: a.0 - 7.5, y: a.1 - 7.5))
                path.addLine(to: CGPoint(x: b.0 - 7.5, y: b.1 - 7.5))
            }
            for (layer, color, width) in [(markerShadow, NSColor.black, CGFloat(3)), (marker, NSColor.white, 1.3)] {
                layer.path = path
                layer.strokeColor = color.cgColor
                layer.lineWidth = width
                layer.lineCap = .round
                layer.fillColor = nil
                layer.isHidden = true
                layer.bounds = CGRect(x: -7.5, y: -7.5, width: 15, height: 15)
                container.addSublayer(layer)
            }
        }
    }

    private let gridLayer = CALayer()
    private var tileViews: [Tile] = []
    private var isSplit = false
    private var transform = ViewportTransform()
    /// Tile frames in view coordinates (origin bottom-left); the whole bounds for the composite.
    private var frames: [CGRect] = []
    private var layoutKey: LayoutKey?
    private var lastDragPoint: CGPoint?
    /// The tile a drag or scroll gesture started in.
    private var gestureTile = 0
    private var tracking: NSTrackingArea?
    private var isFirstResponder = false
    private weak var observedWindow: NSWindow?

    private struct LayoutKey: Equatable {
        var split: Bool
        var count: Int
        var imageSize: CGSize
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor.black.cgColor
        gridLayer.backgroundColor = SplitGrid.gutterColor
        gridLayer.isHidden = true
        layer?.addSublayer(gridLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The first image shown (the composite, or the first tile).
    var image: CGImage? { tileViews.first?.image }

    /// Composite: one image filling the view. Updates layers only when something changed.
    func show(_ newImage: CGImage?, transform newTransform: ViewportTransform) {
        update(images: newImage.map { [$0] } ?? [], split: false, transform: newTransform)
    }

    /// Split view: one tile per image, laid out by `SplitGrid` with the image's shape.
    func show(tiles: [CGImage], transform newTransform: ViewportTransform) {
        update(images: tiles, split: true, transform: newTransform)
    }

    private func update(images: [CGImage], split: Bool, transform newTransform: ViewportTransform) {
        let imagesChanged = images.count != tileViews.count
            || zip(images, tileViews).contains { $0 !== $1.image } || split != isSplit
        guard imagesChanged || newTransform != transform else { return }
        transform = newTransform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if imagesChanged {
            isSplit = split
            while tileViews.count < images.count {
                let tile = Tile()
                layer?.addSublayer(tile.container)
                tileViews.append(tile)
            }
            while tileViews.count > images.count {
                tileViews.removeLast().container.removeFromSuperlayer()
            }
            for (tile, image) in zip(tileViews, images) where tile.image !== image {
                tile.image = image
                tile.imageLayer.contents = image
            }
            relayout()
        } else {
            placeImages()
        }
        CATransaction.commit()
    }

    /// Recomputes the tile frames for the bounds, and tells the viewport the tile size (re-fitted when the layout
    /// itself changed: another view mode or tile count).
    private func relayout() {
        let size = bounds.size
        let imageSize = image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        if isSplit {
            let aspect = imageSize.height > 0 ? imageSize.width / imageSize.height : nil
            frames = SplitGrid.frames(count: tileViews.count, in: size, gutter: Self.gutter, aspect: aspect)
                .map { CGRect(x: $0.minX, y: size.height - $0.maxY, width: $0.width, height: $0.height) }
        } else {
            frames = tileViews.isEmpty ? [] : [CGRect(origin: .zero, size: size)]
        }
        for (tile, frame) in zip(tileViews, frames) {
            tile.container.frame = frame
            tile.container.isHidden = frame.width < 1 || frame.height < 1
        }
        if isSplit, let first = frames.first {
            gridLayer.frame = frames.dropFirst().reduce(first) { $0.union($1) }
            gridLayer.isHidden = false
        } else {
            gridLayer.isHidden = true
        }
        placeImages()
        let tileSize = isSplit ? (frames.first?.size ?? .zero) : size
        let key = LayoutKey(split: isSplit, count: tileViews.count, imageSize: imageSize)
        let refit = layoutKey != nil && layoutKey != key && !tileViews.isEmpty
        if !tileViews.isEmpty { layoutKey = key }
        // Publish outside AppKit's layout pass (it can run inside a SwiftUI update).
        Task { @MainActor [weak self] in self?.viewport?.setLayout(canvas: size, tile: tileSize, refit: refit) }
    }

    private func placeImages() {
        for (tile, frame) in zip(tileViews, frames) {
            guard let image = tile.image else { continue }
            tile.imageLayer.isHidden = false
            tile.imageLayer.frame = transform.imageFrame(image: CGSize(width: image.width, height: image.height),
                                                         view: frame.size)
        }
        hideMarkers()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        relayout()
        CATransaction.commit()
    }

    /// The tiles as shown, for snapshot tests: each image's frame and its tile's clip, in view coordinates.
    var shownTiles: [(image: CGImage, frame: CGRect, clip: CGRect)] {
        zip(tileViews, frames).compactMap { tile, frame in
            guard let image = tile.image, !tile.container.isHidden else { return nil }
            let inner = tile.imageLayer.frame
            return (image, inner.offsetBy(dx: frame.minX, dy: frame.minY), frame)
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

    /// The tile under `p` (view coordinates), or nil in a gutter or outside the grid.
    private func tileIndex(at p: CGPoint) -> Int? {
        frames.firstIndex { $0.contains(p) }
    }

    /// `p` in the coordinates of tile `index` (origin at the tile's bottom-left).
    private func local(_ p: CGPoint, tile index: Int) -> CGPoint {
        guard frames.indices.contains(index) else { return p }
        return CGPoint(x: p.x - frames[index].minX, y: p.y - frames[index].minY)
    }

    private func tileSize(_ index: Int) -> CGSize {
        frames.indices.contains(index) ? frames[index].size : bounds.size
    }

    private func reportPointer(_ event: NSEvent) {
        let p = point(event)
        guard let image, let index = tileIndex(at: p) else {
            hideMarkers()
            return onPointer(nil)
        }
        let q = transform.imagePoint(fromView: local(p, tile: index), view: tileSize(index))
        let inside = q.x >= 0 && q.y >= 0 && q.x < CGFloat(image.width) && q.y < CGFloat(image.height)
        if inside, isSplit { showMarkers(at: q, except: index) } else { hideMarkers() }
        onPointerTile(isSplit ? index : nil)
        onPointer(inside ? q : nil)
    }

    /// The mirrored hover crosshair: the image point under the pointer, marked in every other tile (the pointer
    /// itself marks it in its own tile).
    private func showMarkers(at q: CGPoint, except hovered: Int) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, (tile, frame)) in zip(tileViews, frames).enumerated() {
            let hidden = i == hovered
            let v = Self.markerPoint(q, transform: transform, tileSize: frame.size)
            for layer in [tile.markerShadow, tile.marker] {
                layer.isHidden = hidden
                layer.position = v
            }
        }
        CATransaction.commit()
    }

    /// Where the mirrored crosshair goes for image point `q` (tile coordinates): the centre of the pixel the
    /// readout reports (`q` floored), so it never sits on a neighbouring pixel at high zoom.
    static func markerPoint(_ q: CGPoint, transform: ViewportTransform, tileSize: CGSize) -> CGPoint {
        transform.viewPoint(fromImage: CGPoint(x: q.x.rounded(.down) + 0.5, y: q.y.rounded(.down) + 0.5),
                            view: tileSize)
    }

    private func hideMarkers() {
        for tile in tileViews where !tile.marker.isHidden {
            tile.marker.isHidden = true
            tile.markerShadow.isHidden = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        reportPointer(event)
        guard let editing else { return }
        if let q = imagePoint(point(event)) { _ = editing.canvasPointer(.move, at: q, clickCount: 0, modifiers: event.modifierFlags) }
        updateEditCursor()
    }

    /// The image point under view point `p` (in its tile), or nil in a gutter or without an image.
    private func imagePoint(_ p: CGPoint) -> CGPoint? {
        guard image != nil, let index = tileIndex(at: p) else { return nil }
        return transform.imagePoint(fromView: local(p, tile: index), view: tileSize(index))
    }

    private func updateEditCursor() {
        if let cursor = editing?.canvasCursor {
            cursor.set()
            editCursorShown = true
        } else if editCursorShown {
            NSCursor.arrow.set()
            editCursorShown = false
        }
    }

    override func mouseExited(with event: NSEvent) {
        hideMarkers()
        onPointer(nil)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = point(event)
        panned = false
        editGesture = false
        if let editing, let q = imagePoint(p),
           editing.canvasPointer(.down, at: q, clickCount: event.clickCount, modifiers: event.modifierFlags) {
            editGesture = true
            return
        }
        if event.clickCount == 2 {
            if isSplit {
                if let index = tileIndex(at: p) { onTileDoubleClick(index) }
            } else {
                viewport?.zoomToFit()
            }
            return
        }
        gestureTile = tileIndex(at: p) ?? 0
        lastDragPoint = p
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(event)
        if editGesture {
            if let q = imagePoint(p) { _ = editing?.canvasPointer(.drag, at: q, clickCount: 0, modifiers: event.modifierFlags) }
            reportPointer(event)
            return
        }
        if let last = lastDragPoint, last != p { panned = true }
        if let last = lastDragPoint {
            if last == p { return }
            NSCursor.closedHand.set()
            viewport?.pan(by: CGSize(width: p.x - last.x, height: p.y - last.y))
        }
        lastDragPoint = p
        reportPointer(event)
    }

    override func mouseUp(with event: NSEvent) {
        let wasPress = lastDragPoint != nil
        lastDragPoint = nil
        NSCursor.arrow.set()
        if let editing, let q = imagePoint(point(event)) {
            if editGesture {
                _ = editing.canvasPointer(.up, at: q, clickCount: event.clickCount, modifiers: event.modifierFlags)
            } else if wasPress, !panned {
                _ = editing.canvasPointer(.click, at: q, clickCount: event.clickCount, modifiers: event.modifierFlags)
            }
        }
        editGesture = false
        updateEditCursor()
    }

    /// The zoom anchor for `event`: the pointer in its tile's coordinates (all tiles share one transform).
    private func anchor(_ event: NSEvent) -> CGPoint {
        let p = point(event)
        let index = tileIndex(at: p) ?? gestureTile
        return local(p, tile: index)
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
            viewport?.zoom(by: pow(1.01, delta), anchor: anchor(event))
        }
        reportPointer(event)
    }

    override func magnify(with event: NSEvent) {
        viewport?.zoom(by: 1 + event.magnification, anchor: anchor(event))
        reportPointer(event)
    }

    override func smartMagnify(with event: NSEvent) {
        guard let viewport else { return }
        if viewport.isFitting {
            viewport.zoom(to: 1, anchor: anchor(event))
        } else {
            viewport.zoomToFit()
        }
    }

    // MARK: Keys

    /// Fallback for ←/→/M/S when the menu does not claim them, and Esc (leave solo).
    override func keyDown(with event: NSEvent) {
        if editing?.canvasKey(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
                              modifiers: event.modifierFlags) == true {
            return
        }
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
