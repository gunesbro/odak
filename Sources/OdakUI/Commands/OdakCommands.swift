import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The menu bar (MenuBar design board). Every viewer command lives here with its shortcut, so Help ▸ Search
/// finds it. Commands act on the key window's `WindowModel` (published with `focusedSceneObject`). Titles and
/// shortcuts come from the command registry (`AppCommands`), the same names the ⌘K palette and the toolbar
/// tooltips show, so they never drift apart.
///
/// Shortcut notes:
/// - ⌘1…⌘9 toggle channels, so Actual Size uses ⌥⌘0 instead of ⌘1.
/// - The single-key shortcuts (←, →, M, S) are attached only while the canvas has keyboard focus in the key
///   window with no sheet attached (owner decision 1, `CanvasFocus.shortcutsEnabled`); otherwise they would
///   steal keys from the search and slice fields, the Open panel or a sheet's text fields. Esc (leave solo) is
///   handled by the canvas itself.
/// - ⌥⌘1…⌥⌘9 solo a channel (⌘1…⌘9 show or hide it).
/// - Edit ▸ Undo/Redo act on the key window's document (display settings, named per step); while a text field
///   is being edited they go to the text field instead.
/// - ⌥⌘G (View ▸ Split Channels) switches between the composite and the split view; it is not a single key, so it
///   works wherever focus is in the window (⌘\ was avoided: backslash needs a modifier on Turkish-Q keyboards).
/// - ⌘= is a hidden alias of Zoom In, handled by the canvas as a key equivalent (`CanvasKey.keyEquivalent`).
/// - `WindowModel` changes only on selection, history and sheet state, and `CanvasFocus` only on focus changes,
///   so rendered frames never re-evaluate the menu bar.
public struct OdakCommands: Commands {
    let l10n: L10n
    @FocusedObject private var window: WindowModel?
    @FocusedObject private var canvasFocus: CanvasFocus?
    @Environment(\.openWindow) private var openWindow

    public init(l10n: L10n) {
        self.l10n = l10n
    }

    public var body: some Commands {
        // A deliberate side effect in `body`: `Commands` has no `.onAppear`, and the menu bar exists before any
        // window, so this is the one place to hand its `openWindow` to the coordinator (documents an agent
        // opens while no window is open still get one). SwiftUI may evaluate `body` many times; the call is
        // idempotent (the first action is kept, later ones are ignored) and changes no published state, so it
        // never triggers another evaluation.
        let _ = OpenCoordinator.shared.captureOpenWindow(openWindow)
        SidebarCommands()
        // No `InspectorCommands`: the inspector is part of the detail column (one toolbar over the image and the
        // inspector), so View ▸ Show or Hide Inspector (⌃⌘I) is the registry's own item (`ViewMenuItems`).

        // File
        CommandGroup(replacing: .newItem) {
            Button(AppCommands.title(CommandID.open, l10n)) { OpenCoordinator.shared.showOpenPanel() }
                .keyboardShortcut(AppCommands.shortcut(CommandID.open))
            RecentFilesMenu(l10n: l10n, recents: RecentFiles.shared)
        }
        CommandGroup(replacing: .importExport) {
            // In multi-select Export… is "Export N Series…" (the batch sheet) and ⌘E repeats the last batch.
            ExportMenuItems(l10n: l10n, window: window)
            if let window {
                BatchMenuItems(l10n: l10n, window: window, center: window.jobs)
            } else {
                Button(AppCommands.title(CommandID.batchExport, l10n)) {}.disabled(true)
                Button(AppCommands.title(CommandID.showExportProgress, l10n)) {}
                    .keyboardShortcut(AppCommands.shortcut(CommandID.showExportProgress))
                    .disabled(true)
            }
            Divider()
            Button(AppCommands.title(CommandID.showInFinder, l10n)) {
                if let url = window?.document?.file.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .keyboardShortcut(AppCommands.shortcut(CommandID.showInFinder))
            .disabled(window?.document == nil)
        }

        // Edit: Undo/Redo of the document's display settings ("Undo Gamma Change").
        CommandGroup(replacing: .undoRedo) {
            UndoMenuItems(l10n: l10n, window: window)
        }

        // View
        CommandGroup(before: .sidebar) {
            ViewMenuItems(l10n: l10n, window: window, canvasHasFocus: canvasFocus?.isActive ?? false)
        }

        // Results window: File ▸ Export Results CSV…, Edit ▸ Copy Methods Text, Window ▸ Show Results.
        ResultsCommandGroups(l10n: l10n, window: window)

        // Series
        CommandMenu(l10n["Series"]) {
            Button(AppCommands.title(CommandID.back, l10n)) { window?.goBack() }
                .keyboardShortcut(AppCommands.shortcut(CommandID.back))
                .disabled(!(window?.canGoBack ?? false))
            Button(AppCommands.title(CommandID.forward, l10n)) { window?.goForward() }
                .keyboardShortcut(AppCommands.shortcut(CommandID.forward))
                .disabled(!(window?.canGoForward ?? false))
        }

        // Analyze (v1.1)
        CommandMenu(l10n["Analyze"]) {
            AnalyzeMenuItems(l10n: l10n, window: window, canvasHasFocus: canvasFocus?.isActive ?? false)
        }

        // Help ▸ Licences and Acknowledgements: the licence notices shipped in Contents/Resources.
        CommandGroup(after: .help) {
            Button(l10n["Licences and Acknowledgements"]) { LicenceNotices.open() }
                .disabled(LicenceNotices.files.isEmpty)
        }
    }
}

/// Odak's LICENSE and THIRD-PARTY.md (the MIT and BSD-3 notices of the ported analysis code), copied into the app's
/// Resources by `Scripts/make-app.sh`. Opened in TextEdit (plain text; a .md file may have no other viewer).
enum LicenceNotices {
    static let names = ["LICENSE", "THIRD-PARTY.md"]

