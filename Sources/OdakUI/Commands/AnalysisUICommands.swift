import SwiftUI
import AppKit
import LIFMCP
import OdakCore

// v1.1 Task D1: Analyze Puncta… (⌥⌘A), Show Analysis Overlay (A on the image) and Edit Cells in the registry, the
// Analyze menu and ⌘K. Delete / Merge / Split Cell (D2) are registered by their task; Show Results, Copy Methods
// Text and Export Results CSV… (D3) live in Window, Edit and File (`ResultsCommandGroups`).

extension AppCommands {
    /// The analysis commands this task binds.
    static let analysisCommandIDs: Set<String> = [AnalysisCommandID.analyze, AnalysisCommandID.toggleOverlay,
                                                  AnalysisCommandID.editCells, AnalysisCommandID.deleteCell,
                                                  AnalysisCommandID.mergeCells, AnalysisCommandID.splitCell]

    static var analysisCommands: [Command] {
        AnalysisCommands.commands(isAvailable: { id in
            { target in AppCommands.analysisIsAvailable(id, target) }
        }, perform: { id, target in
            AppCommands.performAnalysis(id, target)
        }).filter { analysisCommandIDs.contains($0.id) }
    }

    @MainActor
    static func analysisIsAvailable(_ id: String, _ target: (any CommandWindow)?) -> Bool {
        // In multi-select, Analyze Puncta… analyses the selected series in the background (D4).
        if id == AnalysisCommandID.analyze { return target?.commandDocument != nil }
        guard singleSeries(target), let doc = target?.commandDocument else { return false }
        switch id {
        case AnalysisCommandID.toggleOverlay:
            guard let window = (target as? UICommandTarget)?.window else { return doc.analysis(for: doc.selectedSeries) != nil }
            return window.analysis.overlay.isAvailable
        case AnalysisCommandID.editCells:
            return !(doc.projection == .max && doc.seriesInfo.depth > 1)
        case AnalysisCommandID.deleteCell, AnalysisCommandID.mergeCells, AnalysisCommandID.splitCell:
            return cellEditIsAvailable(id, target)
        default:
            return true
        }
    }

    @MainActor
    static func performAnalysis(_ id: String, _ target: (any CommandWindow)?) {
        guard let window = (target as? UICommandTarget)?.window ?? (target as? WindowModel) else { return }
        switch id {
        case AnalysisCommandID.analyze: window.analyzePuncta()
        case AnalysisCommandID.toggleOverlay: window.toggleAnalysisOverlay()
        case AnalysisCommandID.editCells: window.beginCellEditing()
        case AnalysisCommandID.deleteCell: window.analysis.editing.deleteSelected()
        case AnalysisCommandID.mergeCells: window.analysis.editing.mergeSelected()
        case AnalysisCommandID.splitCell: window.analysis.editing.beginSplit()
        default: break
        }
    }
}

extension WindowModel {
    /// Analyze ▸ Analyze Puncta… (⌥⌘A): the Analyze tab, and a run when nothing blocks it (the tab says why
    /// otherwise).
    func analyzePuncta() {
        guard document != nil else { return }
        inspectorTab = .analyze
        showInspector = true
        if isMultiSelect {
            // Multi-select: the batch of the selected series; while one runs, its popover.
            if batchAnalysis.running(self) != nil {
                batchAnalysis.showProgress.toggle()
            } else {
                batchAnalysis.requestStart(self, l10n: ResultsCenter.appL10n)
            }
            return
        }
        analysis.analyze()
    }

    /// Show Analysis Overlay (A on the image, the toolbar toggle).
    func toggleAnalysisOverlay() {
        guard analysis.overlay.isAvailable else { return }
        analysis.overlay.visible.toggle()
    }
}

/// The Analyze menu: Analyze Puncta…, Edit Cells, Show Analysis Overlay (the results commands are in Window, Edit and
/// File). Observes only the analysis model's small menu state, not the document.
struct AnalyzeMenuItems: View {
    let l10n: L10n
    let window: WindowModel?
    let canvasHasFocus: Bool

    var body: some View {
        if let window, window.document != nil {
            DocumentAnalyzeMenuItems(l10n: l10n, window: window, menu: window.analysis.menu,
                                     canvasHasFocus: canvasHasFocus)
        } else {
            Button(AppCommands.title(AnalysisCommandID.analyze, l10n)) {}
                .keyboardShortcut(AppCommands.shortcut(AnalysisCommandID.analyze))
                .disabled(true)
            Button(AppCommands.title(AnalysisCommandID.editCells, l10n)) {}.disabled(true)
            CellEditMenuItems(l10n: l10n, window: nil, menu: CellEditMenuState(), enabled: false, canvasHasFocus: false)
            Divider()
            Button(AppCommands.title(AnalysisCommandID.toggleOverlay, l10n)) {}.disabled(true)
        }
    }
}

private struct DocumentAnalyzeMenuItems: View {
    let l10n: L10n
    let window: WindowModel
    @ObservedObject var menu: AnalysisMenuModel
    let canvasHasFocus: Bool

    var body: some View {
        let state = menu.state
        Button(AppCommands.title(AnalysisCommandID.analyze, l10n)) { window.analyzePuncta() }
            .keyboardShortcut(AppCommands.shortcut(AnalysisCommandID.analyze))
        Button(AppCommands.title(AnalysisCommandID.editCells, l10n)) { window.beginCellEditing() }
            .disabled(!state.editable)
        CellEditMenuItems(l10n: l10n, window: window, menu: window.analysis.editing.menu, enabled: state.editable,
                          canvasHasFocus: canvasHasFocus)
        Divider()
        Toggle(AppCommands.title(AnalysisCommandID.toggleOverlay, l10n), isOn: Binding(
            get: { state.overlayVisible }, set: { _ in window.toggleAnalysisOverlay() }))
            .keyboardShortcut(canvasHasFocus ? AppCommands.shortcut(AnalysisCommandID.toggleOverlay) : nil)
            .disabled(!state.overlayAvailable)
    }
}
