import XCTest
import AppKit
import Combine
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// Task 14 in the UI: shortcuts, undo titles, clipping numbers, the panel's solo and the drag batches.
final class PowerUXUITests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-ui14-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias S = SyntheticLIFFile.Series

    @MainActor
    private func openDocument() async throws -> OpenDocument {
        let url = dir.appendingPathComponent("ui14.lif")
        try SyntheticLIFFile.write([
            S(name: "rfp gfp lc3", width: 32, height: 32, channels: 3, depth: 3, luts: ["Blue", "Green", "Red"]),
        ], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        return try await viewer.open(url: url)
    }

    func testSAndEscOnTheCanvas() {
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 1, characters: "s", flags: []), .toggleClipping)
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 1, characters: "S", flags: [.capsLock]), .toggleClipping)
        XCTAssertNil(CanvasKey.plainKey(keyCode: 1, characters: "s", flags: [.command]), "⌘S is not the overlay")
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 53, characters: "\u{1b}", flags: []), .exitSolo)
        XCTAssertNil(CanvasKey.plainKey(keyCode: 53, characters: "\u{1b}", flags: [.option]))
    }

    func testUndoTitlesAreNamedAndTranslated() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(UndoTitles.undo(nil, l10n: en), "Undo")
        XCTAssertEqual(UndoTitles.redo(nil, l10n: en), "Redo")
        XCTAssertEqual(UndoTitles.undo(.gamma, l10n: en), "Undo Gamma Change")
        XCTAssertEqual(UndoTitles.undo(.visibility, l10n: en), "Undo Channel Visibility")
        XCTAssertEqual(UndoTitles.undo(.gamma, l10n: tr), "Gama Değişikliğini Geri Al")
        XCTAssertEqual(UndoTitles.redo(.gamma, l10n: tr), "Gama Değişikliğini Yinele")
        for action in UndoAction.allCases {
            XCTAssertEqual(UndoTitles.undo(action, l10n: en), "Undo " + action.rawValue)
            XCTAssertEqual(UndoTitles.redo(action, l10n: en), "Redo " + action.rawValue)
            XCTAssertNotEqual(UndoTitles.undo(action, l10n: tr), UndoTitles.undo(action, l10n: en), action.rawValue)
            XCTAssertNotEqual(UndoTitles.redo(action, l10n: tr), UndoTitles.redo(action, l10n: en), action.rawValue)
        }
    }

    func testClippingPercentages() {
        let en = Locale(identifier: "en"), tr = Locale(identifier: "tr")
        XCTAssertEqual(ViewerFormat.percent(0.021, locale: en), "2.1%")
        XCTAssertEqual(ViewerFormat.percent(0.021, locale: tr), "%2,1")
        XCTAssertEqual(ViewerFormat.percent(0, locale: en), "0.0%")
        XCTAssertEqual(ViewerFormat.percent(0.0001, locale: en), "<0.1%", "a few clipped pixels are never shown as none")
    }

    @MainActor
    func testClippingReadoutPublishesOnlyVisibleChanges() {
        let readout = ClippingReadout()
        var changes = 0
        let sink = readout.objectWillChange.sink { changes += 1 }
        let a = ClippingStats(below: 0.021_01, atOrAbove: 0.004, channels: [1: .init(below: 0.021_01, atOrAbove: 0.004)])
        let b = ClippingStats(below: 0.021_02, atOrAbove: 0.004, channels: [1: .init(below: 0.021_02, atOrAbove: 0.004)])
        readout.update(a)
        readout.update(b)
        XCTAssertEqual(changes, 1, "a difference below 0.01 % publishes nothing")
        XCTAssertEqual(readout.stats?.below ?? -1, 0.021, accuracy: 1e-12)
        readout.update(nil)
        XCTAssertNil(readout.stats)
        XCTAssertEqual(changes, 2)
        sink.cancel()
    }

    @MainActor
    func testPanelOptionClickSolosAndPlainClickEndsIt() async throws {
        let doc = try await openDocument()
        let panel = ChannelPanelModel()
        panel.setVisible(1, false, in: doc, option: true)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [false, true, false])
        XCTAssertFalse(panel.isComposite(in: doc))
        panel.setVisible(0, true, in: doc)
        XCTAssertNil(doc.soloedChannel)
        XCTAssertTrue(panel.isComposite(in: doc))
        XCTAssertEqual(UndoTitles.undo(doc.undoAction, l10n: L10n(code: "en")), "Undo Channel Visibility")
    }

    @MainActor
    func testADragIsOneUndoStep() async throws {
        let doc = try await openDocument()
        let throttle = ChannelThrottle()
        for g: Float in [1.2, 1.4, 1.6, 1.8] {
            throttle.submit(ChannelEdit(document: doc, series: doc.selectedSeries, channel: 0, gamma: g))
        }
        throttle.end()
        XCTAssertEqual(doc.currentSettings[0].gamma, 1.8, accuracy: 1e-5, "end delivers the held value")
        doc.undo()
        XCTAssertEqual(doc.currentSettings[0].gamma, 1)
        XCTAssertFalse(doc.canUndo)

        // The next drag is a new step.
        throttle.submit(ChannelEdit(document: doc, series: doc.selectedSeries, channel: 0, min: 4))
        throttle.end()
        throttle.submit(ChannelEdit(document: doc, series: doc.selectedSeries, channel: 0, min: 8))
        throttle.end()
        doc.undo()
        XCTAssertEqual(doc.currentSettings[0].min, 4)
    }

    @MainActor
    func testWindowCommandsToggleClippingAndExitSolo() async throws {
        let url = dir.appendingPathComponent("window14.lif")
        try SyntheticLIFFile.write([
            S(name: "a", width: 16, height: 16, channels: 2, depth: 1, luts: ["Green", "Red"]),
        ], to: url)
        let model = WindowModel(viewer: ViewerState(renderService: RenderService()),
                                recents: RecentFiles(defaults: UserDefaults(suiteName: "odak-ui14-\(UUID().uuidString)")!))
        await model.load(url)
        let doc = try XCTUnwrap(model.document)
        model.toggleClipping()
        XCTAssertTrue(doc.clippingOverlay)
        model.toggleClipping()
        XCTAssertFalse(doc.clippingOverlay)
        XCTAssertFalse(model.exitSolo(), "no solo to leave")
        model.soloChannel(1)
        XCTAssertEqual(doc.soloedChannel, 1)
        XCTAssertTrue(model.exitSolo())
        XCTAssertEqual(doc.currentSettings.map(\.visible), [true, true])
        await model.close()
    }
}