    /// The notices present in the app's Resources (none in a `swift run` build).
    static var files: [URL] {
        guard let resources = Bundle.main.resourceURL else { return [] }
        return names.map { resources.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    @MainActor static func open() {
        let urls = files
        guard !urls.isEmpty else { return }
        if let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(urls, withApplicationAt: editor, configuration: configuration)
        } else {
            for url in urls { NSWorkspace.shared.open(url) }
        }
    }
}

/// File ▸ Export…, Export Max Projection…, Export Again.
struct ExportMenuItems: View {
    let l10n: L10n
    let window: WindowModel?

    var body: some View {
        // Not while the ⌘K palette or an export sheet is up (no stacked sheets, no second export).
        let hasDocument = window?.document != nil && !(window?.exportModalIsUp ?? true)
        let multi = window?.isMultiSelect ?? false
        Button(multi ? l10n.format("Export %lld Series…", window?.selection.count ?? 0)
                     : AppCommands.title(CommandID.export, l10n)) { window?.startExport() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.export))
            .disabled(!hasDocument)
        Button(AppCommands.title(CommandID.exportMaxProjection, l10n)) { window?.startExportMaxProjection() }
        .keyboardShortcut(AppCommands.shortcut(CommandID.exportMaxProjection))
        .disabled(!hasDocument || multi || (window?.document?.seriesInfo.depth ?? 1) <= 1)
        // Before the first export there is nothing to repeat: ⌘E then opens the sheet.
        Button(AppCommands.title(CommandID.exportAgain, l10n)) { window?.exportAgain(l10n: l10n) }
            .keyboardShortcut(AppCommands.shortcut(CommandID.exportAgain))
            .disabled(!hasDocument)
        Button(AppCommands.title(CommandID.share, l10n)) { window?.share(l10n: l10n) }
            .disabled(!(window?.canShare ?? false))
    }
}

/// File ▸ Batch Export… and Show Export Progress (⌥⌘E, enabled while a batch of this session is shown).
struct BatchMenuItems: View {
    let l10n: L10n
    @ObservedObject var window: WindowModel
    @ObservedObject var center: BatchJobCenter

    var body: some View {
        Button(AppCommands.title(CommandID.batchExport, l10n)) { window.startBatchExport() }
            .disabled(window.document == nil || window.exportModalIsUp)
        Button(AppCommands.title(CommandID.showExportProgress, l10n)) { window.showExportProgress = true }
            .keyboardShortcut(AppCommands.shortcut(CommandID.showExportProgress))
            .disabled(center.current == nil)
    }
}

/// File ▸ Open Recent.
struct RecentFilesMenu: View {
    let l10n: L10n
    @ObservedObject var recents: RecentFiles

    var body: some View {
        Menu(l10n["Open Recent"]) {
            ForEach(recents.items) { item in
                Button(item.name) { OpenCoordinator.shared.open([item.url]) }
            }
            if !recents.items.isEmpty { Divider() }
            Button(l10n["Clear Menu"]) { recents.clear() }
                .disabled(recents.items.isEmpty)
        }
    }
}

/// The viewer part of the View menu.
struct ViewMenuItems: View {
    let l10n: L10n
    let window: WindowModel?
    let canvasHasFocus: Bool
    @AppStorage("showScaleBar") private var showScaleBar = true

