import XCTest
import Metal
import LIFKit
import LIFRender
@testable import OdakCore

/// Task 14: clipping overlay state, palettes, channel solo, undo/redo and auto-contrast on open.
final class PowerUXTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-power-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias S = SyntheticLIFFile.Series

    /// Series 0 "Three": 32x24, 3 channels (Red, Green, Blue), depth 3. Series 1 "Four": 16x16, 4 channels, depth 1.
    private func sampleFile(name: String = "power.lif") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write([
            S(name: "Three", width: 32, height: 24, channels: 3, depth: 3, luts: ["Red", "Green", "Blue"]),
            S(name: "Four", width: 16, height: 16, channels: 4, depth: 1, luts: ["Red", "Green", "Blue", "Gray"]),
        ], to: url)
        return url
    }

    @MainActor
    private func openDoc(_ url: URL, autoContrast: Bool = false, sidecar: Bool = false) async throws -> (ViewerState, OpenDocument) {
        let viewer = ViewerState(renderService: RenderService(), autoContrastOnOpen: autoContrast)
        viewer.sidecarEnabled = sidecar
        return (viewer, try await viewer.open(url: url))
    }

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available on this machine; rendering tests need a GPU.")
        }
    }

    // MARK: - Palettes

    func testPaletteLUTs() {
        XCTAssertEqual(Palette.publicationSafe.luts(count: 3), [.magenta, .green, .cyan])
        XCTAssertEqual(Palette.publicationSafe.luts(count: 4), [.magenta, .green, .cyan, .yellow])
        XCTAssertEqual(Palette.publicationSafe.luts(count: 2), [.magenta, .green])
        XCTAssertEqual(Palette.publicationSafe.luts(count: 1), [.grey])
        XCTAssertEqual(Palette.rgb.luts(count: 4), [.red, .green, .blue, .grey])
        XCTAssertEqual(Palette.grey.luts(count: 2), [.grey, .grey])
        XCTAssertEqual(Palette.publicationSafe.mcpName, "publication_safe")
    }

    @MainActor
    func testPublicationSafePaletteMapsMagentaGreenCyan() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        try doc.setChannel(1, customColor: SIMD3(0.2, 0.3, 0.4))
        doc.applyPalette(.publicationSafe)
        XCTAssertEqual(doc.currentSettings.map(\.lut), [.magenta, .green, .cyan])
        XCTAssertTrue(doc.currentSettings.allSatisfy { $0.customColor == nil }, "custom colours are replaced")
        XCTAssertEqual(doc.undoAction, .palette)

        // Four channels with one hidden: the visible ones are recoloured in order, the hidden one is kept.
        try doc.selectSeries(1)
        try doc.setChannel(1, visible: false)
        doc.applyPalette(.publicationSafe)
        XCTAssertEqual(doc.currentSettings.map(\.lut), [.magenta, .green, .green, .cyan])
        try doc.setChannel(1, visible: true)
        doc.applyPalette(.publicationSafe)
        XCTAssertEqual(doc.currentSettings.map(\.lut), [.magenta, .green, .cyan, .yellow])
    }

    // MARK: - Solo

    @MainActor
    func testSoloThenRestore() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        try doc.setChannel(0, visible: false)
        doc.soloChannel(2)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [false, false, true])
        XCTAssertEqual(doc.soloedChannel, 2)
        doc.soloChannel(2)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [false, true, true])
        XCTAssertNil(doc.soloedChannel)

        // Solo another channel while one is solo: restoring still goes back to the visibility before the first.
        doc.soloChannel(1)
        doc.soloChannel(0)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [true, false, false])
        doc.exitSolo()
        XCTAssertEqual(doc.currentSettings.map(\.visible), [false, true, true])

        // A checkbox ticked by hand ends the solo (it no longer describes what is shown).
        doc.soloChannel(1)
        try doc.setChannel(2, visible: true)
        XCTAssertNil(doc.soloedChannel)
        // Changing something other than visibility keeps it.
        doc.soloChannel(0)
        try doc.setChannel(0, gamma: 1.5)
        XCTAssertEqual(doc.soloedChannel, 0)
        doc.soloChannel(99)   // ignored
        XCTAssertEqual(doc.soloedChannel, 0)
    }

    @MainActor
    func testHideOthersAndCompositeOff() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        doc.hideOthers(1)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [false, true, false])
        XCTAssertNil(doc.soloedChannel, "Hide Others is not remembered")
        try doc.setChannel(0, visible: true)
        doc.setComposite(false)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [true, false, false])
        XCTAssertEqual(doc.soloedChannel, 0)
        doc.setComposite(true)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [true, true, false])
    }

    // MARK: - Undo

    @MainActor
    func testUndoRedoSettings() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.currentSettings[0].gamma, 1)
        try doc.setChannel(0, gamma: 2)
        XCTAssertEqual(doc.undoAction, .gamma)
        XCTAssertEqual(doc.undo(), .gamma)
        XCTAssertEqual(doc.currentSettings[0].gamma, 1)
        XCTAssertTrue(doc.canRedo)
        XCTAssertEqual(doc.redoAction, .gamma)
        XCTAssertEqual(doc.redo(), .gamma)
        XCTAssertEqual(doc.currentSettings[0].gamma, 2)
        XCTAssertNil(doc.redo(), "nothing left to redo")

        // Names follow what changed.
        try doc.setChannel(1, visible: false)
        XCTAssertEqual(doc.undoAction, .visibility)
        try doc.setChannel(1, min: 5, max: 100)
        XCTAssertEqual(doc.undoAction, .contrast)
        try doc.setChannel(1, lut: .cyan)
        XCTAssertEqual(doc.undoAction, .colour)
        try doc.setChannel(1, min: 0, max: 255, gamma: 1, action: .reset)
        XCTAssertEqual(doc.undoAction, .reset)
        try doc.setChannel(1, min: 3, gamma: 3)
        XCTAssertEqual(doc.undoAction, .displaySettings)
        // A change that changes nothing is not a step.
        let before = doc.undoAction
        try doc.setChannel(1, min: 3)
        XCTAssertEqual(doc.undoAction, before)

        // A new change after an undo clears redo.
        doc.undo()
        XCTAssertTrue(doc.canRedo)
        try doc.setChannel(2, gamma: 0.5)
        XCTAssertFalse(doc.canRedo)
    }

    @MainActor
    func testUndoCoalescesBatch() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        doc.beginBatch()
        for g: Float in [1.2, 1.5, 1.8, 2.0] { try doc.setChannel(0, gamma: g) }
        doc.endBatch()
        XCTAssertEqual(doc.currentSettings[0].gamma, 2.0, accuracy: 1e-5)
        doc.undo()
        XCTAssertEqual(doc.currentSettings[0].gamma, 1, "one drag is one undo step")
        XCTAssertFalse(doc.canUndo)

        // A colour panel drag (no start/end) coalesces by key; anything else breaks the run.
        try doc.setChannel(1, customColor: SIMD3(0.1, 0.1, 0.1), coalescing: "colour-1")
        try doc.setChannel(1, customColor: SIMD3(0.2, 0.1, 0.1), coalescing: "colour-1")
        try doc.setChannel(1, customColor: SIMD3(0.3, 0.1, 0.1), coalescing: "colour-1")
        try doc.setChannel(2, gamma: 3)
        try doc.setChannel(1, customColor: SIMD3(0.4, 0.1, 0.1), coalescing: "colour-1")
        doc.undo()
        doc.undo()
        XCTAssertEqual(doc.currentSettings[1].customColor, SIMD3(0.3, 0.1, 0.1))
        doc.undo()
        XCTAssertNil(doc.currentSettings[1].customColor)
        XCTAssertFalse(doc.canUndo)
    }

    @MainActor
    func testUndoRestoresSoloAndShowsTheSeriesOfTheStep() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        doc.soloChannel(1)
        XCTAssertEqual(doc.undoAction, .solo)
        doc.undo()
        XCTAssertEqual(doc.currentSettings.map(\.visible), [true, true, true])
        XCTAssertNil(doc.soloedChannel)
        doc.redo()
        XCTAssertEqual(doc.soloedChannel, 1)
        XCTAssertEqual(doc.currentSettings.map(\.visible), [false, true, false])

        try doc.selectSeries(1)
        try doc.setChannel(3, gamma: 4)
        try doc.selectSeries(0)
        let revision = doc.revision
        doc.undo()
        XCTAssertEqual(doc.selectedSeries, 1, "undo shows the series it changed")
        XCTAssertEqual(doc.currentSettings[3].gamma, 1)
        XCTAssertGreaterThan(doc.revision, revision)
    }

    func testUndoStackIsBounded() {
        var stack = UndoStack<Int>(limit: 3)
        for i in 0..<5 { stack.record(i, action: .gamma) }
        XCTAssertEqual(stack.undoEntries.map(\.state), [2, 3, 4])
        XCTAssertEqual(UndoStack<Int>().limit, 200)
        XCTAssertEqual(stack.undo(current: 5)?.state, 4)
        XCTAssertEqual(stack.redo(current: 4)?.state, 5)
        stack.beginBatch()
        stack.beginBatch()
        stack.record(10, action: .gamma)
        stack.endBatch()
        stack.record(11, action: .gamma)
        stack.endBatch()
        stack.record(12, action: .contrast)
        XCTAssertEqual(stack.undoEntries.map(\.state), [4, 10, 12], "nested batches are one step")
    }

    // MARK: - Clipping overlay

    @MainActor
    func testClippingOverlayIsDisplayStateAndRendersWithCounts() async throws {
        let (_, doc) = try await openDoc(try sampleFile())
        let revision = doc.revision
        doc.clippingOverlay = true
        XCTAssertGreaterThan(doc.revision, revision, "turning the overlay on re-renders")
        XCTAssertFalse(doc.canUndo, "the overlay is not an undo step")
        XCTAssertEqual(doc.exportSnapshot().request.options, RenderOptions(), "exports never show the overlay")

        try requireMetal()
        try doc.setChannel(0, min: 20, max: 60)
        let result = try await doc.renderCurrent()
        let stats = try XCTUnwrap(result.clipping)
        // Channel 0 at z = 1 is (x + 2y + 11) & 255 over 32x24: count below 20 and at or above 60 directly.
        var below = 0, above = 0
        for y in 0..<24 {
            for x in 0..<32 {
                let v = SyntheticLIFFile.value(c: 0, z: 1, x: x, y: y, bits: 8)
                if v < 20 { below += 1 } else if v >= 60 { above += 1 }
            }
        }
        let channel0 = try XCTUnwrap(stats.channels[0])
        XCTAssertEqual(channel0.below, Double(below) / 768, accuracy: 1e-9)
        XCTAssertEqual(channel0.atOrAbove, Double(above) / 768, accuracy: 1e-9)
        XCTAssertGreaterThan(stats.atOrAbove, 0)

        doc.clippingOverlay = false
        let plain = try await doc.renderCurrent()
        XCTAssertNil(plain.clipping)
    }

    // MARK: - Zero-friction open

    @MainActor
    func testOpenAppliesAutoContrastOnce() async throws {
        let url = try sampleFile()
        let sidecar = Sidecar.url(for: url)
        let (viewer, doc) = try await openDoc(url, autoContrast: true, sidecar: true)
        let defaults = OpenDocument.defaultSettings(for: doc.seriesInfo)
        XCTAssertNotEqual(doc.currentSettings.map(\.max), defaults.map(\.max), "the ramp does not reach 255")
        XCTAssertEqual(doc.autoApplied, [0])
        XCTAssertFalse(doc.canUndo, "auto-contrast on open is the starting point, not an undo step")

        try doc.setChannel(0, min: 3, max: 40)
        await viewer.close(doc.id)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual(json["autoApplied"] as? [Int], [0])

        let (_, reopened) = try await openDoc(url, autoContrast: true, sidecar: true)
        XCTAssertEqual(reopened.currentSettings[0].min, 3, "not reapplied over the saved settings")
        XCTAssertEqual(reopened.currentSettings[0].max, 40)
    }

    @MainActor
    func testAutoContrastOnOpenRespectsExistingSidecarAndTheSwitch() async throws {
        let url = try sampleFile()
        // A sidecar written by an earlier version: settings for series 0, no autoApplied key.
        let old = #"{"version":1,"series":{"0":[{"min":1,"max":250},{},{}]}}"#
        try Data(old.utf8).write(to: Sidecar.url(for: url))
        let (_, doc) = try await openDoc(url, autoContrast: true, sidecar: true)
        XCTAssertEqual(doc.currentSettings[0].min, 1)
        XCTAssertEqual(doc.currentSettings[0].max, 250)
        XCTAssertTrue(doc.autoApplied.isEmpty)

        let (_, plain) = try await openDoc(url, autoContrast: false, sidecar: false)
        XCTAssertEqual(plain.currentSettings.map(\.max), [255, 255, 255], "off: the file's defaults")
        let (_, noSidecar) = try await openDoc(url, autoContrast: true, sidecar: false)
        XCTAssertNotEqual(noSidecar.currentSettings.map(\.max), [255, 255, 255], "no sidecar read: applied")
    }

    func testSidecarDecodesFilesWithAndWithoutAutoApplied() throws {
        let without = try XCTUnwrap(Sidecar.decode(Data(#"{"version":1,"series":{}}"#.utf8)))
        XCTAssertEqual(without.autoApplied, [])
        let with = try XCTUnwrap(Sidecar.decode(Data(#"{"version":1,"series":{},"autoApplied":[2,0]}"#.utf8)))
        XCTAssertEqual(with.autoApplied, [2, 0])
        let encoded = try Sidecar.encode([:], autoApplied: [2, 0])
        let round = try XCTUnwrap(Sidecar.decode(encoded))
        XCTAssertEqual(round.autoApplied, [0, 2])
    }
}