/// Fix round 1 (I-1): Edit ▸ Undo/Redo follow a text field being edited, and the document otherwise.
final class UndoMenuRoutingTests: XCTestCase {
    func testTextEditingRoutesToTheTextWithPlainTitles() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        // Editing, document has no history: still enabled from the text's undo manager (no swallowed ⌘Z).
        var menu = UndoMenuState.make(text: TextUndoState(canUndo: true, canRedo: false), undo: nil, redo: nil, l10n: en)
        XCTAssertTrue(menu.routesToText)
        XCTAssertEqual(menu.undoTitle, "Undo")
        XCTAssertTrue(menu.undoEnabled)
        XCTAssertEqual(menu.redoTitle, "Redo")
        XCTAssertFalse(menu.redoEnabled)
        // Editing, document has history: the text still wins and the title is not the document's step.
        menu = UndoMenuState.make(text: TextUndoState(canUndo: false, canRedo: true), undo: .gamma, redo: .solo, l10n: tr)
        XCTAssertTrue(menu.routesToText)
        XCTAssertEqual(menu.undoTitle, "Geri Al")
        XCTAssertFalse(menu.undoEnabled)
        XCTAssertEqual(menu.redoTitle, "Yinele")
        XCTAssertTrue(menu.redoEnabled)
    }

    func testNotEditingRoutesToTheDocumentWithNamedTitles() {
        let en = L10n(code: "en")
        var menu = UndoMenuState.make(text: nil, undo: .gamma, redo: .palette, l10n: en)
        XCTAssertFalse(menu.routesToText)
        XCTAssertEqual(menu.undoTitle, "Undo Gamma Change")
        XCTAssertTrue(menu.undoEnabled)
        XCTAssertEqual(menu.redoTitle, "Redo Palette")
        XCTAssertTrue(menu.redoEnabled)
        menu = UndoMenuState.make(text: nil, undo: nil, redo: nil, l10n: en)
        XCTAssertEqual(menu.undoTitle, "Undo")
        XCTAssertFalse(menu.undoEnabled)
        XCTAssertFalse(menu.redoEnabled)
    }

    /// The monitor sees a field being edited (its field editor is first responder) and nothing otherwise.
    @MainActor
    func testFieldEditorIsDetected() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertNil(TextUndoMonitor.state(for: window), "no text editor: document undo")
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(window.firstResponder is NSTextView, "a field being edited has its field editor in front")
        XCTAssertNotNil(TextUndoMonitor.state(for: window), "text editor: text undo")
        XCTAssertNil(TextUndoMonitor.state(for: nil))
        window.close()
    }

    @MainActor
    func testAutoContrastSettingDefaultsOnAndDrivesTheViewer() {
        let suite = "odak-ac-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewer = ViewerState(renderService: RenderService(), autoContrastOnOpen: false)

        AppSettings.registerDefaults(defaults)
        XCTAssertTrue(defaults.bool(forKey: AppSettings.autoContrastOnOpenKey), "registered default: on")
        AppSettings.apply(defaults: defaults, viewer: viewer, appearance: false)
        XCTAssertTrue(viewer.autoContrastOnOpen)

        defaults.set(false, forKey: AppSettings.autoContrastOnOpenKey)
        AppSettings.apply(defaults: defaults, viewer: viewer, appearance: false)
        XCTAssertFalse(viewer.autoContrastOnOpen)

        defaults.removeObject(forKey: AppSettings.autoContrastOnOpenKey)
        AppSettings.apply(defaults: UserDefaults(suiteName: suite + "x")!, viewer: viewer, appearance: false)
        XCTAssertTrue(viewer.autoContrastOnOpen, "nothing stored reads as on")
    }
}
