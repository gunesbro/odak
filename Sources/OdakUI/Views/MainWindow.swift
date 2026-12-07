import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// One viewer window. Shows the empty state until a file is opened, then a sidebar / canvas / inspector
/// split. `fileURL` is the window's scene value (`WindowGroup(for: URL.self)`), so SwiftUI restores windows
/// with their files and `openWindow(value:)` brings an already open file forward.
public struct MainWindow: View {
    @Binding var fileURL: URL?
    @StateObject private var model: WindowModel
    @ObservedObject private var recents: RecentFiles
    private let coordinator: OpenCoordinator
    @Environment(\.l10n) private var l10n
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var activeState
    @State private var dropTargeted = false

    public init(fileURL: Binding<URL?>, model: WindowModel? = nil, recents: RecentFiles = .shared,
                coordinator: OpenCoordinator = .shared) {
        _fileURL = fileURL
        _model = StateObject(wrappedValue: model ?? WindowModel(recents: recents))
        self.recents = recents
        self.coordinator = coordinator
    }

    public var body: some View {
        content
            // The palette's sheet hangs off the content, the export sheet off the window's root: one sheet
            // modifier per view.
            .sheet(isPresented: $model.showCommandPalette, onDismiss: { model.runPendingPaletteCommand() }) {
                CommandPalette(window: model, l10n: l10n).localized(l10n)
            }
            .frame(minWidth: 760, minHeight: 480)
            .navigationTitle(windowTitle)
            .navigationSubtitle(windowSubtitle)
            .toolbar { toolbar }
            .background(WindowConfigurator(onWillClose: { [model, coordinator] in
                // The window is really closing (not a tab being hidden): release the document.
                coordinator.windowClosed(model.id)
                Task { await model.close() }
            }))
            .dropDestination(for: URL.self) { urls, _ in
                let lifs = urls.filter(OpenCoordinator.isLIF)
                guard !lifs.isEmpty else { return false }
                coordinator.open(lifs, preferring: model.id)
                return true
            } isTargeted: { dropTargeted = $0 }
            .focusedSceneObject(model)
            .focusedSceneObject(model.canvasFocus)
            .sheet(isPresented: $model.showExportSheet) {
                if let doc = model.document {
                    ExportSheet(model: model, document: doc, exporter: model.exporter).localized(l10n)
                }
            }
            .background {
                // The batch sheet hangs off its own (empty) view: one sheet modifier per view.
                Color.clear.sheet(isPresented: $model.showBatchExportSheet) {
                    if let doc = model.document {
                        BatchExportSheet(window: model, document: doc, zMode: model.batchSheetZMode).localized(l10n)
                    }
                }
            }
            .task(id: fileURL) {
                if let fileURL { await model.load(fileURL) }
            }
            .onAppear { coordinator.windowAppeared(model.id, openWindow: openWindow) }
            .onChange(of: model.phase, initial: true) {
                // A failed open clears the scene value, so opening the same file again (after fixing it,
                // or once it finished copying) runs the load again instead of matching the old task id.
                if case .failed = model.phase { fileURL = nil }
                syncRegistration()
            }
            .onChange(of: activeState, initial: true) { _, state in
                if state == .key {
                    coordinator.windowBecameKey(model.id)
                    model.becameKey()
                }
            }
            // The document lives as long as the NSWindow (`WindowConfigurator.onWillClose`). `onDisappear` can also come
            // for a window that stays open (a background tab), so it only does cleanup that is safe then:
            // hide the pixel readout.
            .onDisappear { model.pointerMoved(toImagePixel: nil) }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let doc = model.document, let thumbnails = model.thumbnails {
            // The Z bar spans the whole window under the sidebar, the image and the inspector (Main board);
            // when it is hidden (single plane, multi-select) the split view takes the full height.
            VStack(spacing: 0) {
                NavigationSplitView {
                    SeriesList(model: model, document: doc, thumbnails: thumbnails)
                        .navigationSplitViewColumnWidth(min: 220, ideal: 272, max: 420)
                } detail: {
                    ViewerDetail(model: model, document: doc)
                }
                .inspector(isPresented: $model.showInspector) {
                    InspectorView(model: model, document: doc)
                        .inspectorColumnWidth(min: 280, ideal: 320, max: 440)
                }
                WindowZBar(model: model, document: doc)
            }
        } else if case .opening(let url) = model.phase {
            ZStack {
                Color.black
                StatusPill(text: l10n.format("Opening “%@”…", url.lastPathComponent))
            }
        } else {
            EmptyStateView(recents: recents, isDropTargeted: dropTargeted, failure: failure,
                           onOpen: { coordinator.showOpenPanel() },
                           onOpenRecent: { coordinator.open([$0], preferring: model.id) },
                           onDismissFailure: {
                               model.dismissFailure()
                               fileURL = nil
                           })
        }
    }

