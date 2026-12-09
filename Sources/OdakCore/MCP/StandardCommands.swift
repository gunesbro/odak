import Foundation
import LIFMCP

extension ViewerMCPHost {
    /// The viewer's MCP tools as registry commands (`ToolCatalog` order, which is the `tools/list` order).
    /// Titles and summaries are the UI's names (English keys, localised by OdakUI); the tool's name, schema and
    /// description are unchanged. Read-only queries are `.mcp` only; actions a user takes are also in the
    /// palette (and in the menu bar where they have an item).
    public static let standardCommands: [Command] = [
        Command(tool: ToolCatalog.listDocuments, title: "List Open Documents",
                summary: "The open .lif files and which one is frontmost (list_documents)") { host, args in
            try await host.listDocuments(args)
        },
        Command(tool: ToolCatalog.openFile, title: "Open File at Path",
                summary: "Open a .lif file by its path (open_file)") { host, args in
            try await host.openFile(args)
        },
        Command(tool: ToolCatalog.listSeries, title: "List Series",
                summary: "The series of the document with sizes and channels (list_series)") { host, args in
            try await host.listSeries(args)
        },
        Command(tool: ToolCatalog.selectSeries, title: "Select Series",
                summary: "Show another series of the document (select_series)") { host, args in
            try await host.selectSeries(args)
        },
        Command(tool: ToolCatalog.getState, title: "Get View State",
                summary: "Series, Z slice, projection and channel settings (get_state)") { host, args in
            try await host.getState(args)
        },
        Command(tool: ToolCatalog.setChannel, title: "Set Channel…",
                summary: "Change a channel’s visibility, colour, min, max or gamma (set_channel)",
                keywords: ["colour", "color", "lut", "min", "max", "gamma", "visible", "kanal"],
                exposure: [.mcp, .palette], oneBased: ["channel"], isAvailable: { $0?.commandDocument != nil },
                paletteRanges: { ["channel": 1...max($0.seriesInfo.channels.count, 1)] }) { host, args in
            try await host.setChannel(args)
        },
        Command(tool: ToolCatalog.autoContrast, title: "Auto Contrast",
                summary: "0.1–99.9 percentile stretch of every channel (auto_contrast)",
                keywords: ["contrast", "stretch", "levels", "percentile", "kontrast"],
                shortcut: .command("a", [.shift]), exposure: [.mcp, .palette, .menu], oneBased: ["channel"],
                isAvailable: { $0?.commandDocument != nil },
                paletteRanges: { ["channel": 1...max($0.seriesInfo.channels.count, 1)] }) { host, args in
            try await host.autoContrast(args)
        },
        Command(tool: ToolCatalog.setZ, title: "Go to Slice…",
                summary: "Show another Z slice, numbered as in the Z bar (set_z)",
                keywords: ["z", "slice", "depth", "kesit"],
                exposure: [.mcp, .palette], oneBased: ["z"],
                isAvailable: { ($0?.commandDocument?.seriesInfo.depth ?? 0) > 1 },
                paletteRanges: { ["z": 1...max($0.seriesInfo.depth, 1)] }) { host, args in
            try await host.setZ(args)
        },
        Command(tool: ToolCatalog.setProjection, title: "Max Projection",
                summary: "Switch between the Z slice and the max projection (set_projection)",
                keywords: ["projection", "maximum", "mip", "slice", "projeksiyon"],
                shortcut: .viewport(.character("m")), exposure: [.mcp, .palette, .menu],
                isAvailable: { ($0?.commandDocument?.seriesInfo.depth ?? 0) > 1 },
                paletteDefaults: { ["mode": .string($0.projection == .max ? "none" : "max")] }) { host, args in
            try await host.setProjection(args)
        },
        Command(tool: ToolCatalog.getHistogram, title: "Get Histogram",
                summary: "The 256-bin histogram of one channel (get_histogram)") { host, args in
            try await host.getHistogram(args)
        },
        Command(tool: ToolCatalog.getSnapshot, title: "Get Snapshot",
                summary: "A PNG of the viewport as shown (get_snapshot)") { host, args in
            try await host.getSnapshot(args)
        },
        Command(tool: ToolCatalog.exportImage, title: "Export Image to Path",
                summary: "Export the current view to a path (export_image)") { host, args in
            try await host.exportImage(args)
        },
        Command(tool: ToolCatalog.getMetadata, title: "Get Metadata",
                summary: "Acquisition metadata of a series (get_metadata)") { host, args in
            try await host.getMetadata(args)
        },
        Command(tool: ToolCatalog.soloChannel, title: "Solo Channel…",
                summary: "Show only one channel; again restores the others (solo_channel)",
                keywords: ["solo", "isolate", "only", "channel", "kanal"],
                exposure: [.mcp, .palette], oneBased: ["channel"], isAvailable: { $0?.commandDocument != nil },
                paletteRanges: { ["channel": 1...max($0.seriesInfo.channels.count, 1)] }) { host, args in
            try await host.soloChannel(args)
        },
        Command(tool: ToolCatalog.setOverlay, title: "Show Clipping",
                summary: "Highlight pixels below min (blue) and at or above max (red) (set_overlay)",
                keywords: ["clipping", "overlay", "saturation", "kırpma"],
                shortcut: .viewport(.character("s")), exposure: [.mcp, .palette, .menu],
                isAvailable: { $0?.commandDocument != nil },
                paletteDefaults: { ["clipping": .bool(!$0.clippingOverlay)] }) { host, args in
            try await host.setOverlay(args)
        },
        Command(tool: ToolCatalog.applyPalette, title: "Apply Palette",
                summary: "Recolour the visible channels: RGB, publication-safe or grey (apply_palette)",
                keywords: ["palette", "colour", "color", "colour-blind", "palet"]) { host, args in
            try await host.applyPalette(args)
        },
        Command(tool: ToolCatalog.undo, title: "Undo", summary: "Undo the last display-settings change (undo)",
                shortcut: .command("z"), exposure: [.mcp, .palette, .menu],
                isAvailable: { $0?.commandDocument?.canUndo ?? false }) { host, args in
            try await host.undo(args)
        },
        Command(tool: ToolCatalog.redo, title: "Redo", summary: "Redo the change undo reverted (redo)",
                shortcut: .command("z", [.shift]), exposure: [.mcp, .palette, .menu],
                isAvailable: { $0?.commandDocument?.canRedo ?? false }) { host, args in
            try await host.redo(args)
        },
        Command(tool: ToolCatalog.setViewMode, title: "Split Channels",
                summary: "Each visible channel in its own tile, plus the merge (set_view_mode)",
                keywords: ["split", "tiles", "grid", "montage", "side by side", "channels", "composite", "ayrık",
                           "kanallar"],
                shortcut: .command("g", [.option]), exposure: [.mcp, .palette, .menu],
                isAvailable: { $0?.commandDocument != nil },
                paletteDefaults: { ["mode": .string($0.viewMode == .split ? "composite" : "split")] }) { host, args in
            try await host.setViewMode(args)
        },
    ] + batchCommands + analysisCommands + batchAnalysisCommands
}
