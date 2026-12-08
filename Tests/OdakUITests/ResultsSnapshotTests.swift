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
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// The board's state: Bafilomycin's second series collapsed, the Torin1 series sorted as loaded, a row selected.
    @MainActor
    private func boardCenter() -> ResultsCenter {
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        center.model.setSources(ResultsFixture.boardSources())
        let groups = center.model.sections.flatMap(\.series)
        center.model.collapsedSeries = [ResultsLine.series(groups[3].key), ResultsLine.series(groups[5].key)]
        center.model.click(ResultsLine.cell(groups[0].key, 3))
        return center
    }

    /// Hosts `view` in a window (titled with its toolbar, or borderless) and captures it at `scale`.
    @MainActor
    private func capture<V: View>(_ view: V, size: CGSize, dark: Bool, lang: String, titled: Bool,
                                  scale: CGFloat = 1) throws -> NSBitmapImageRep {
        let app = NSApplication.shared
        if app.activationPolicy() != .regular { _ = app.setActivationPolicy(.regular) }
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: view
            .localized(L10n(code: lang))
            .defaultAppStorage(defaults)
            .frame(width: size.width, height: size.height)
            .environment(\.controlActiveState, .key))
        hosting.appearance = appearance
        if titled { hosting.sceneBridgingOptions = [.toolbars] }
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
        window.contentView = hosting
        ActiveAppearance.tag(window)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        spin(0.8)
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
        return rep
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
    private func variants<V: View>(_ name: String, size: CGSize, titled: Bool, _ view: () -> V) throws {
        var reps: [NSBitmapImageRep] = []
        for variant in Self.variants {
            let rep = try capture(view(), size: size, dark: variant.dark, lang: variant.lang, titled: titled)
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
        try variants("results-window", size: CGSize(width: 1280, height: 820), titled: true) {
            ResultsWindow(center: center)
        }
        let empty = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        try variants("results-window-empty", size: CGSize(width: 1000, height: 520), titled: true) {
            ResultsWindow(center: empty)
        }
    }

    @MainActor
    func testResultsChartBars() throws {
        let center = boardCenter()
        center.model.chartStyle = .bars
        center.model.chartGrouping = .series
        center.model.scope = .all
        try variants("results-window-bars", size: CGSize(width: 1280, height: 820), titled: true) {
            ResultsWindow(center: center)
        }
    }

    @MainActor
    func testMethodsSheet() throws {
        let sources = ResultsFixture.boardSources()
        let subjects = sources.map(MethodsSubject.init)
        try variants("methods-sheet", size: CGSize(width: 900, height: 820), titled: false) {
            MethodsSheet(model: MethodsModel(subjects: [subjects[0]])) {}
        }
        // Mixed presets: the picker and the note.
        var other = sources[2].item.analysis
        other.presetName = "Confocal 63x"
        other.parameters.rThresh = 2.5
        let mixed = MethodsModel(subjects: [subjects[0], MethodsSubject(file: sources[2].item.file, analysis: other)])
        mixed.language = .tr
        try variants("methods-sheet-mixed", size: CGSize(width: 900, height: 820), titled: false) {
            MethodsSheet(model: mixed) {}
        }
    }

    @MainActor
    func testReadmeResults() throws {
        let center = boardCenter()
        let rep = try capture(ResultsWindow(center: center), size: CGSize(width: 1280, height: 820), dark: false,
                              lang: "en", titled: true, scale: 2)
        try save(rep, "readme-results-light.png", folder: ReadmeSnapshotTests.outputDirectory, minBytes: 20_000)
    }
}
