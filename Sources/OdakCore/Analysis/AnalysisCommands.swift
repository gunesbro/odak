import Foundation
import LIFMCP

/// Ids of the analysis commands that only people use (menus, ⌘K). Agents use the MCP tools `analyze_puncta`,
/// `get_analysis` and `list_presets` instead.
public enum AnalysisCommandID {
    public static let analyze = "analysis.analyze"
    public static let showResults = "analysis.showResults"
    public static let copyMethods = "analysis.copyMethods"
    public static let exportCSV = "analysis.exportCSV"
    public static let toggleOverlay = "analysis.toggleOverlay"
    public static let editCells = "analysis.editCells"
    public static let deleteCell = "analysis.deleteCell"
    public static let mergeCells = "analysis.mergeCells"
    public static let splitCell = "analysis.splitCell"
}

/// A UI command's name, summary, keywords and shortcut (English; OdakUI localises title and summary).
public struct UICommandSpec: Sendable, Equatable {
    public let id: String
    public let title: String
    public let summary: String
    public let keywords: [String]
    public let shortcut: CommandShortcut?
    public let exposure: CommandExposure

    public init(id: String, title: String, summary: String, keywords: [String] = [], shortcut: CommandShortcut? = nil,
                exposure: CommandExposure = [.palette, .menu]) {
        self.id = id
        self.title = title
        self.summary = summary
        self.keywords = keywords
        self.shortcut = shortcut
        self.exposure = exposure
    }
}

/// The analysis commands of the menus and the ⌘K palette, declared here so their names and shortcuts are fixed
/// in one place; the UI binds them with `commands(isAvailable:perform:)` and registers them in its registry.
public enum AnalysisCommands {
    public static let specs: [UICommandSpec] = [
        UICommandSpec(id: AnalysisCommandID.analyze, title: "Analyze Puncta…",
                      summary: "Count yellow and red-only LC3 puncta per cell on this slice",
                      keywords: ["analyze", "analyse", "puncta", "lc3", "autophagy", "count", "cells", "analiz", "say"],
                      shortcut: .command("a", [.option])),
        UICommandSpec(id: AnalysisCommandID.showResults, title: "Show Results",
                      summary: "The per-cell results table of the analysed series",
                      keywords: ["results", "table", "cells", "puncta", "sonuçlar", "tablo"],
                      shortcut: .command("r", [.option])),
        UICommandSpec(id: AnalysisCommandID.copyMethods, title: "Copy Methods Text",
                      summary: "Copy a methods paragraph with every parameter and the references",
                      keywords: ["methods", "paper", "citation", "references", "yöntem"]),
        UICommandSpec(id: AnalysisCommandID.exportCSV, title: "Export Results CSV…",
                      summary: "Save the per-cell results as a CSV file for statistics software",
                      keywords: ["csv", "export", "results", "table", "excel", "dışa aktar"]),
        UICommandSpec(id: AnalysisCommandID.toggleOverlay, title: "Show Analysis Overlay",
                      summary: "Show or hide cell outlines and puncta markers over the image",
                      keywords: ["overlay", "cells", "puncta", "outlines", "markers", "katman"],
                      shortcut: .viewport(.character("a"))),
        UICommandSpec(id: AnalysisCommandID.editCells, title: "Edit Cells",
                      summary: "Correct cell outlines: delete, merge, split or add cells",
                      keywords: ["cells", "edit", "outline", "segmentation", "hücre", "düzenle"]),
        UICommandSpec(id: AnalysisCommandID.deleteCell, title: "Delete Cell",
                      summary: "Remove the selected cells and their puncta from the analysis",
                      keywords: ["cell", "delete", "remove", "hücre", "sil"]),
        UICommandSpec(id: AnalysisCommandID.mergeCells, title: "Merge Cells",
                      summary: "Join the selected cells into one",
                      keywords: ["cells", "merge", "join", "birleştir"]),
        UICommandSpec(id: AnalysisCommandID.splitCell, title: "Split Cell",
                      summary: "Cut the selected cell in two along a drawn line",
                      keywords: ["cell", "split", "cut", "böl"]),
    ]

    public static func spec(_ id: String) -> UICommandSpec? { specs.first { $0.id == id } }

    /// Registry commands for `specs`: `perform(id, window)` runs on the main actor; `isAvailable(id)` decides
    /// when each is enabled.
    public static func commands(isAvailable: @escaping @Sendable (String) -> Command.Availability,
                                perform: @escaping @MainActor @Sendable (String, (any CommandWindow)?) -> Void) -> [Command] {
        specs.map { spec in
            Command(id: spec.id, title: spec.title, summary: spec.summary, keywords: spec.keywords,
                    shortcut: spec.shortcut, exposure: spec.exposure, isAvailable: isAvailable(spec.id)) { context, _ in
                let window = context.window
                await MainActor.run { perform(spec.id, window) }
                return ToolResult(content: [])
            }
        }
    }
}
