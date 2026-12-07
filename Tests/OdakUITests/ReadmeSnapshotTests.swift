import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// Screenshots for the README, rendered from the real views over `ReadmeSample` (synthetic fluorescent cells):
/// English, dark (the batch sheet light), at 2×: the main window 1280 points wide (1280 × 800 content plus the
/// toolbar), the batch sheet and Settings at their natural size. They go to the `readme` folder of
/// `SnapshotTests.outputDirectory`, so CI uploads them with the other snapshots (`ui-snapshots` artifact).
///
/// Unlike `SnapshotTests` these host the views in titled windows on screen and capture the window frame, so
/// the title bar and the SwiftUI toolbar are in the picture. Two things `cacheDisplay` cannot draw are
/// composited in from the same window: the canvas (a Core Animation layer whose contents is the rendered
/// `CGImage`; drawn with the "lighten" blend so the SwiftUI overlays on the black canvas stay on top) and an
/// attached sheet (its own window, drawn at its frame with a shadow). The test runner is not the active app on
/// CI, so `ShotWindow` claims to be key and main and to have the active appearance (coloured traffic lights,
/// accent-coloured prominent button) and the runner asks to be activated; `activeChrome` reports whether it took.
final class ReadmeSnapshotTests: XCTestCase {
    static let windowSize = CGSize(width: 1280, height: 800)
    static let scale: CGFloat = 2

    private var dir: URL!
    private var defaultsSuite = ""
    private var defaults: UserDefaults!
    private let l10n = L10n(code: "en")

    static var outputDirectory: URL {
        SnapshotTests.outputDirectory.appendingPathComponent("readme", isDirectory: true)
    }

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-readme-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaultsSuite = "odak-readme-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    // MARK: Sample document

    private struct Sample {
        let url: URL
        let model: WindowModel
        let document: OpenDocument
        let recents: RecentFiles
    }

