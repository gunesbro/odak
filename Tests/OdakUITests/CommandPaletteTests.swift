import XCTest
import SwiftUI
import ImageIO
import LIFKit
import LIFMCP
import LIFRender
import OdakCore
@testable import OdakUI

/// Task 15 in the UI: one name per command across menus, tooltips and the ⌘K palette; the palette's search,
/// prompts, 1-based numbers and runs.
final class CommandPaletteTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-ui15-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias S = SyntheticLIFFile.Series

    /// A window showing "Stack" (3 channels, depth 5); the file has a second series "Plane".
    @MainActor
    private func openWindow() async throws -> (WindowModel, OpenDocument) {
        let url = dir.appendingPathComponent("palette.lif")
        try SyntheticLIFFile.write([
            S(name: "Stack", width: 32, height: 32, channels: 3, depth: 5, luts: ["Blue", "Green", "Red"]),
            S(name: "Plane", width: 16, height: 16, channels: 1, depth: 1, luts: ["Grey"]),
        ], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        viewer.autoContrastOnOpen = false
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "odak-ui15-\(UUID().uuidString)"))
        let window = WindowModel(viewer: viewer, recents: RecentFiles(defaults: defaults))
        await window.load(url)
        let doc = try XCTUnwrap(window.document)
        window.becameKey()   // the frontmost document, as for a key window
        return (window, doc)
    }

    @MainActor
    private func run(_ palette: CommandPaletteModel, _ query: String, file: StaticString = #filePath,
                     line: UInt = #line) async {
        palette.query = query
        XCTAssertTrue(palette.submit(), "“\(query)” runs (\(palette.message ?? "no message"))", file: file, line: line)
        let pending = palette.window.pendingPaletteRun
        XCTAssertNotNil(pending, file: file, line: line)
        palette.window.pendingPaletteRun = nil
        await pending?()
    }

    // MARK: - One name, one shortcut

    func testEveryCommandHasOneTranslatedNameAndAUniqueShortcut() throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/OdakUI/Resources").standardizedFileURL
        var strings: [String: Any] = [:]
        for catalogURL in try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)
            where catalogURL.pathExtension == "xcstrings" {
            let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
            strings.merge(try XCTUnwrap(catalog["strings"] as? [String: Any])) { first, _ in first }
        }
        let all = AppCommands.registry.all
        XCTAssertGreaterThan(all.count, 50)
        for command in all {
            for key in [command.title, command.summary] {
                let tr = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?["tr"]
                XCTAssertNotNil(tr, "\(command.id): missing Turkish for “\(key)”")
            }
        }
        for code in ["en", "tr"] {
            let l10n = L10n(code: code)
            let shown = all.filter { !$0.exposure.isDisjoint(with: [.palette, .menu]) }
            let titles = shown.map { AppCommands.title($0, l10n) }
            XCTAssertEqual(Set(titles).count, titles.count, "\(code): one name per command, \(titles.sorted())")
        }
        let shortcuts = all.compactMap(\.shortcut)
        XCTAssertEqual(Set(shortcuts).count, shortcuts.count, "no two commands share a shortcut")
        // MCP-backed menu items keep their tool names; UI-only commands never reach agents.
        XCTAssertEqual(AppCommands.registry.mcpCommands.count, 25)
        XCTAssertNil(AppCommands.registry.mcpCommands.first { $0.id.contains(".") })
    }

    func testMenusAndTooltipsTakeNamesAndShortcutsFromTheRegistry() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(AppCommands.title(CommandID.maxProjection, en), "Max Projection")
        XCTAssertEqual(AppCommands.title(CommandID.maxProjection, tr), "Maks. Projeksiyon")
        XCTAssertEqual(AppCommands.title(CommandID.solo(2), en), "Solo Ch2")
        XCTAssertEqual(AppCommands.title(CommandID.solo(2), tr), "Kn2 Solo")
        XCTAssertEqual(AppCommands.help(CommandID.back, en), "Back (⌘[)")
        XCTAssertEqual(AppCommands.help(CommandID.forward, en), "Forward (⌘])")
        XCTAssertEqual(AppCommands.help(CommandID.showClipping, en), "Show Clipping (S)")
        XCTAssertEqual(AppCommands.help(CommandID.showMetadata, tr), "Metadata’yı Göster (⌘I)")
        XCTAssertEqual(AppCommands.help(CommandID.export, en), "Export… (⇧⌘E)")

        // The shortcuts the app had before the registry (no regressions), plus ⌘K and ⇧⌘A.
        let expected: [String: KeyboardShortcut] = [
            CommandID.open: KeyboardShortcut("o"),
            CommandID.exportAgain: KeyboardShortcut("e"),
            CommandID.export: KeyboardShortcut("e", modifiers: [.command, .shift]),
            CommandID.exportMaxProjection: KeyboardShortcut("e", modifiers: [.command, .option, .shift]),
            CommandID.showInFinder: KeyboardShortcut("r", modifiers: [.command, .shift]),
            CommandID.back: KeyboardShortcut("["),
            CommandID.forward: KeyboardShortcut("]"),
            CommandID.undo: KeyboardShortcut("z"),
            CommandID.redo: KeyboardShortcut("z", modifiers: [.command, .shift]),
            CommandID.showScaleBar: KeyboardShortcut("b", modifiers: [.command, .shift]),
            CommandID.zoomIn: KeyboardShortcut("+"),
            CommandID.zoomOut: KeyboardShortcut("-"),
            CommandID.zoomToFit: KeyboardShortcut("0"),
            CommandID.actualSize: KeyboardShortcut("0", modifiers: [.command, .option]),
            CommandID.showMetadata: KeyboardShortcut("i"),
            CommandID.maxProjection: KeyboardShortcut("m", modifiers: []),
            CommandID.showClipping: KeyboardShortcut("s", modifiers: []),
            CommandID.previousSlice: KeyboardShortcut(.leftArrow, modifiers: []),
            CommandID.nextSlice: KeyboardShortcut(.rightArrow, modifiers: []),
            CommandID.commandPalette: KeyboardShortcut("k"),
            CommandID.autoContrast: KeyboardShortcut("a", modifiers: [.command, .shift]),
        ]
        for (id, shortcut) in expected {
            XCTAssertEqual(AppCommands.shortcut(id), shortcut, id)
        }
        for n in 1...9 {
            let key = KeyEquivalent(Character(String(n)))
            XCTAssertEqual(AppCommands.shortcut(CommandID.toggleChannel(n)), KeyboardShortcut(key, modifiers: .command))
            XCTAssertEqual(AppCommands.shortcut(CommandID.solo(n)), KeyboardShortcut(key, modifiers: [.command, .option]))
        }
        // The single keys act only with the viewport focused (the menu attaches them then).
        for id in [CommandID.maxProjection, CommandID.showClipping, CommandID.previousSlice, CommandID.nextSlice] {
            XCTAssertEqual(AppCommands.command(id)?.shortcut?.requiresViewportFocus, true, id)
        }
    }

    // MARK: - Palette

    @MainActor
    func testPaletteSearchesAndRunsWithTheUIsNumbers() async throws {
        let (window, doc) = try await openWindow()
        let en = L10n(code: "en")
        let palette = CommandPaletteModel(window: window, l10n: en, recents: [])
        XCTAssertFalse(palette.rows.isEmpty, "an empty query lists commands")

        palette.query = "max"
        XCTAssertEqual(palette.rows.first?.id, "set_projection")
        XCTAssertEqual(palette.rows.first?.title, "Max Projection")
        XCTAssertEqual(palette.rows.first?.highlights, [0, 1, 2])
        XCTAssertEqual(palette.rows.first?.shortcut, "M")
        XCTAssertTrue(palette.rows.first?.summary.contains("set_projection") ?? false)
        palette.query = "undo"
        XCTAssertNil(palette.rows.first { $0.id == "undo" }, "nothing to undo: not offered")
        palette.query = "get_state"
        XCTAssertNil(palette.rows.first { $0.id == "get_state" }, "agent-only queries stay out of the palette")

        // Inline syntax, 1-based like the Z bar: slice 2 is z = 1.
        await run(palette, "set_z 2")
        XCTAssertEqual(doc.z, 1)
        await run(palette, "Go to Slice 5")
        XCTAssertEqual(doc.z, 4)
        palette.query = "set_z 9"
        XCTAssertFalse(palette.submit())
        XCTAssertEqual(palette.message, "Slice must be from 1 to 5.")
        palette.query = "set_z nine"
        XCTAssertEqual(palette.message, "“nine” is not a valid value for Slice.")

        // A required value is asked for, with its range; Esc leaves the prompt.
        palette.query = "set_z"
        XCTAssertFalse(palette.submit())
        XCTAssertEqual(palette.prompt?.hint, "Slice (1–5)")
        XCTAssertEqual(palette.query, "")
        XCTAssertFalse(palette.cancel())
        XCTAssertNil(palette.prompt)
        XCTAssertEqual(palette.query, "set_z")
        XCTAssertFalse(palette.submit())
        palette.query = "3"
        XCTAssertTrue(palette.submit())
        await palette.window.pendingPaletteRun?()
        palette.window.pendingPaletteRun = nil
        XCTAssertEqual(doc.z, 2)

        // Toggles without a value; solo takes the channel as the cards number it.
        await run(palette, "max projection")
        XCTAssertEqual(doc.projection, .max)
        await run(palette, "set_overlay")
        XCTAssertTrue(doc.clippingOverlay)
        await run(palette, "solo_channel 2")
        XCTAssertEqual(doc.soloedChannel, 1)

        // ⇥ completes the name, ready for values.
        palette.query = "go to sl"
        palette.complete()
        XCTAssertEqual(palette.query, "Go to Slice ")

        // UI-only commands run too.
        await run(palette, "Show Metadata")
        XCTAssertTrue(window.showInspector)
        XCTAssertEqual(window.inspectorTab, .info)
    }

    /// File ▸ Share…: a UI-only command (⌘K finds it, agents never see it), named "Share…" / "Paylaş…", that renders
    /// the current view as one PNG at 1× named as an export would be.
    @MainActor
    func testShareIsUIOnlyAndRendersTheCurrentViewAsPNG() async throws {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        let command = try XCTUnwrap(AppCommands.command(CommandID.share))
        XCTAssertEqual(command.exposure, [.palette, .menu])
        XCTAssertNil(AppCommands.registry.mcpCommands.first { $0.id == CommandID.share })
        XCTAssertEqual(AppCommands.title(CommandID.share, en), "Share…")
        XCTAssertEqual(AppCommands.title(CommandID.share, tr), "Paylaş…")
        XCTAssertEqual(en["Share"], "Share")
        XCTAssertEqual(tr["Share"], "Paylaş")
        XCTAssertEqual(AppCommands.registry.search("share").first?.id, CommandID.share)
        let toggle = try XCTUnwrap(AppCommands.command(CommandID.toggleInspector))
        XCTAssertTrue(toggle.exposure.contains(.menu), "View ▸ Show or Hide Inspector is the registry's item")

        let (window, doc) = try await openWindow()
        XCTAssertTrue(window.canShare)
        XCTAssertTrue(command.isAvailable(UICommandTarget(window: window, l10n: en)))
        try doc.setZ(2)
        let urls = try await window.renderShareImage(doc, scaleBar: true)
        XCTAssertEqual(urls.count, 1)
        let url = try XCTUnwrap(urls.first)
        XCTAssertEqual(url.pathExtension, "png")
        XCTAssertTrue(url.lastPathComponent.hasPrefix("Stack"), url.lastPathComponent)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 32)
        XCTAssertEqual(image.height, 32)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png")

        // Another share's folder (another window's picker may still read it) survives a new share; one older
        // than an hour is removed.
        let young = try WindowModel.makeShareFolder()
        var old = try WindowModel.makeShareFolder()
        var values = URLResourceValues()
        values.creationDate = Date().addingTimeInterval(-2 * 3600)
        try old.setResourceValues(values)
        _ = try WindowModel.makeShareFolder()
        XCTAssertTrue(FileManager.default.fileExists(atPath: young.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the share just made is kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "a share folder over an hour old is removed")

        // Multi-select: nothing to share (the batch sheet is for several series).
        window.setSelection([0, 1])
        XCTAssertFalse(window.canShare)
        XCTAssertFalse(command.isAvailable(UICommandTarget(window: window, l10n: en)))
        await window.close()
    }

    @MainActor
    func testPaletteChoicesSeriesAndTurkish() async throws {
        let (window, doc) = try await openWindow()
        let tr = L10n(code: "tr")
        let palette = CommandPaletteModel(window: window, l10n: tr, recents: [])
        palette.query = "kesite"
        XCTAssertEqual(palette.rows.first?.id, "set_z")
        XCTAssertEqual(palette.rows.first?.title, "Kesite Git…")
        palette.query = "max"
        XCTAssertEqual(palette.rows.first?.id, "set_projection", "English names work in Turkish too")
        palette.query = "set_z 9"
        XCTAssertFalse(palette.submit())
        XCTAssertEqual(palette.message, "Kesit 1 ile 5 arasında olmalı.")

        await run(palette, "set_projection max")
        XCTAssertEqual(doc.projection, .max)

        // The file's other series are commands of this palette.
        palette.query = "Plane"
        XCTAssertEqual(palette.rows.first?.id, "series.show.1")
        XCTAssertEqual(palette.rows.first?.title, "“Plane” Serisini Göster")
        await run(palette, "Plane")
        XCTAssertEqual(doc.selectedSeries, 1)
    }

    /// A required choice without a default is asked for with its values as rows.
    @MainActor
    func testChoicePrompt() async throws {
        let (window, _) = try await openWindow()
        let picked = PickedValue()
        let pick = Command(id: "test.pick", title: "Pick Palette", summary: "Test.",
                           arguments: [CommandArgument(name: "palette", type: .choice(["rgb", "grey"]), required: true,
                                                       description: "Palette.")],
                           exposure: [.palette]) { _, args in
            picked.set(try args.string("palette"))
            return ToolResult(content: [])
        }
        let palette = CommandPaletteModel(window: window, l10n: L10n(code: "en"), registry: CommandRegistry([pick]),
                                          recents: [])
        palette.query = "pick"
        XCTAssertEqual(palette.rows.first?.id, "test.pick")
        XCTAssertFalse(palette.submit())
        XCTAssertEqual(palette.prompt?.hint, "Palette")
        XCTAssertEqual(palette.rows.map(\.title), ["RGB Palette", "Greyscale Palette"])
        palette.query = "gr"
        XCTAssertEqual(palette.rows.map(\.choice), ["grey"])
        palette.query = ""
        palette.moveSelection(by: 1)
        XCTAssertTrue(palette.submit())
        await window.pendingPaletteRun?()
        XCTAssertEqual(picked.value, "grey")
    }

    @MainActor
    func testRecentFilesAndBooleanPrompt() async throws {
        let (window, _) = try await openWindow()
        let recent = RecentFile(path: "/tmp/elsewhere/other.lif", seriesCount: 2, bytes: 10, opened: Date())
        let palette = CommandPaletteModel(window: window, l10n: L10n(code: "en"), recents: [recent])
        palette.query = "other"
        XCTAssertEqual(palette.rows.first?.id, "recent./tmp/elsewhere/other.lif")
        XCTAssertEqual(palette.rows.first?.title, "Open “other.lif”")

        // set_overlay with an explicit off: no prompt, no toggle.
        palette.query = "set_overlay off"
        XCTAssertEqual(palette.rows.first?.id, "set_overlay")
        XCTAssertEqual(palette.message, nil)
        palette.query = "set_overlay maybe"
        XCTAssertEqual(palette.message, "“maybe” is not a valid value for Show Clipping.")
    }
}

private final class PickedValue: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String?
    var value: String? { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ v: String?) { lock.lock(); _value = v; lock.unlock() }
}