    private var failure: (name: String, message: String)? {
        guard case .failed(let url, let reason) = model.phase else { return nil }
        return (url.lastPathComponent, reason.message(l10n))
    }


    // MARK: Title

    private var windowTitle: String {
        guard let doc = model.document else { return "Odak" }
        return doc.file.url.lastPathComponent
    }

    private var windowSubtitle: String {
        guard let doc = model.document else { return l10n["No file open"] }
        return doc.seriesInfo.name
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                .help(AppCommands.help(CommandID.back, l10n))
                .accessibilityLabel(AppCommands.title(CommandID.back, l10n))
                .disabled(!model.canGoBack)
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                .help(AppCommands.help(CommandID.forward, l10n))
                .accessibilityLabel(AppCommands.title(CommandID.forward, l10n))
                .disabled(!model.canGoForward)
        }
        ToolbarItem(placement: .principal) {
            if let doc = model.document {
                DocumentTitle(model: model, document: doc)
            } else {
                ToolbarTitle(title: "Odak", subtitle: l10n["No file open"])
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let doc = model.document {
                ProjectionPicker(document: doc, disabled: model.isMultiSelect)
                ClippingToggle(document: doc)
            } else {
                ProjectionPickerDisabled()
                ClippingToggleDisabled()
            }
            Button { model.showMetadata() } label: { Image(systemName: "info.circle") }
                .help(AppCommands.help(CommandID.showMetadata, l10n))
                .accessibilityLabel(AppCommands.title(CommandID.showMetadata, l10n))
                .disabled(model.document == nil)
            ExportProgressControl(window: model, center: model.jobs)
            Button { model.startExport() } label: {
                Label(model.isMultiSelect ? l10n.format("Export %lld Series…", model.selection.count) : l10n["Export"],
                      systemImage: "square.and.arrow.down")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .help(model.isMultiSelect
                  ? l10n.format("%@ (%@)", l10n.format("Export %lld Series…", model.selection.count),
                                AppCommands.command(CommandID.export)?.shortcut?.display ?? "⇧⌘E")
                  : AppCommands.help(CommandID.export, l10n))
            .disabled(model.document == nil)
        }
    }
}

/// Title and subtitle for an open document (observes it so the series name stays current).
struct DocumentTitle: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        if model.isMultiSelect {
            ToolbarTitle(title: l10n.format("%lld series selected", model.selection.count),
                         subtitle: document.file.url.lastPathComponent)
        } else {
            ToolbarTitle(title: document.seriesInfo.name,
                         subtitle: ViewerFormat.subtitle(fileName: document.file.url.lastPathComponent,
                                                         metadata: document.seriesInfo.metadata,
                                                         locale: l10n.locale))
        }
    }
}

/// The Slice | Max projection segmented control.
struct ProjectionPicker: View {
    @ObservedObject var document: OpenDocument
    var disabled: Bool
    @Environment(\.l10n) private var l10n

    var body: some View {
        Picker(l10n["View"], selection: Binding(get: { document.projection },
                                                 set: { document.setProjection($0) })) {
            Text(l10n["Slice"]).tag(ProjectionMode.none)
            Text(l10n["Max projection"]).tag(ProjectionMode.max)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(disabled || document.seriesInfo.depth <= 1)
        .help(l10n.format("%@ (%@)", l10n["Slice or maximum-intensity projection"],
                          AppCommands.command(CommandID.maxProjection)?.shortcut?.display ?? "M"))
    }
}

/// Toolbar: Show Clipping (S), pressed while the overlay is on.
struct ClippingToggle: View {
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        Toggle(isOn: $document.clippingOverlay) {
            Label(AppCommands.title(CommandID.showClipping, l10n), systemImage: "square.split.diagonal")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help(AppCommands.help(CommandID.showClipping, l10n))
        .accessibilityLabel(AppCommands.title(CommandID.showClipping, l10n))
    }
}

struct ClippingToggleDisabled: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        Toggle(isOn: .constant(false)) {
            Label(AppCommands.title(CommandID.showClipping, l10n), systemImage: "square.split.diagonal")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help(AppCommands.help(CommandID.showClipping, l10n))
        .disabled(true)
    }
}

struct ProjectionPickerDisabled: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        Picker(l10n["View"], selection: .constant(ProjectionMode.none)) {
            Text(l10n["Slice"]).tag(ProjectionMode.none)
            Text(l10n["Max projection"]).tag(ProjectionMode.max)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(true)
    }
}

