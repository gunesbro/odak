import SwiftUI
import AppKit
import LIFKit
import LIFMCP
import OdakCore

/// Ids of the UI-only commands (the MCP-backed ones use their tool names, e.g. "set_projection").
public enum CommandID {
    public static let open = "file.open"
    public static let export = "file.export"
    public static let exportMaxProjection = "file.exportMaxProjection"
    public static let exportAgain = "file.exportAgain"
    public static let batchExport = "file.batchExport"
    public static let showExportProgress = "file.showExportProgress"
    public static let showInFinder = "file.showInFinder"
    public static let share = "file.share"
    public static let commandPalette = "view.commandPalette"
    public static let previousSlice = "view.previousSlice"
    public static let nextSlice = "view.nextSlice"
    public static let exitSolo = "view.exitSolo"
    public static let publicationSafePalette = "view.palette.publicationSafe"
    public static let rgbPalette = "view.palette.rgb"
    public static let greyPalette = "view.palette.grey"
    public static let showScaleBar = "view.showScaleBar"
    public static let zoomIn = "view.zoomIn"
    public static let zoomOut = "view.zoomOut"
    public static let zoomToFit = "view.zoomToFit"
    public static let actualSize = "view.actualSize"
    public static let showMetadata = "view.showMetadata"
    public static let toggleInspector = "view.toggleInspector"
    public static let toggleSidebar = "view.toggleSidebar"
    public static let back = "series.back"
    public static let forward = "series.forward"
    // MCP-backed commands with a menu item.
    public static let maxProjection = "set_projection"
    public static let showClipping = "set_overlay"
    public static let splitChannels = "set_view_mode"
    public static let splitGrayscale = "view.split.grayscale"
    public static let splitMerge = "view.split.merge"
    public static let splitLabels = "view.split.labels"
    public static let autoContrast = "auto_contrast"
    public static let undo = "undo"
    public static let redo = "redo"

    /// ⌘1…⌘9: show or hide channel `n` (1-based).
    public static func toggleChannel(_ n: Int) -> String { "view.channel.\(n)" }
    /// ⌥⌘1…⌥⌘9: solo channel `n` (1-based).
    public static func solo(_ n: Int) -> String { "view.solo.\(n)" }
}

/// What a palette run of a UI command acts on: the window and the language its messages use.
@MainActor
final class UICommandTarget: CommandWindow {
    let window: WindowModel?
    let l10n: L10n

    init(window: WindowModel?, l10n: L10n) {
        self.window = window
        self.l10n = l10n
    }

    var commandDocument: OpenDocument? { window?.document }
}

extension WindowModel: CommandWindow {
    public var commandDocument: OpenDocument? { document }
}

/// The app's commands: the viewer's MCP tools (OdakCore) plus the UI-only commands registered here. The menu
/// bar, toolbar tooltips and the ⌘K palette take names and shortcuts from this one registry.
public enum AppCommands {
    /// The shared registry with the UI commands registered (once, on first use).
    public static let registry: CommandRegistry = {
        let registry = CommandRegistry.shared
        registry.register(uiCommands + analysisCommands)
        registry.register(ResultsCommands.commands)   // D3: Show Results, Copy Methods Text, Export Results CSV…
        return registry
    }()

    public static func command(_ id: String) -> Command? { registry.command(id) }

    /// The command's localised title ("Zoom In", "Solo Ch2").
    public static func title(_ id: String, _ l10n: L10n) -> String {
        guard let command = command(id) else { return id }
        return title(command, l10n)
    }

    public static func title(_ command: Command, _ l10n: L10n) -> String {
        if let n = command.titleArgument { return l10n.format(command.title, n) }
        return l10n[command.title]
    }

    public static func summary(_ command: Command, _ l10n: L10n) -> String { l10n[command.summary] }

    /// The command's menu shortcut (nil for none).
    public static func shortcut(_ id: String) -> KeyboardShortcut? {
        command(id)?.shortcut.map { KeyboardShortcut($0) }
    }

    /// The tooltip of an icon-only control: name and shortcut, "Back (⌘[)".
    public static func help(_ id: String, _ l10n: L10n) -> String {
        let name = title(id, l10n)
        guard let shortcut = command(id)?.shortcut else { return name }
        return l10n.format("%@ (%@)", name, shortcut.display)
    }

    // MARK: UI-only commands

    typealias Action = @MainActor @Sendable (UICommandTarget) -> Void

    static let hasDocument: Command.Availability = { $0?.commandDocument != nil }

    /// A document and one series on screen (not multi-select).
    static let singleSeries: Command.Availability = {
        guard let target = $0 as? UICommandTarget, let window = target.window else { return $0?.commandDocument != nil }
        return window.document != nil && !window.isMultiSelect
    }

    static func ui(_ id: String, _ title: String, _ summary: String, titleArgument: Int? = nil,
                   keywords: [String] = [], shortcut: CommandShortcut? = nil,
                   exposure: CommandExposure = [.palette, .menu],
                   isAvailable: @escaping Command.Availability = hasDocument,
                   action: @escaping Action) -> Command {
        Command(id: id, title: title, titleArgument: titleArgument, summary: summary, keywords: keywords,
                shortcut: shortcut, exposure: exposure, isAvailable: isAvailable) { context, _ in
            let target = context.window
            await MainActor.run {
                guard let target = target as? UICommandTarget else { return }
                action(target)
            }
            return ToolResult(content: [])
        }
    }