    var body: some View {
        // ⌘K: the palette (not while another sheet is up).
        Button(AppCommands.title(CommandID.commandPalette, l10n)) { window?.showCommandPalette = true }
            .keyboardShortcut(AppCommands.shortcut(CommandID.commandPalette))
            .disabled(window == nil || (window?.showExportSheet ?? false) || (window?.showBatchExportSheet ?? false))
        Divider()
        if let window, let document = window.document {
            DocumentViewItems(l10n: l10n, window: window, document: document, canvasHasFocus: canvasHasFocus)
        } else {
            Menu(l10n["Channels"]) {}.disabled(true)
            Divider()
            Button(AppCommands.title(CommandID.previousSlice, l10n)) {}.disabled(true)
            Button(AppCommands.title(CommandID.nextSlice, l10n)) {}.disabled(true)
            Button(AppCommands.title(CommandID.maxProjection, l10n)) {}.disabled(true)
            Button(AppCommands.title(CommandID.splitChannels, l10n)) {}
                .keyboardShortcut(AppCommands.shortcut(CommandID.splitChannels))
                .disabled(true)
            Divider()
            Button(AppCommands.title(CommandID.showClipping, l10n)) {}.disabled(true)
            Button(AppCommands.title(CommandID.autoContrast, l10n)) {}
                .keyboardShortcut(AppCommands.shortcut(CommandID.autoContrast))
                .disabled(true)
            Menu(l10n["Palette"]) {}.disabled(true)
        }
        Divider()
        Toggle(AppCommands.title(CommandID.showScaleBar, l10n), isOn: $showScaleBar)
            .keyboardShortcut(AppCommands.shortcut(CommandID.showScaleBar))
        Divider()
        Button(AppCommands.title(CommandID.zoomIn, l10n)) { window?.viewport.zoomIn() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.zoomIn))
            .disabled(window?.document == nil)
        Button(AppCommands.title(CommandID.zoomOut, l10n)) { window?.viewport.zoomOut() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.zoomOut))
            .disabled(window?.document == nil)
        Button(AppCommands.title(CommandID.zoomToFit, l10n)) { window?.viewport.zoomToFit() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.zoomToFit))
            .disabled(window?.document == nil)
        Button(AppCommands.title(CommandID.actualSize, l10n)) { window?.viewport.actualSize() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.actualSize))
            .disabled(window?.document == nil)
        Divider()
        Button(AppCommands.title(CommandID.showMetadata, l10n)) { window?.showMetadata() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.showMetadata))
            .disabled(window?.document == nil)
        Button(AppCommands.title(CommandID.toggleInspector, l10n)) { window?.toggleInspector() }
            .keyboardShortcut(AppCommands.shortcut(CommandID.toggleInspector))
            .disabled(window?.document == nil)
        Divider()
    }
}

/// Items that depend on the document's state (observed so checkmarks stay current).
struct DocumentViewItems: View {
    let l10n: L10n
    @ObservedObject var window: WindowModel
    @ObservedObject var document: OpenDocument
    let canvasHasFocus: Bool

    var body: some View {
        let settings = document.currentSettings
        let canvas = canvasHasFocus
        let hasZ = document.seriesInfo.depth > 1 && !window.isMultiSelect
        Menu(l10n["Channels"]) {
            ForEach(Array(settings.prefix(9).enumerated()), id: \.offset) { c, channel in
                Toggle(channelTitle(c, channel.lut), isOn: Binding(
                    get: { channel.visible },
                    set: { try? document.setChannel(c, visible: $0) }))
                    .keyboardShortcut(AppCommands.shortcut(CommandID.toggleChannel(c + 1)))
            }
            Divider()
            ForEach(Array(settings.prefix(9).indices), id: \.self) { c in
                Toggle(AppCommands.title(CommandID.solo(c + 1), l10n), isOn: Binding(
                    get: { document.soloedChannel == c },
                    set: { _ in window.soloChannel(c) }))
                    .keyboardShortcut(AppCommands.shortcut(CommandID.solo(c + 1)))
                    .disabled(window.isMultiSelect)
            }
            Button(AppCommands.title(CommandID.exitSolo, l10n)) { window.exitSolo() }
                .disabled(document.soloedChannel == nil)
        }
        Divider()
        Button(AppCommands.title(CommandID.previousSlice, l10n)) { window.stepZ(by: -1) }
            .keyboardShortcut(canvas ? AppCommands.shortcut(CommandID.previousSlice) : nil)
            .disabled(!hasZ || document.projection == .max || document.z == 0)
        Button(AppCommands.title(CommandID.nextSlice, l10n)) { window.stepZ(by: 1) }
            .keyboardShortcut(canvas ? AppCommands.shortcut(CommandID.nextSlice) : nil)
            .disabled(!hasZ || document.projection == .max || document.z >= document.seriesInfo.depth - 1)
        Toggle(AppCommands.title(CommandID.maxProjection, l10n), isOn: Binding(
            get: { document.projection == .max },
            set: { document.setProjection($0 ? .max : .none) }))
            .keyboardShortcut(canvas ? AppCommands.shortcut(CommandID.maxProjection) : nil)
            .disabled(!hasZ)
        Toggle(AppCommands.title(CommandID.splitChannels, l10n), isOn: Binding(
            get: { document.viewMode == .split },
            set: { if $0 != (document.viewMode == .split) { window.toggleSplit() } }))
            .keyboardShortcut(AppCommands.shortcut(CommandID.splitChannels))
            .disabled(window.isMultiSelect)
        Toggle(AppCommands.title(CommandID.splitGrayscale, l10n), isOn: Binding(
            get: { document.splitGrayscale }, set: { _ in window.toggleSplitGrayscale() }))
            .disabled(window.isMultiSelect)
        Toggle(AppCommands.title(CommandID.splitMerge, l10n), isOn: Binding(
            get: { document.splitShowsMerge }, set: { _ in window.toggleSplitMerge() }))
            .disabled(window.isMultiSelect)
        Toggle(AppCommands.title(CommandID.splitLabels, l10n), isOn: Binding(
            get: { document.splitShowsLabels }, set: { _ in window.toggleSplitLabels() }))
            .disabled(window.isMultiSelect)
        Divider()
        Toggle(AppCommands.title(CommandID.showClipping, l10n), isOn: Binding(
            get: { document.clippingOverlay },
            set: { document.clippingOverlay = $0 }))
            .keyboardShortcut(canvas ? AppCommands.shortcut(CommandID.showClipping) : nil)
        Button(AppCommands.title(CommandID.autoContrast, l10n)) {
            Task { try? await document.autoContrast() }   // histograms off the main actor
        }
        .keyboardShortcut(AppCommands.shortcut(CommandID.autoContrast))
        .disabled(window.isMultiSelect)
        Menu(l10n["Palette"]) {
            PaletteButtons(document: document, l10n: l10n)
        }
    }