/// Canvas plus the Z bar.
struct ViewerDetail: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        let series = document.seriesInfo
        if model.isMultiSelect, let thumbnails = model.thumbnails {
            SelectionGrid(model: model, document: document, thumbnails: thumbnails)
                .overlay(alignment: .bottom) {
                    ToastOverlay(toasts: model.toasts).padding(.bottom, 16)
                }
        } else {
            viewport(series)
        }
    }

    private func viewport(_ series: LIFSeries) -> some View {
        ViewportView(model: model, document: document, canvas: model.canvas, probe: model.probe,
                     pixelSizeMicrons: series.pixelSizeMicrons.x,
                     accessibilityLabel: ViewerFormat.canvasAccessibilityLabel(
                        name: series.name, z: document.z, depth: series.depth,
                        maxProjection: document.projection == .max, l10n: l10n))
            .overlay(alignment: .bottom) {
                ToastOverlay(toasts: model.toasts).padding(.bottom, 16)
            }
    }
}

/// The full-width Z bar at the bottom of the window; nothing (no strip) for a single plane or in multi-select.
struct WindowZBar: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument

    var body: some View {
        if document.seriesInfo.depth > 1, !model.isMultiSelect {
            ZBar(document: document) { model.setZ($0) }
        }
    }
}

/// The black canvas with its overlays. Observes only the canvas, the readout and (through the canvas view)
/// the viewport; `model` is not observed here, it only receives events.
struct ViewportView: View {
    let model: WindowModel
    /// Not observed here: the status chips observe it themselves.
    let document: OpenDocument
    @ObservedObject var canvas: CanvasModel
    @ObservedObject var probe: PixelProbe
    let pixelSizeMicrons: Double
    let accessibilityLabel: String
    @AppStorage("showScaleBar") private var showScaleBar = true
    @Environment(\.l10n) private var l10n

    var body: some View {
        ImageCanvas(image: canvas.image, viewport: model.viewport, accessibilityLabel: accessibilityLabel,
                    onFocusChange: { model.canvasFocusChanged(firstResponder: $0, windowIsKey: $1,
                                                              hasAttachedSheet: $2) },
                    onPointer: { model.pointerMoved(toImagePixel: $0) },
                    onKey: { handle($0) })
            .overlay(alignment: .topTrailing) {
                ZoomCapsule(viewport: model.viewport).padding(12)
            }
            .overlay(alignment: .topLeading) {
                CanvasStatusChips(document: document, clipping: model.clipping) { model.exitSolo() }
                    .padding(12)
            }
            .overlay(alignment: .bottomTrailing) {
                if showScaleBar, canvas.image != nil {
                    ScaleBarOverlay(pixelSizeMicrons: pixelSizeMicrons, viewport: model.viewport)
                        .padding(.trailing, 28)
                        .padding(.bottom, 26)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let readout = probe.readout {
                    PixelReadoutView(readout: readout).padding(12).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                Group {
                    if canvas.isRenderingSlowly {
                        StatusPill(text: l10n["Rendering…"],
                                   detail: l10n["You can work while the rest loads"])
                    } else if let failure = canvas.failure {
                        StatusPill(text: l10n["Couldn’t render this view"], detail: failure.message(l10n),
                                   showsProgress: false)
                    }
                }
                .padding(.top, 12)
                .allowsHitTesting(false)
            }
            .background(Color.black)
    }

    private func handle(_ key: CanvasKey) {
        switch key {
        case .previousSlice: model.stepZ(by: -1)
        case .nextSlice: model.stepZ(by: 1)
        case .toggleProjection: model.toggleProjection()
        case .zoomIn: model.viewport.zoomIn()
        case .toggleClipping: model.toggleClipping()
        case .exitSolo: model.exitSolo()
        }
    }
}

/// Hides the window's own title text (the toolbar shows `ToolbarTitle` centred instead) while keeping the
/// title for the Window menu, Mission Control and tabs, and reports when the NSWindow really closes
/// (`willCloseNotification`). Hiding a native tab or other view-tree changes do not close the window.
private struct WindowConfigurator: NSViewRepresentable {
    var onWillClose: () -> Void

    func makeNSView(context: Context) -> ConfiguratorView {
        let view = ConfiguratorView()
        view.onWillClose = onWillClose
        return view
    }

    func updateNSView(_ nsView: ConfiguratorView, context: Context) {
        nsView.onWillClose = onWillClose
    }

    final class ConfiguratorView: NSView {
        var onWillClose: () -> Void = {}
        private weak var observedWindow: NSWindow?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let observedWindow, observedWindow !== newWindow {
                NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification,
                                                          object: observedWindow)
                self.observedWindow = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== observedWindow else { return }
            window.titleVisibility = .hidden
            observedWindow = window
            NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            onWillClose()
        }
    }
}

extension MainWindow {
    /// Keeps the coordinator's view of this window current: empty windows can take a file, open ones are
    /// brought forward when their file is opened again.
    private func syncRegistration() {
        switch model.phase {
        case .open, .opening:
            if let url = fileURL ?? model.document?.file.url { coordinator.registerFile(model.id, url: url) }
        case .empty, .failed:
            let binding = $fileURL
            coordinator.registerEmpty(model.id) { url in binding.wrappedValue = url }
        }
    }
}
