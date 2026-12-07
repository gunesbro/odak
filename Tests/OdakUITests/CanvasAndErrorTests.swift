import XCTest
import AppKit
import Combine
import Metal
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// Fix round 1: shortcut arming, frame isolation from the window model, error wording, canvas labels, plane
/// size guard and retrying a failed open.
final class CanvasAndErrorTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias S = SyntheticLIFFile.Series

    private func sampleFile(_ name: String = "sample.lif", _ series: [S]? = nil) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write(series ?? [
            S(name: "rfp gfp lc3", width: 64, height: 48, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "LLC2 ki67 map3", width: 32, height: 32, channels: 2, depth: 1, luts: ["Green", "Red"]),
        ], to: url)
        return url
    }

    @MainActor
    private func makeModel() -> WindowModel {
        WindowModel(viewer: ViewerState(renderService: RenderService()),
                    recents: RecentFiles(defaults: UserDefaults(suiteName: "odak-ui-\(UUID().uuidString)")!))
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: Single-key shortcuts

    func testSingleKeyShortcutsNeedTheCanvasFocusedInAKeyWindowWithoutASheet() {
        for responder in [false, true] {
            for key in [false, true] {
                for sheet in [false, true] {
                    XCTAssertEqual(CanvasFocus.shortcutsEnabled(canvasIsFirstResponder: responder, windowIsKey: key,
                                                                hasAttachedSheet: sheet),
                                   responder && key && !sheet, "responder \(responder) key \(key) sheet \(sheet)")
                }
            }
        }
    }

    @MainActor
    func testCanvasFocusPublishesOnlyWhenTheDecisionChanges() {
        let focus = CanvasFocus()
        var changes = 0
        let sink = focus.objectWillChange.sink { changes += 1 }
        focus.update(canvasIsFirstResponder: true, windowIsKey: true, hasAttachedSheet: false)
        XCTAssertTrue(focus.isActive)
        focus.update(canvasIsFirstResponder: true, windowIsKey: true, hasAttachedSheet: false)
        XCTAssertEqual(changes, 1)
        focus.update(canvasIsFirstResponder: true, windowIsKey: false, hasAttachedSheet: true)   // a sheet opened
        XCTAssertFalse(focus.isActive)
        focus.update(canvasIsFirstResponder: false, windowIsKey: false, hasAttachedSheet: true)
        XCTAssertEqual(changes, 2)
        sink.cancel()
    }

    func testCanvasKeyMapping() {
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 123, characters: nil, flags: [.function, .numericPad]), .previousSlice)
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 124, characters: nil, flags: []), .nextSlice)
        XCTAssertNil(CanvasKey.plainKey(keyCode: 124, characters: nil, flags: [.shift]))
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 46, characters: "m", flags: []), .toggleProjection)
        XCTAssertEqual(CanvasKey.plainKey(keyCode: 46, characters: "M", flags: [.capsLock]), .toggleProjection)
        XCTAssertNil(CanvasKey.plainKey(keyCode: 46, characters: "m", flags: [.command]))
        XCTAssertEqual(CanvasKey.keyEquivalent(characters: "=", flags: [.command]), .zoomIn)
        XCTAssertNil(CanvasKey.keyEquivalent(characters: "=", flags: []))
        XCTAssertNil(CanvasKey.keyEquivalent(characters: "=", flags: [.command, .option]))
        XCTAssertNil(CanvasKey.keyEquivalent(characters: "-", flags: [.command]))
    }

    // MARK: Frames do not touch the window model

    /// A revision bump that produces a new image changes only the canvas model: the toolbar, sidebar, footer,
    /// title and menu bar (all observing `WindowModel`) are not re-evaluated.
    @MainActor
    func testANewFrameEmitsNothingOnTheWindowModel() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let model = makeModel()
        await model.load(try sampleFile())
        let doc = try XCTUnwrap(model.document)
        let firstFrame = await waitUntil { model.canvas.image != nil }
        XCTAssertTrue(firstFrame)
        try await Task.sleep(nanoseconds: 300_000_000)   // let the opening work settle

        var windowChanges = 0
        var canvasChanges = 0
        let windowSink = model.objectWillChange.sink { windowChanges += 1 }
        let canvasSink = model.canvas.objectWillChange.sink { canvasChanges += 1 }
        let first = model.canvas.image
        let revision = doc.revision
        model.stepZ(by: 1)
        XCTAssertGreaterThan(doc.revision, revision)
        let newFrame = await waitUntil { model.canvas.image !== first }
        XCTAssertTrue(newFrame)
        try await Task.sleep(nanoseconds: 300_000_000)   // follow-up renders and the pill reset

        XCTAssertEqual(windowChanges, 0, "a frame must not publish on WindowModel")
        XCTAssertGreaterThan(canvasChanges, 0)
        windowSink.cancel()
        canvasSink.cancel()
        await model.close()
    }

    // MARK: Plane size guard

    @MainActor
    func testAPlaneTooLargeForOneTextureShowsAClearError() async throws {
        let url = try sampleFile("wide.lif", [S(name: "wide", width: CanvasModel.maxPlaneSide + 1, height: 2,
                                                channels: 1, depth: 1)])
        let model = makeModel()
        await model.load(url)
        XCTAssertEqual(model.phase, .open)
        let failure = try XCTUnwrap(model.canvas.failure)
        XCTAssertEqual(failure, .planeTooLarge(width: 16385, height: 2))
        XCTAssertNil(model.canvas.image)
        XCTAssertFalse(model.canvas.isRenderingSlowly)
        let en = failure.message(L10n(code: "en"))
        XCTAssertTrue(en.contains("16385") && en.contains("16384"), en)
        XCTAssertNotEqual(en, failure.message(L10n(code: "tr")))
        XCTAssertFalse(CanvasModel.isTooLarge(width: 16384, height: 16384))
        XCTAssertTrue(CanvasModel.isTooLarge(width: 10, height: 16385))
        await model.close()
    }

    // MARK: Retrying a failed open

    @MainActor
    func testTheSameFileOpensAfterAFailedAttempt() async throws {
        let url = dir.appendingPathComponent("copying.lif")
        try Data("not yet".utf8).write(to: url)
        let model = makeModel()
        await model.load(url)
        XCTAssertEqual(model.phase, .failed(url, .notALIF))
        _ = try sampleFile("copying.lif")   // the copy finished
        await model.load(url)
        XCTAssertEqual(model.phase, .open)
        XCTAssertNotNil(model.document)
        await model.close()
    }

    // MARK: Error wording

    /// Every LIFError case. The switch makes a new case a compile error here until it is worded.
    private var allLIFErrors: [LIFError] {
        let all: [LIFError] = [.notALIF, .truncated(at: 4096), .badBlockHeader(at: 128), .missingBlock("MemBlock_7"),
                               .badXML("unexpected <Foo>"), .outOfRange("z 9 not in 0..<5")]
        for error in all {
            switch error {
            case .notALIF, .truncated, .badBlockHeader, .missingBlock, .badXML, .outOfRange: break
            }
        }
        return all
    }

    func testEveryLIFErrorHasItsOwnLocalizedSentence() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        var sentences = Set<String>()
        for error in allLIFErrors {
            let kind = UserFacingError(error)
            XCTAssertEqual(kind, UserFacingError(lif: error))
            XCTAssertNotEqual(kind, .unknown, "\(error)")
            let english = kind.message(en), turkish = kind.message(tr)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(english, turkish, "no Turkish for \(error)")
            XCTAssertTrue(english.hasSuffix("."), english)
            XCTAssertFalse(english.contains(String(describing: error)), "raw text leaked: \(english)")
            for detail in ["4096", "128", "MemBlock_7", "<Foo>", "0..<5"] {
                XCTAssertFalse(english.contains(detail), "raw detail leaked: \(english)")
            }
            sentences.insert(english)
        }
        XCTAssertEqual(sentences.count, allLIFErrors.count, "each LIFError case reads differently")
        XCTAssertEqual(UserFacingError(LIFError.notALIF).message(en), "This file isn’t a Leica LIF file.")
    }

    func testRenderAndSystemErrorsAreWorded() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        let render: [LIFRenderError] = [.noDevice, .shaderLibraryUnavailable, .pipelineFailed("x"), .textureFailed,
                                        .encodeFailed, .invalidPlane("rowBytes"), .exportFailed("y")]
        for error in render {
            let kind = UserFacingError(error)
            XCTAssertNotEqual(kind, .unknown, "\(error)")
            XCTAssertNotEqual(kind.message(en), kind.message(tr))
            XCTAssertFalse(kind.message(en).contains("rowBytes"))
        }
        XCTAssertEqual(UserFacingError(CocoaError(.fileReadNoSuchFile)), .fileNotFound)
        XCTAssertEqual(UserFacingError(CocoaError(.fileReadNoPermission)), .noPermission)
        XCTAssertEqual(UserFacingError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))), .noPermission)
        struct Odd: Error {}
        XCTAssertEqual(UserFacingError(Odd()), .unknown)
        for kind in [UserFacingError.fileNotFound, .noPermission, .unknown] {
            XCTAssertNotEqual(kind.message(en), kind.message(tr))
        }
    }

    // MARK: Canvas accessibility

    func testCanvasAccessibilityLabel() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(ViewerFormat.canvasAccessibilityLabel(name: "rfp gfp lc3 2", z: 2, depth: 5,
                                                             maxProjection: false, l10n: en),
                       "rfp gfp lc3 2, slice 3 of 5")
        XCTAssertEqual(ViewerFormat.canvasAccessibilityLabel(name: "rfp gfp lc3 2", z: 2, depth: 5,
                                                             maxProjection: true, l10n: en),
                       "rfp gfp lc3 2, max projection")
        XCTAssertEqual(ViewerFormat.canvasAccessibilityLabel(name: "rfp gfp lc3 2", z: 2, depth: 5,
                                                             maxProjection: false, l10n: tr),
                       "rfp gfp lc3 2, kesit 3 / 5")
        XCTAssertEqual(ViewerFormat.canvasAccessibilityLabel(name: "LLC2 ki67 map3", z: 0, depth: 1,
                                                             maxProjection: false, l10n: en),
                       "LLC2 ki67 map3")
    }
}