    static var uiCommands: [Command] {
        var commands: [Command] = [
            ui(CommandID.open, "Open…", "Open a .lif file", keywords: ["file", "open", "dosya"],
               shortcut: .command("o"), isAvailable: { _ in true }) { _ in
                OpenCoordinator.shared.showOpenPanel()
            },
            // In multi-select this is "Export N Series…" (owner decision 4): the batch sheet.
            ui(CommandID.export, "Export…", "Export the current view: format, channels, scale bar",
               keywords: ["save", "jpeg", "png", "tiff", "kaydet"], shortcut: .command("e", [.shift])) { target in
                target.window?.startExport()
            },
            ui(CommandID.batchExport, "Batch Export…",
               "Export several series, or series of other .lif files, in the background",
               keywords: ["batch", "series", "several", "folder", "toplu"]) { target in
                target.window?.startBatchExport()
            },
            ui(CommandID.showExportProgress, "Show Export Progress", "The running or last batch export",
               keywords: ["batch", "progress", "job", "ilerleme"], shortcut: .command("e", [.option]),
               isAvailable: { ($0 as? UICommandTarget)?.window?.jobs.current != nil }) { target in
                target.window?.showExportProgress = true
            },
            ui(CommandID.exportMaxProjection, "Export Max Projection…",
               "Switch to the max projection and open the export sheet", keywords: ["save", "projection"],
               shortcut: .command("e", [.shift, .option]),
               isAvailable: { target in
                   singleSeries(target) && (target?.commandDocument?.seriesInfo.depth ?? 0) > 1
               }) { target in
                target.window?.startExportMaxProjection()
            },
            ui(CommandID.exportAgain, "Export Again", "Repeat the last export on the current view",
               keywords: ["save", "repeat"], shortcut: .command("e")) { target in
                target.window?.exportAgain(l10n: target.l10n)
            },
            // UI-only (never offered to agents): the share picker needs a person.
            ui(CommandID.share, "Share…", "Share the current view as a PNG image (AirDrop, Mail, Messages…)",
               keywords: ["share", "airdrop", "mail", "messages", "send", "paylaş", "gönder"],
               isAvailable: singleSeries) { target in
                target.window?.share(l10n: target.l10n)
            },
            ui(CommandID.showInFinder, "Show .lif in Finder", "Reveal the open file in the Finder",
               keywords: ["reveal", "finder", "file"], shortcut: .command("r", [.shift])) { target in
                if let url = target.window?.document?.file.url {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            },
            ui(CommandID.commandPalette, "Command Palette…", "Find any command by name",
               shortcut: .command("k"), exposure: [.menu], isAvailable: { _ in true }) { target in
                target.window?.showCommandPalette = true
            },
            ui(CommandID.previousSlice, "Previous Slice", "Show the Z slice above",
               keywords: ["z", "slice", "up"], shortcut: .viewport(.leftArrow),
               isAvailable: { canStep($0, by: -1) }) { target in
                target.window?.stepZ(by: -1)
            },
            ui(CommandID.nextSlice, "Next Slice", "Show the Z slice below",
               keywords: ["z", "slice", "down"], shortcut: .viewport(.rightArrow),
               isAvailable: { canStep($0, by: 1) }) { target in
                target.window?.stepZ(by: 1)
            },
            ui(CommandID.exitSolo, "Exit Solo", "Show the channels that were visible before the solo",
               keywords: ["solo", "channels"],
               isAvailable: { $0?.commandDocument?.soloedChannel != nil }) { target in
                target.window?.exitSolo()
            },
            ui(CommandID.splitGrayscale, "Grayscale Tiles", "Split view: single channels in grey, the merge in colour",
               keywords: ["split", "grey", "gray", "grayscale", "monochrome", "tiles", "gri"],
               isAvailable: singleSeries) { target in
                target.window?.toggleSplitGrayscale()
            },
            ui(CommandID.splitMerge, "Show Merge Tile", "Split view: the merged channels as the last tile",
               keywords: ["split", "merge", "merged", "composite", "tiles", "birleşim"],
               isAvailable: singleSeries) { target in
                target.window?.toggleSplitMerge()
            },
            ui(CommandID.splitLabels, "Show Tile Labels", "Split view: channel names on the tiles",
               keywords: ["split", "labels", "names", "tiles", "etiket"],
               isAvailable: singleSeries) { target in
                target.window?.toggleSplitLabels()
            },
            ui(CommandID.publicationSafePalette, "Publication-Safe Palette",
               "Colour-blind safe: magenta, green, cyan, yellow", keywords: ["palette", "colour-blind", "color"]) {
                target in target.window?.document?.applyPalette(.publicationSafe)
            },
            ui(CommandID.rgbPalette, "RGB Palette", "Red, green and blue for the visible channels",
               keywords: ["palette", "colour", "color"]) { target in
                target.window?.document?.applyPalette(.rgb)
            },
            ui(CommandID.greyPalette, "Greyscale Palette", "Grey for the visible channels",
               keywords: ["palette", "grey", "gray"]) { target in
                target.window?.document?.applyPalette(.grey)
            },
            ui(CommandID.showScaleBar, "Show Scale Bar", "Show or hide the scale bar over the image",
               keywords: ["scale", "bar", "µm"], shortcut: .command("b", [.shift]),
               isAvailable: { _ in true }) { _ in
                let defaults = UserDefaults.standard
                defaults.set(!(defaults.object(forKey: "showScaleBar") as? Bool ?? true), forKey: "showScaleBar")
            },
            ui(CommandID.zoomIn, "Zoom In", "Magnify the image", keywords: ["magnify", "bigger"],
               shortcut: .command("+")) { target in
                target.window?.viewport.zoomIn()
            },
            ui(CommandID.zoomOut, "Zoom Out", "Shrink the image", keywords: ["smaller"],
               shortcut: .command("-")) { target in
                target.window?.viewport.zoomOut()
            },
            ui(CommandID.zoomToFit, "Zoom to Fit", "Fit the whole image in the window", keywords: ["fit"],
               shortcut: .command("0")) { target in
                target.window?.viewport.zoomToFit()
            },
            ui(CommandID.actualSize, "Actual Size", "One image pixel per screen point", keywords: ["100%"],
               shortcut: .command("0", [.option])) { target in
                target.window?.viewport.actualSize()
            },
            ui(CommandID.showMetadata, "Show Metadata", "Objective, pixel size, lasers and more in the inspector",
               keywords: ["info", "metadata", "objective", "bilgi"], shortcut: .command("i")) { target in
                target.window?.showMetadata()
            },
            ui(CommandID.toggleInspector, "Show or Hide Inspector", "Channels, info and export on the right",
               keywords: ["inspector", "panel"],
               shortcut: CommandShortcut(.character("i"), modifiers: [.control, .command]),
               isAvailable: { _ in true }) { target in
                target.window?.toggleInspector()
            },
            ui(CommandID.toggleSidebar, "Show or Hide Sidebar", "The series list on the left",
               keywords: ["sidebar", "series"],
               shortcut: CommandShortcut(.character("s"), modifiers: [.control, .command]),
               exposure: [.palette], isAvailable: { _ in true }) { _ in
                NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
            },
            ui(CommandID.back, "Back", "The series shown before", keywords: ["history", "previous"],
               shortcut: .command("["), isAvailable: { ($0 as? UICommandTarget)?.window?.canGoBack ?? false }) {
                target in target.window?.goBack()
            },
            ui(CommandID.forward, "Forward", "The series shown after", keywords: ["history", "next"],
               shortcut: .command("]"), isAvailable: { ($0 as? UICommandTarget)?.window?.canGoForward ?? false }) {
                target in target.window?.goForward()
            },
        ]
        for n in 1...9 {
            commands.append(ui(CommandID.toggleChannel(n), "Show or Hide Ch%lld", "Show or hide one channel",
                               titleArgument: n, keywords: ["channel", "visible", "kanal"],
                               shortcut: .command(Character(String(n))),
                               isAvailable: { ($0?.commandDocument?.currentSettings.count ?? 0) >= n }) { target in
                target.window?.toggleChannel(n - 1)
            })
        }
        for n in 1...9 {
            commands.append(ui(CommandID.solo(n), "Solo Ch%lld", "Show only this channel; again restores the others",
                               titleArgument: n, keywords: ["solo", "channel", "kanal"],
                               shortcut: .command(Character(String(n)), [.option]),
                               isAvailable: { target in
                                   singleSeries(target) && (target?.commandDocument?.currentSettings.count ?? 0) >= n
                               }) { target in
                target.window?.soloChannel(n - 1)
            })
        }
        return commands
    }

    @MainActor
    static func canStep(_ target: (any CommandWindow)?, by delta: Int) -> Bool {
        guard singleSeries(target), let doc = target?.commandDocument, doc.seriesInfo.depth > 1,
              doc.projection != .max else { return false }
        return delta < 0 ? doc.z > 0 : doc.z < doc.seriesInfo.depth - 1
    }
}

extension KeyboardShortcut {
    /// The SwiftUI shortcut of a registry shortcut.
    public init(_ shortcut: CommandShortcut) {
        let key: KeyEquivalent
        switch shortcut.key {
        case .character(let c): key = KeyEquivalent(c)
        case .leftArrow: key = .leftArrow
        case .rightArrow: key = .rightArrow
        case .upArrow: key = .upArrow
        case .downArrow: key = .downArrow
        }
        var modifiers: EventModifiers = []
        if shortcut.modifiers.contains(.command) { modifiers.insert(.command) }
        if shortcut.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if shortcut.modifiers.contains(.option) { modifiers.insert(.option) }
        if shortcut.modifiers.contains(.control) { modifiers.insert(.control) }
        self.init(key, modifiers: modifiers)
    }
}