    /// Writes `ReadmeSample` and opens it as the app does (auto-contrast on open), waiting for the first frame.
    @MainActor
    private func openSample() throws -> Sample {
        let url = dir.appendingPathComponent(ReadmeSample.fileName)
        try ReadmeSample.write(to: url)
        let recents = RecentFiles(defaults: UserDefaults(suiteName: "odak-readme-\(UUID().uuidString)")!)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService(), autoContrastOnOpen: true),
                                recents: recents, exportStore: ExportSettingsStore(defaults: defaults))
        let done = expectation(description: "open")
        Task { @MainActor in
            await model.load(url)
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        let document = try XCTUnwrap(model.document)
        spin(10) { model.canvas.imageRevision != nil }
        return Sample(url: url, model: model, document: document, recents: recents)
    }

    @MainActor
    private func close(_ sample: Sample) {
        let done = expectation(description: "close")
        Task { @MainActor in
            await sample.model.close()
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    // MARK: Windows

    /// Never moved or shrunk to fit the (possibly small) screen of a CI runner, and drawn as the active window:
    /// key and main, plus AppKit's (private) active-appearance queries the title bar and controls draw from
    /// (test-only; the app never does this).
    private final class ShotWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        @objc func _hasActiveAppearance() -> Bool { true }
        @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
        @objc func _hasKeyAppearance() -> Bool { true }
        @objc func _hasMainAppearance() -> Bool { true }
    }

    /// Asks for the active app with `window` key and tells the window's views it became key and main, so the
    /// chrome is drawn active. Best effort: logs what took.
    @MainActor
    private func activate(_ window: NSWindow) {
        let app = NSApplication.shared
        if app.activationPolicy() != .regular { _ = app.setActivationPolicy(.regular) }
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        spin(0.5) { app.isActive }
        print("README: app active \(app.isActive), key \(window.isKeyWindow), main \(window.isMainWindow)")
    }

    /// Hosts `view` in an on-screen window: titled (with the SwiftUI toolbar) or borderless.
    /// `size` nil uses the view's natural (fitting) size.
    @MainActor
    private func host<V: View>(_ view: V, size: CGSize?, dark: Bool, titled: Bool) -> NSWindow {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = view
            .localized(l10n)
            .defaultAppStorage(defaults)
            .frame(width: size?.width, height: size?.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.controlActiveState, .key)
        let hosting = NSHostingView(rootView: root)
        hosting.appearance = appearance
        // Toolbars only: the window title is hidden in the app too (`WindowConfigurator`); the toolbar shows it.
        if titled { hosting.sceneBridgingOptions = [.toolbars] }
        let contentSize = size ?? hosting.fittingSize
        let style: NSWindow.StyleMask = titled ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                                               : [.borderless]
        let window = ShotWindow(contentRect: CGRect(origin: CGPoint(x: 20, y: 20), size: contentSize),
                                styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hosting
        window.setFrame(CGRect(origin: CGPoint(x: 20, y: 20), size: contentSize), display: true)
        window.orderFrontRegardless()
        activate(window)
        return window
    }

    @MainActor
    private func dispose(_ window: NSWindow) {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.orderOut(nil)
        window.close()
        spin(0.2)
    }

    /// Runs the main run loop for `seconds`, or until `done` holds (checked every 50 ms).
    @MainActor
    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// Lets a hosted main window settle: the current revision on the canvas, thumbnails and histograms loaded.
    @MainActor
    private func settle(_ sample: Sample, window: NSWindow) {
        spin(1.0)
        spin(15) {
            sample.model.canvas.imageRevision == sample.document.revision
                && (sample.model.thumbnails?.loadingCount ?? 0) == 0
        }
        // As the app's `WindowConfigurator` does: the toolbar's centred title replaces the window's own.
        window.titleVisibility = .hidden
        spin(1.0)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    // MARK: Capture

    /// The whole window (title bar and toolbar included for a titled window) at `scale`.
    @MainActor
    private func capture(_ window: NSWindow) throws -> CGImage {
        let view = try XCTUnwrap(window.contentView?.superview ?? window.contentView)
        return try capture(view: view)
    }

    @MainActor
    private func capture(view: NSView) throws -> CGImage {
        let bounds = view.bounds
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                                                 pixelsWide: Int(bounds.width * Self.scale),
                                                 pixelsHigh: Int(bounds.height * Self.scale),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        return try XCTUnwrap(rep.cgImage)
    }

    private struct Layer {
        var image: CGImage
        /// Window coordinates (points, origin bottom left).
        var frame: CGRect
        var lighten = false
        var shadow = false
        var cornerRadius: CGFloat = 0
    }

    /// `base` (a window capture) with `layers` drawn over it.
    @MainActor
    private func compose(_ base: CGImage, _ layers: [Layer]) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        ctx.scaleBy(x: Self.scale, y: Self.scale)
        for layer in layers {
            ctx.saveGState()
            if layer.lighten {
                ctx.setBlendMode(.lighten)
                ctx.interpolationQuality = .none
            }
            if layer.shadow {
                ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 28,
                              color: CGColor(gray: 0, alpha: 0.55))
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            if layer.cornerRadius > 0 {
                ctx.addPath(CGPath(roundedRect: layer.frame, cornerWidth: layer.cornerRadius,
                                   cornerHeight: layer.cornerRadius, transform: nil))
                ctx.clip()
            }
            ctx.draw(layer.image, in: layer.frame)
            if layer.shadow { ctx.endTransparencyLayer() }
            ctx.restoreGState()
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    /// The canvas of `window`'s viewer as a layer: the rendered image where the canvas layer shows it.
    @MainActor
    private func canvasLayer(in window: NSWindow, model: WindowModel) throws -> Layer {
        let canvas = try XCTUnwrap(Self.find(CanvasNSView.self, in: window.contentView), "no canvas in the window")
        let image = try XCTUnwrap(model.canvas.image, "nothing rendered")
        let rect = canvas.convert(canvas.bounds, to: nil)
        let shown = canvas.layer?.sublayers?.first(where: { $0.contents != nil })?.frame
        let fit = shown ?? ViewportTransform().imageFrame(image: CGSize(width: image.width, height: image.height),
                                                          view: canvas.bounds.size)
        // Clip to the canvas: draw the image inside it, offset into window coordinates.
        let frame = fit.offsetBy(dx: rect.minX, dy: rect.minY)
        return try Layer(image: clipped(image, frame: frame, to: rect), frame: rect, lighten: true)
    }

    /// `image` drawn at `frame` and cut to `rect` (all window points), as an image covering `rect` at `scale`.
    private func clipped(_ image: CGImage, frame: CGRect, to rect: CGRect) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(rect.width * Self.scale),
                                          height: Int(rect.height * Self.scale), bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.scaleBy(x: Self.scale, y: Self.scale)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: frame.offsetBy(dx: -rect.minX, dy: -rect.minY))
        return try XCTUnwrap(ctx.makeImage())
    }

    @MainActor
    static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for sub in view.subviews {
            if let match = find(type, in: sub) { return match }
        }
        return nil
    }

    @MainActor
    private func save(_ image: CGImage, _ name: String, minBytes: Int = 20_000) throws {
        let out = Self.outputDirectory
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: out.appendingPathComponent(name))
        XCTAssertGreaterThan(png.count, minBytes, name)
        print("README: wrote \(name) (\(image.width)×\(image.height) px, \(png.count) bytes)")
    }

    // MARK: Shots

    /// The main window: grouped sidebar, composite image, inspector on Channels, Z bar.
    @MainActor
    func testReadmeMain() throws {
        startMCP()
        defer { stopMCP() }
        let sample = try openSample()
        sample.model.showInspector = true
        sample.model.inspectorTab = .channels
        sample.model.setZ(3)
        let window = host(MainWindow(fileURL: .constant(sample.url), model: sample.model, recents: sample.recents,
                                       coordinator: OpenCoordinator()),
                            size: Self.windowSize, dark: true, titled: true)
        settle(sample, window: window)
        let image = try compose(capture(window), [canvasLayer(in: window, model: sample.model)])
        try save(image, "readme-main-dark.png")
        dispose(window)
        close(sample)
    }

    /// The unified toolbar on its own (Main board, "Unified toolbar"), dark and light: one bar across the image and
    /// the inspector, Export at the window's right edge. The strip is the top of the main window down to the
    /// content's top edge.
    @MainActor
    func testReadmeToolbar() throws {
        let sample = try openSample()
        sample.model.showInspector = true
        sample.model.inspectorTab = .channels
        sample.model.setZ(3)
        for dark in [true, false] {
            let window = host(MainWindow(fileURL: .constant(sample.url), model: sample.model,
                                         recents: sample.recents, coordinator: OpenCoordinator()),
                              size: Self.windowSize, dark: dark, titled: true)
            settle(sample, window: window)
            // No `.inspector` column: the inspector sits inside the detail column, under the one toolbar.
            let canvas = try XCTUnwrap(Self.find(CanvasNSView.self, in: window.contentView))
            XCTAssertLessThanOrEqual(canvas.convert(canvas.bounds, to: nil).maxX, Self.windowSize.width - 280)
            let full = try capture(window)
            let toolbarHeight = window.frame.height - window.contentLayoutRect.height
            XCTAssertGreaterThan(toolbarHeight, 30)
            let strip = try XCTUnwrap(full.cropping(to: CGRect(x: 0, y: 0, width: full.width,
                                                              height: Int(toolbarHeight * Self.scale))))
            try save(strip, "readme-toolbar-\(dark ? "dark" : "light").png", minBytes: 5_000)
            dispose(window)
        }
        close(sample)
    }

    /// Clipping overlay on and the green channel soloed (chip on the canvas, inspector on Channels).
    @MainActor
    func testReadmeClippingSolo() throws {
        startMCP()
        defer { stopMCP() }
        let sample = try openSample()
        let doc = sample.document
        sample.model.showInspector = true
        sample.model.inspectorTab = .channels
        sample.model.setZ(3)
        try doc.setChannel(1, min: 2, max: 150)
        sample.model.soloChannel(1)
        doc.clippingOverlay = true
        let window = host(MainWindow(fileURL: .constant(sample.url), model: sample.model, recents: sample.recents,
                                       coordinator: OpenCoordinator()),
                            size: Self.windowSize, dark: true, titled: true)
        settle(sample, window: window)
        XCTAssertEqual(doc.soloedChannel, 1)
        let image = try compose(capture(window), [canvasLayer(in: window, model: sample.model)])
        try save(image, "readme-clipping-solo-dark.png")
        dispose(window)
        close(sample)
    }

    /// ⌘K over the main window with "max" typed.
    @MainActor
    func testReadmePalette() throws {
        startMCP()
        defer { stopMCP() }
        let sample = try openSample()
        sample.model.showInspector = true
        sample.model.inspectorTab = .channels
        sample.model.setZ(3)
        let window = host(MainWindow(fileURL: .constant(sample.url), model: sample.model, recents: sample.recents,
                                       coordinator: OpenCoordinator()),
                            size: Self.windowSize, dark: true, titled: true)
        settle(sample, window: window)
        sample.model.showCommandPalette = true
        spin(3) { window.attachedSheet != nil }
        spin(1.0)

        var layers = try [canvasLayer(in: window, model: sample.model)]
        var standalone: NSWindow?
        if let sheet = window.attachedSheet {
            try type("max", in: sheet.contentView)
            spin(0.8)
            let frame = sheet.frame.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
            try layers.append(Layer(image: capture(sheet), frame: frame, shadow: true))
        } else {
            // No sheet in this session: the palette's own view, placed where the sheet hangs.
            let palette = host(CommandPalette(window: sample.model, l10n: l10n), size: nil, dark: true,
                               titled: false)
            standalone = palette
            spin(0.5)
            try type("max", in: palette.contentView)
            spin(0.8)
            let size = palette.frame.size
            let frame = CGRect(x: (Self.windowSize.width - size.width) / 2, y: Self.windowSize.height - 52 - size.height,
                               width: size.width, height: size.height)
            try layers.append(Layer(image: capture(palette), frame: frame, shadow: true, cornerRadius: 10))
        }
        let image = try compose(capture(window), layers)
        try save(image, "readme-palette-dark.png")
        if let standalone { dispose(standalone) }
        sample.model.showCommandPalette = false
        dispose(window)
        close(sample)
    }

    /// Types `text` into the palette's search field, as the field's delegate would see it.
    @MainActor
    private func type(_ text: String, in view: NSView?) throws {
        let field = try XCTUnwrap(Self.find(PaletteField.FocusingTextField.self, in: view), "no palette field")
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    /// The batch export sheet for three selected series. A sheet is its own window, so this is the sheet's view
    /// on its own at its natural size (light).
    @MainActor
    func testReadmeBatchExport() throws {
        let sample = try openSample()
        sample.model.setSelection([0, 1, 3])
        XCTAssertEqual(sample.model.selection.count, 3)
        spin(5) { (sample.model.thumbnails?.loadingCount ?? 0) == 0 }
        let window = host(BatchExportSheet(window: sample.model, document: sample.document), size: nil,
                            dark: false, titled: false)
        spin(1.5)
        try save(capture(window), "readme-batch-export-light.png")
        dispose(window)
        close(sample)
    }

    /// Starts the app's own MCP server (`MCPController.shared`, as at launch) so the sidebar dot and Settings ▸
    /// Agents show it running; `stopMCP()` stops it again before the test ends.
    @MainActor
    private func startMCP() {
        let controller = MCPController.shared
        controller.start()
        let started = expectation(description: "mcp")
        Task { @MainActor in
            await controller.waitUntilSettled()
            started.fulfill()
        }
        wait(for: [started], timeout: 20)
    }

    @MainActor
    private func stopMCP() {
        MCPController.shared.stop()
    }

    /// Settings ▸ Agents, in a Settings-style window (toolbar tabs), with the server running.
    @MainActor
    func testReadmeAgents() throws {
        startMCP()
        defer { stopMCP() }
        let appearance = NSAppearance(named: .darkAqua)
        func tab<V: View>(_ title: String, _ symbol: String, _ view: V) -> NSTabViewItem {
            let host = NSHostingController(rootView: AnyView(view.localized(l10n).defaultAppStorage(defaults)
                .frame(width: 600)))
            host.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: host)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            return item
        }
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        tabs.addTabViewItem(tab(l10n["General"], "gearshape", GeneralSettings()))
        tabs.addTabViewItem(tab(l10n["Agents"], "point.3.connected.trianglepath.dotted",
                                AgentsSettings(bridgePath: "/Applications/Odak.app/Contents/MacOS/odak-mcp")))
        tabs.addTabViewItem(tab(l10n["Export (Settings tab)"], "square.and.arrow.up", ExportSettingsTab(store: store)))
        tabs.selectedTabViewItemIndex = 1
        let window = ShotWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.title = l10n["Agents"]
        window.setFrameOrigin(CGPoint(x: 20, y: 20))
        window.orderFrontRegardless()
        activate(window)
        spin(1.5)
        try save(capture(window), "readme-agents-dark.png")
        dispose(window)
    }
}
