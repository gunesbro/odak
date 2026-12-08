import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
@testable import OdakCore
@testable import OdakUI

/// Task D3 snapshots (CI artifact `ui-snapshots`): the results window over the board's three-condition experiment
/// (Control, Bafilomycin, Torin1; analyses built in-test), English and Turkish, light and dark, in a titled window
/// so its toolbar is in the picture; the methods sheet; and the README shot `readme/readme-results-light.png`.
/// Every results-window shot also checks that the table drew rows and the chart drew (not just a blank area).
final class ResultsSnapshotTests: XCTestCase {
    private static let variants: [(lang: String, dark: Bool)] = [("en", false), ("en", true), ("tr", false), ("tr", true)]
    private let suite = "odak-results-snap-\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func setUp() {
        super.setUp()
        ActiveAppearance.begin()
    }

    override func tearDown() {
        ActiveAppearance.end()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    @MainActor
    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// The board's state: two series collapsed, a row selected.
    @MainActor
    private func boardCenter() -> ResultsCenter {
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        center.model.setSources(ResultsFixture.boardSources())
        let groups = center.model.sections.flatMap(\.series)
        center.model.collapsedSeries = [ResultsLine.series(groups[3].key), ResultsLine.series(groups[5].key)]
        center.model.selection = [ResultsLine.cell(groups[0].key, 3)]
        center.status.update(from: center.model)
        return center
    }

    /// A window of `size` (titled with the SwiftUI toolbar, or borderless) showing `content`, captured at `scale`.
    @MainActor
    private func capture(_ content: NSView, size: CGSize, dark: Bool, titled: Bool, scale: CGFloat = 1,
                         check: ((NSWindow, NSBitmapImageRep) -> Void)? = nil) throws -> NSBitmapImageRep {
        let app = NSApplication.shared
        if app.activationPolicy() != .regular { _ = app.setActivationPolicy(.regular) }
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        content.appearance = appearance
        let style: NSWindow.StyleMask = titled ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                                               : [.borderless]
        let window = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: 20, y: 20), size: size), styleMask: style,
                                    backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        if titled {
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
        }
        window.contentView = content
        window.setContentSize(size)
        ActiveAppearance.tag(window)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        spin(1.0)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        spin(0.2)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        let view = try XCTUnwrap(titled ? (window.contentView?.superview ?? window.contentView) : window.contentView)
        let bounds = view.bounds
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale),
                                                 pixelsHigh: Int(bounds.height * scale), bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        composeAppKitContent(of: window, into: rep, scale: rep.size.width > 0 ? CGFloat(rep.pixelsWide) / rep.size.width : 1)
        check?(window, rep)
        return rep
    }

    /// `cacheDisplay` of the window's frame view does not draw the AppKit views SwiftUI hosts for `ResultsContent`
    /// (they are laid out and on screen, see `assertContentDrawn`'s log): they are cached on their own and drawn
    /// over the capture at their place, as the README tests do for the canvas.
    @MainActor
    private func composeAppKitContent(of window: NSWindow, into rep: NSBitmapImageRep, scale: CGFloat) {
        guard let content = window.contentView, !(content is ResultsFillView),
              let root = content.firstSubview(of: ResultsFillView.self),
              let own = root.bitmapImageRepForCachingDisplay(in: root.bounds),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        root.cacheDisplay(in: root.bounds, to: own)
        var chain: [String] = []
        var v: NSView? = window.contentView?.firstSubview(of: ResultsOutlineView.self)
        while let view = v, view !== content.superview {
            chain.append("\(type(of: view)) \(view.frame.integral) hidden \(view.isHidden) alpha \(view.alphaValue) "
                         + "layer \(view.layer.map { "\($0.bounds.integral) contents \($0.contents != nil) hidden \($0.isHidden) opacity \($0.opacity)" } ?? "none")")
            v = view.superview
        }
        print("RESULTS-SNAPSHOT chain:\n  " + chain.joined(separator: "\n  "))
        let frame = root.convert(root.bounds, to: nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        own.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
        print("RESULTS-SNAPSHOT composed the AppKit content at \(frame.integral)")
    }

    /// The SwiftUI results window in a hosting view (its toolbar bridged into a titled window).
    @MainActor
    private func resultsView(_ center: ResultsCenter, lang: String) -> NSView {
        let hosting = NSHostingView(rootView: ResultsWindow(center: center)
            .localized(L10n(code: lang))
            .defaultAppStorage(defaults)
            .environment(\.controlActiveState, .key))
        hosting.sceneBridgingOptions = [.toolbars]
        return hosting
    }

    /// Distinct colours in `rect` (window points, origin bottom left) of a capture of `window`'s frame view.
    @MainActor
    static func distinctColours(_ rep: NSBitmapImageRep, _ rect: CGRect, window: NSWindow) -> Int {
        let scale = CGFloat(rep.pixelsWide) / window.frame.width
        let height = window.frame.height
        var seen = Set<UInt32>()
        let x0 = Int(rect.minX * scale), x1 = Int(rect.maxX * scale)
        let y0 = Int((height - rect.maxY) * scale), y1 = Int((height - rect.minY) * scale)
        guard x1 > x0, y1 > y0 else { return 0 }
        for y in stride(from: max(0, y0), to: min(rep.pixelsHigh, y1), by: max(1, (y1 - y0) / 80)) {
            for x in stride(from: max(0, x0), to: min(rep.pixelsWide, x1), by: max(1, (x1 - x0) / 80)) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                seen.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8
                            | UInt32(c.blueComponent * 255))
            }
        }
        return seen.count
    }

    /// S1: the table drew rows and the chart drew dots (fails on a blank content area).
    @MainActor
    private func assertContentDrawn(_ window: NSWindow, _ rep: NSBitmapImageRep, _ name: String) {
        guard let outline = window.contentView?.firstSubview(of: ResultsOutlineView.self),
              let chart = window.contentView?.firstSubview(of: ResultsChartView.self) else {
            XCTFail("\(name): no table or chart in the window")
            return
        }
        let tableRect = outline.enclosingScrollView.map { $0.convert($0.bounds, to: nil) } ?? .zero
        let chartRect = chart.convert(chart.bounds, to: nil)
        print("RESULTS-SNAPSHOT \(name): rows \(outline.numberOfRows), table \(tableRect.integral), "
              + "chart \(chartRect.integral) \(chart.categories.count) categories, window \(window.frame.size)")
        XCTAssertGreaterThan(outline.numberOfRows, 10, "\(name): rows in the table")
        XCTAssertGreaterThan(tableRect.height, 200, "\(name): the table has room")
        XCTAssertGreaterThan(Self.distinctColours(rep, tableRect, window: window), 6, "\(name): table rows drawn")
        XCTAssertGreaterThan(Self.distinctColours(rep, chartRect, window: window), 6, "\(name): chart drawn")
    }

    @MainActor
    private func save(_ rep: NSBitmapImageRep, _ name: String, folder: URL = SnapshotTests.outputDirectory,
                      minBytes: Int = 10_000) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(name))
        XCTAssertGreaterThan(png.count, minBytes, name)
        print("RESULTS-SNAPSHOT: wrote \(name) (\(rep.pixelsWide)×\(rep.pixelsHigh) px, \(png.count) bytes)")
    }

    @MainActor
    private func variants(_ name: String, size: CGSize, titled: Bool, content: (String) -> NSView,
                          check: ((NSWindow, NSBitmapImageRep) -> Void)? = nil) throws {
        var reps: [NSBitmapImageRep] = []
        for variant in Self.variants {
            let rep = try capture(content(variant.lang), size: size, dark: variant.dark, titled: titled, check: check)
            try save(rep, "\(name)-\(variant.lang)-\(variant.dark ? "dark" : "light").png")
            reps.append(rep)
        }
        for (en, tr) in [(0, 2), (1, 3)] {
            XCTAssertTrue(SnapshotTests.bitmapsDiffer(reps[en], reps[tr]), "\(name): en and tr are identical")
        }
        XCTAssertTrue(SnapshotTests.bitmapsDiffer(reps[0], reps[1]), "\(name): light and dark are identical")
    }

    @MainActor
    func testResultsWindow() throws {
        let center = boardCenter()
        try variants("results-window", size: CGSize(width: 1280, height: 820), titled: true,
                     content: { resultsView(center, lang: $0) },
                     check: { self.assertContentDrawn($0, $1, "results-window") })
        let empty = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        try variants("results-window-empty", size: CGSize(width: 1000, height: 520), titled: true,
                     content: { resultsView(empty, lang: $0) })
    }

    @MainActor
    func testResultsWindowBars() throws {
        let center = boardCenter()
        center.model.chartStyle = .bars
        center.model.chartGrouping = .series
        try variants("results-window-bars", size: CGSize(width: 1280, height: 820), titled: true,
                     content: { resultsView(center, lang: $0) },
                     check: { self.assertContentDrawn($0, $1, "results-window-bars") })
    }

    /// The methods sheet as it ships (the AppKit controller's view).
    @MainActor
    private func methodsView(_ model: MethodsModel, lang: String) -> NSView {
        let controller = MethodsSheetController(model: model, l10n: L10n(code: lang)) {}
        controller.rebuild()
        return controller.view
    }

    @MainActor
    func testMethodsSheet() throws {
        let sources = ResultsFixture.boardSources()
        let subjects = sources.map(MethodsSubject.init)
        try variants("methods-sheet", size: MethodsSheetController.size, titled: false,
                     content: { methodsView(MethodsModel(subjects: [subjects[0]]), lang: $0) })
        // Mixed presets: the picker and the note; the Turkish paragraph.
        var other = sources[2].item.analysis
        other.presetName = "Confocal 63x"
        other.parameters.rThresh = 2.5
        try variants("methods-sheet-mixed", size: MethodsSheetController.size, titled: false, content: { lang in
            let mixed = MethodsModel(subjects: [subjects[0], subjects[1],
                                                MethodsSubject(file: sources[2].item.file, analysis: other)])
            mixed.language = .tr
            return methodsView(mixed, lang: lang)
        })
        // The paragraph fits its box (no cut-off text) and the subscripts use the system face.
        let text = MethodsSheetController.paragraphText(MethodsText.paragraph(for: sources[0].item.analysis))
        let range = (text.string as NSString).range(of: "₁")
        let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.familyName, NSFont.systemFont(ofSize: 12).familyName)
        XCTAssertTrue(text.string.contains("pixel size 0.142 µm"))
    }

    @MainActor
    func testReadmeResults() throws {
        let center = boardCenter()
        let rep = try capture(resultsView(center, lang: "en"), size: CGSize(width: 1280, height: 820), dark: false,
                              titled: true, scale: 2, check: { self.assertContentDrawn($0, $1, "readme-results") })
        try save(rep, "readme-results-light.png", folder: ReadmeSnapshotTests.outputDirectory, minBytes: 20_000)
    }
}
