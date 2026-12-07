import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The menu bar (MenuBar design board). Every viewer command lives here with its shortcut, so Help ▸ Search
/// finds it. Commands act on the key window's `WindowModel` (published with `focusedSceneObject`).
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
        InspectorCommands()

        // File
        CommandGroup(replacing: .newItem) {
            Button(l10n["Open…"]) { OpenCoordinator.shared.showOpenPanel() }
                .keyboardShortcut("o")
            RecentFilesMenu(l10n: l10n, recents: RecentFiles.shared)
        }
        CommandGroup(replacing: .importExport) {
            // Multi-select (batch) export is Task 17: these act on the shown series only.
            ExportMenuItems(l10n: l10n, window: window)
            Divider()
            Button(l10n["Show .lif in Finder"]) {
                if let url = window?.document?.file.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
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

        // Series
        CommandMenu(l10n["Series"]) {
            Button(l10n["Back"]) { window?.goBack() }
                .keyboardShortcut("[")
                .disabled(!(window?.canGoBack ?? false))
            Button(l10n["Forward"]) { window?.goForward() }
                .keyboardShortcut("]")
                .disabled(!(window?.canGoForward ?? false))
        }
    }
}

/// File ▸ Export…, Export Max Projection…, Export Again.
struct ExportMenuItems: View {
    let l10n: L10n
    let window: WindowModel?

    var body: some View {
        let canExport = window?.document != nil && !(window?.isMultiSelect ?? true)
        Button(l10n["Export…"]) { window?.showExportSheet = true }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!canExport)
        Button(l10n["Export Max Projection…"]) {
            guard let window, let doc = window.document else { return }
            doc.setProjection(.max)
            window.showExportSheet = true
        }
        .keyboardShortcut("e", modifiers: [.command, .option, .shift])
        .disabled(!canExport || (window?.document?.seriesInfo.depth ?? 1) <= 1)
        // Before the first export there is nothing to repeat: ⌘E then opens the sheet.
        Button(l10n["Export Again"]) { window?.exportAgain(l10n: l10n) }
            .keyboardShortcut("e")
            .disabled(!canExport)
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
        if let window, let document = window.document {
            DocumentViewItems(l10n: l10n, window: window, document: document, canvasHasFocus: canvasHasFocus)
        } else {
            Menu(l10n["Channels"]) {}.disabled(true)
            Divider()
            Button(l10n["Previous Slice"]) {}.disabled(true)
            Button(l10n["Next Slice"]) {}.disabled(true)
            Button(l10n["Max Projection"]) {}.disabled(true)
            Divider()
            Button(l10n["Show Clipping"]) {}.disabled(true)
            Menu(l10n["Palette"]) {}.disabled(true)
        }
        Divider()
        Toggle(l10n["Show Scale Bar"], isOn: $showScaleBar)
            .keyboardShortcut("b", modifiers: [.command, .shift])
        Divider()
        Button(l10n["Zoom In"]) { window?.viewport.zoomIn() }
            .keyboardShortcut("+")
            .disabled(window?.document == nil)
        Button(l10n["Zoom Out"]) { window?.viewport.zoomOut() }
            .keyboardShortcut("-")
            .disabled(window?.document == nil)
        Button(l10n["Zoom to Fit"]) { window?.viewport.zoomToFit() }
            .keyboardShortcut("0")
            .disabled(window?.document == nil)
        Button(l10n["Actual Size"]) { window?.viewport.actualSize() }
            .keyboardShortcut("0", modifiers: [.command, .option])
            .disabled(window?.document == nil)
        Divider()
        Button(l10n["Show Metadata"]) { window?.showMetadata() }
            .keyboardShortcut("i")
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
                    .keyboardShortcut(KeyEquivalent(Character(String(c + 1))), modifiers: .command)
            }
            Divider()
            ForEach(Array(settings.prefix(9).indices), id: \.self) { c in
                Toggle(l10n.format("Solo Ch%lld", c + 1), isOn: Binding(
                    get: { document.soloedChannel == c },
                    set: { _ in window.soloChannel(c) }))
                    .keyboardShortcut(KeyEquivalent(Character(String(c + 1))), modifiers: [.command, .option])
                    .disabled(window.isMultiSelect)
            }
            Button(l10n["Exit Solo"]) { window.exitSolo() }
                .disabled(document.soloedChannel == nil)
        }
        Divider()
        Button(l10n["Previous Slice"]) { window.stepZ(by: -1) }
            .keyboardShortcut(canvas ? KeyboardShortcut(.leftArrow, modifiers: []) : nil)
            .disabled(!hasZ || document.projection == .max || document.z == 0)
        Button(l10n["Next Slice"]) { window.stepZ(by: 1) }
            .keyboardShortcut(canvas ? KeyboardShortcut(.rightArrow, modifiers: []) : nil)
            .disabled(!hasZ || document.projection == .max || document.z >= document.seriesInfo.depth - 1)
        Toggle(l10n["Max Projection"], isOn: Binding(
            get: { document.projection == .max },
            set: { document.setProjection($0 ? .max : .none) }))
            .keyboardShortcut(canvas ? KeyboardShortcut("m", modifiers: []) : nil)
            .disabled(!hasZ)
        Divider()
        Toggle(l10n["Show Clipping"], isOn: Binding(
            get: { document.clippingOverlay },
            set: { document.clippingOverlay = $0 }))
            .keyboardShortcut(canvas ? KeyboardShortcut("s", modifiers: []) : nil)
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
        .keyboardShortcut("z")
        .disabled(!menu.undoEnabled)
        Button(menu.redoTitle) {
            if menu.routesToText { TextEditingUndo.send(redo: true) } else { redoDocument() }
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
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
