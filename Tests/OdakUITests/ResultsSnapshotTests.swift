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
        checkAppKitLayout(of: window, into: rep, scale: rep.size.width > 0 ? CGFloat(rep.pixelsWide) / rep.size.width : 1)
        check?(window, rep)
        return rep
    }

    /// What `checkAppKitLayout` lays out next (set by `resultsView`), and what it laid out last (for the checks).
    private var composing: (center: ResultsCenter, lang: String)?
    private var composed: (window: NSWindow, rep: NSBitmapImageRep, controller: ResultsContentController)?

    /// Lays the AppKit results content out in a second off-screen window of the same size, for the layout checks
    /// (`composed`). The capture itself is the window's own `cacheDisplay`.
    @MainActor
    private func checkAppKitLayout(of window: NSWindow, into rep: NSBitmapImageRep, scale: CGFloat) {
        guard let source = composing, let content = window.contentView, !(content is ResultsFillView),
              let host = content.firstSubview(of: ResultsFillView.self) else { return }
        let frame = host.convert(host.bounds, to: nil)
        let controller = ResultsContentController(center: source.center)
        let l10n = L10n(code: source.lang)
        controller.update(l10n: l10n, locale: l10n.locale)
        let own = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: 40, y: 40), size: frame.size),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        own.isReleasedWhenClosed = false
        own.appearance = window.appearance
        controller.view.frame = CGRect(origin: .zero, size: frame.size)
        own.contentView = controller.view
        ActiveAppearance.tag(own)
        own.orderFrontRegardless()
        spin(0.4)
        controller.table.sync()
        controller.refresh()
        own.contentView?.layoutSubtreeIfNeeded()
        own.displayIfNeeded()
        spin(0.1)
        // The capture itself is the plain `cacheDisplay` of the window (it draws the AppKit content now that the
        // fill views no longer flood their dirty rect); this second window only serves the layout checks.
        composed = (own, rep, controller)
        own.orderOut(nil)
        print("RESULTS-SNAPSHOT composed the AppKit content at \(frame.integral): \(controller.layoutReport)")
    }

    /// The SwiftUI results window in a hosting view (its toolbar bridged into a titled window).
    @MainActor
    private func resultsView(_ center: ResultsCenter, lang: String) -> NSView {
        composing = (center, lang)
        let hosting = NSHostingView(rootView: ResultsWindow(center: center)
            .localized(L10n(code: lang))
            .defaultAppStorage(defaults)
            .environment(\.controlActiveState, .key))
        hosting.sceneBridgingOptions = [.toolbars]
        return hosting
    }

    /// S1: the table has visible rows with text and the chart has data and room (fails on an empty content area).
    @MainActor
    private func assertContentDrawn(_ window: NSWindow, _ rep: NSBitmapImageRep, _ name: String) {
        guard let composed else {
            XCTFail("\(name): the AppKit content was not captured")
            return
        }
        let controller = composed.controller
        let outline = controller.table.outline
        let tableRect = controller.table.scroll.convert(controller.table.scroll.bounds, to: nil)
        let chartRect = controller.chart.convert(controller.chart.bounds, to: nil)
        XCTAssertGreaterThan(outline.numberOfRows, 10, "\(name): rows in the table")
        XCTAssertGreaterThan(tableRect.height, 200, "\(name): the table has room")
        // The pixels cannot be checked here: on the CI runner neither `cacheDisplay` nor drawing the views one by
        // one puts anything into an off-screen bitmap (two attempts, see task-D3-report.md, S1). So this checks
        // what drawing depends on: visible rows that hold text, and a chart with data and room, neither hidden.
        let visibleRows = outline.rows(in: outline.visibleRect)
        XCTAssertGreaterThan(visibleRows.length, 10, "\(name): rows on screen")
        XCTAssertFalse(controller.table.scroll.isHidden, "\(name): table shown")
        for row in visibleRows.location..<(visibleRows.location + min(visibleRows.length, 5)) {
            // Cell rows leave the Image column blank (the file is on the series row): any column with text counts.
            let texts = (0..<outline.numberOfColumns).flatMap {
                Self.texts(in: outline.view(atColumn: $0, row: row, makeIfNecessary: true))
            }
            XCTAssertFalse(texts.allSatisfy(\.isEmpty), "\(name): row \(row) has text")
        }
        XCTAssertFalse(controller.chart.categories.isEmpty, "\(name): chart has data")
        XCTAssertFalse(controller.chart.isHiddenOrHasHiddenAncestor, "\(name): chart shown")
        XCTAssertGreaterThan(chartRect.width * chartRect.height, 40_000, "\(name): chart has room")
        // And the pixels: the lower-left quarter of the capture (table rows) is not one flat colour.
        if let data = rep.bitmapData {
            let w = rep.pixelsWide, h = rep.pixelsHigh, bpr = rep.bytesPerRow, spp = rep.samplesPerPixel
            func pixel(_ x: Int, _ y: Int) -> [UInt8] { (0..<3).map { data[y * bpr + x * spp + $0] } }
            let reference = pixel(w / 4, h / 2)
            var differing = 0, total = 0
            for y in stride(from: h / 3, to: h - 40, by: 2) {
                for x in stride(from: 10, to: w / 2, by: 2) {
                    if pixel(x, y) != reference { differing += 1 }
                    total += 1
                }
            }
            XCTAssertGreaterThan(differing * 100 / max(total, 1), 5, "\(name): table pixels drawn")
        }
    }

    @MainActor
    static func texts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap { texts(in: $0) }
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

    /// Empty state: the chart panel and its separator are hidden with the table ("No results yet" on one background).
    @MainActor
    func testEmptyStateHidesTheChartPanelAndItsSeparator() {
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        let controller = ResultsContentController(center: center)
        let l10n = L10n(code: "en")
        controller.update(l10n: l10n, locale: l10n.locale)
        _ = controller.view
        controller.refresh()
        XCTAssertTrue(controller.sidePanel.isHidden)
        XCTAssertTrue(controller.sideDivider.isHidden)
        center.model.setSources(ResultsFixture.boardSources())
        controller.refresh()
        XCTAssertFalse(controller.sidePanel.isHidden)
        XCTAssertFalse(controller.sideDivider.isHidden)
    }
}