    private func channelTitle(_ index: Int, _ lut: LUTPreset) -> String {
        l10n.format("Ch%lld (%@)", index + 1, ViewerFormat.lutName(lut, l10n: l10n))
    }
}

/// Edit ▸ Undo / Redo. While a text editor (a field being edited: search, Min/Max/Gamma, the export template) is
/// the key window's first responder, they are the text's own Undo/Redo: plain titles, enabled from the editor's
/// undo manager, sent down the responder chain. Otherwise they are the document's display-settings history, named
/// per step ("Undo Gamma Change"). `UndoMenuState.make` decides; `TextUndoMonitor` tracks the editor.
struct UndoMenuItems: View {
    let l10n: L10n
    let window: WindowModel?

    var body: some View {
        if let document = window?.document {
            DocumentUndoItems(l10n: l10n, document: document, text: TextUndoMonitor.shared)
        } else {
            NoDocumentUndoItems(l10n: l10n, text: TextUndoMonitor.shared)
        }
    }
}

/// Observes the document and the text editor so titles and enabled states follow both.
struct DocumentUndoItems: View {
    let l10n: L10n
    @ObservedObject var document: OpenDocument
    @ObservedObject var text: TextUndoMonitor

    var body: some View {
        UndoButtons(menu: UndoMenuState.make(text: text.state, undo: document.undoAction, redo: document.redoAction,
                                             l10n: l10n),
                    undoDocument: { document.undo() }, redoDocument: { document.redo() })
    }
}

/// Windows without a document (Settings): only text undo.
struct NoDocumentUndoItems: View {
    let l10n: L10n
    @ObservedObject var text: TextUndoMonitor

    var body: some View {
        UndoButtons(menu: UndoMenuState.make(text: text.state, undo: nil, redo: nil, l10n: l10n),
                    undoDocument: {}, redoDocument: {})
    }
}

private struct UndoButtons: View {
    let menu: UndoMenuState
    let undoDocument: () -> Void
    let redoDocument: () -> Void

    var body: some View {
        Button(menu.undoTitle) {
            if menu.routesToText { TextEditingUndo.send(redo: false) } else { undoDocument() }
        }
        .keyboardShortcut(AppCommands.shortcut(CommandID.undo))
        .disabled(!menu.undoEnabled)
        Button(menu.redoTitle) {
            if menu.routesToText { TextEditingUndo.send(redo: true) } else { redoDocument() }
        }
        .keyboardShortcut(AppCommands.shortcut(CommandID.redo))
        .disabled(!menu.redoEnabled)
    }
}

/// Sends undo:/redo: down the responder chain (the text editor's own undo manager).
@MainActor
enum TextEditingUndo {
    static func send(redo: Bool) {
        NSApp.sendAction(redo ? Selector(("redo:")) : Selector(("undo:")), to: nil, from: nil)
    }
}
