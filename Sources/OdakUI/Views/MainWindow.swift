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
            .background(WindowConfigurator(onWindow: { [model] in model.hostWindow = $0 },
                                           onWillClose: { [model, coordinator] in
                // The window is really closing (not a tab being hidden): release the document and the files it
                // shared.
                coordinator.windowClosed(model.id)
                model.removeOwnShareFolders()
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
            //
            // The inspector is laid out inside the detail column (not `.inspector`, which adds a column of its
            // own with its own toolbar section): the toolbar is one continuous bar over the image and the
            // inspector, with Export at the window's right edge (Main board, "Unified toolbar").
            VStack(spacing: 0) {
                NavigationSplitView {
                    SeriesList(model: model, document: doc, thumbnails: thumbnails)
                        .navigationSplitViewColumnWidth(min: 220, ideal: 272, max: 420)
                } detail: {
                    InspectorSplit(isPresented: model.showInspector) {
                        ViewerDetail(model: model, document: doc)
                    } inspector: {
                        InspectorView(model: model, document: doc)
                    }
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
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 2) {
                Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                    .help(AppCommands.help(CommandID.back, l10n))
                    .accessibilityLabel(AppCommands.title(CommandID.back, l10n))
                    .disabled(!model.canGoBack)
                Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                    .help(AppCommands.help(CommandID.forward, l10n))
                    .accessibilityLabel(AppCommands.title(CommandID.forward, l10n))
                    .disabled(!model.canGoForward)
            }
        }
        // The title: the toolbar's centred item, flexible and truncated in the middle.
        ToolbarItem(placement: .principal) {
            if let doc = model.document {
                DocumentTitle(model: model, document: doc)
            } else {
                ToolbarTitle(title: "Odak", subtitle: l10n["No file open"])
            }
        }
        // Separate items, laid out flush with the window's right edge.
        ToolbarItemGroup(placement: .primaryAction) {
            Group {
                if let doc = model.document {
                    ProjectionPicker(document: doc, disabled: model.isMultiSelect)
                } else {
                    ProjectionPickerDisabled()
                }
            }
            Group {
                if let doc = model.document {
                    ViewModePicker(model: model, document: doc)
                } else {
                    ViewModePickerDisabled()
                }
            }
            BatchAnalysisProgressControl(window: model, center: model.jobs)
            AnalysisOverlayToggle(state: model.analysis.overlay)
            Group {
                if let doc = model.document {
                    ClippingToggle(document: doc)
                } else {
                    ClippingToggleDisabled()
                }
            }
            Button { model.showMetadata() } label: { Image(systemName: "info.circle") }
                .help(AppCommands.help(CommandID.showMetadata, l10n))
                .accessibilityLabel(AppCommands.title(CommandID.showMetadata, l10n))
                .disabled(model.document == nil)
            ShareToolbarButton(model: model)
            ExportProgressControl(window: model, center: model.jobs)
            Button { model.startExport() } label: {
                Label(model.isMultiSelect ? l10n.format("Export %lld Series…", model.selection.count) : l10n["Export"],
                      systemImage: "tray.and.arrow.down")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(AccentToolbarButtonStyle())
            .help(model.isMultiSelect
                  ? l10n.format("%@ (%@)", l10n.format("Export %lld Series…", model.selection.count),
                                AppCommands.command(CommandID.export)?.shortcut?.display ?? "⇧⌘E")
                  : AppCommands.help(CommandID.export, l10n))
            .disabled(model.document == nil)
        }
    }
}

/// The toolbar's Export button (Main board): accent-filled, white icon and title, 28 points high, 12-point
/// padding, 6-point corners. Toolbars do not honour `.borderedProminent`, so it is drawn here. Pressed: darker;
/// disabled or in an inactive window: the neutral fill of a toolbar button.
struct AccentToolbarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AccentToolbarButton(configuration: configuration)
    }
}

/// The body of `AccentToolbarButtonStyle` (a view, so it can read the focus and window state).
private struct AccentToolbarButton: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        let prominent = isEnabled && activeState != .inactive
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(prominent ? Color.white : Color.primary.opacity(isEnabled ? 0.85 : 0.35))
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(prominent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(0.08)),
                        in: shape)
            .overlay(shape.fill(Color.black.opacity(configuration.isPressed && prominent ? 0.18 : 0)))
            // Keyboard focus (Full Keyboard Access): the system focus ring colour around the button.
            .overlay(shape.inset(by: -2).strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor),
                                                      lineWidth: isFocused ? 3 : 0))
            .contentShape(shape)
    }
}

/// File ▸ Share… in the toolbar (between Info and Export, Main board): the current view as a PNG in the system
/// share picker, which hangs from this button. Disabled with no document, in multi-select and while the image is
/// being rendered.
struct ShareToolbarButton: View {
    @ObservedObject var model: WindowModel
    @AppStorage("showScaleBar") private var showScaleBar = true
    @Environment(\.l10n) private var l10n

    var body: some View {
        Button { model.share(scaleBar: showScaleBar, l10n: l10n) } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .help(AppCommands.help(CommandID.share, l10n))
        .accessibilityLabel(l10n["Share"])
        .disabled(!model.canShare)
        .background(ShareAnchor(model: model))
    }
}

/// Hands the Share button's view to the window model, so the share picker can hang from it.
private struct ShareAnchor: NSViewRepresentable {
    let model: WindowModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        model.shareAnchor = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        model.shareAnchor = nsView
    }
}

/// The detail column: the viewer with the inspector on its right, under one toolbar. The inspector is 320 points
/// wide at first, resizable from 280 to 440 by its leading edge (the width is remembered), and slides in and out.
struct InspectorSplit<Main: View, Inspector: View>: View {
    static var minWidth: CGFloat { 280 }
    static var maxWidth: CGFloat { 440 }

    let isPresented: Bool
    let main: () -> Main
    let inspector: () -> Inspector
    @AppStorage("inspectorWidth") private var storedWidth: Double = 320
    @State private var dragStartWidth: CGFloat?

    init(isPresented: Bool, @ViewBuilder main: @escaping () -> Main,
         @ViewBuilder inspector: @escaping () -> Inspector) {
        self.isPresented = isPresented
        self.main = main
        self.inspector = inspector
    }

    var body: some View {
        let width = min(max(CGFloat(storedWidth), Self.minWidth), Self.maxWidth)
        HStack(spacing: 0) {
            main()
                .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
            if isPresented {
                HStack(spacing: 0) {
                    InspectorResizeHandle { translation in
                        let start = dragStartWidth ?? width
                        if dragStartWidth == nil { dragStartWidth = start }
                        storedWidth = Double(min(max(start - translation, Self.minWidth), Self.maxWidth))
                    } onEnd: {
                        dragStartWidth = nil
                    }
                    inspector()
                        .frame(width: width)
                        .frame(maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
                .transition(.move(edge: .trailing))
            }
        }
        .clipped()
        .animation(.easeInOut(duration: 0.2), value: isPresented)
    }
}

/// The inspector's leading edge: a hairline that can be dragged (a wider invisible grip, the resize cursor).
private struct InspectorResizeHandle: View {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    // `set`, never push/pop: a push would stay unbalanced if the inspector hid under the pointer.
                    .onContinuousHover { phase in
                        switch phase {
                        case .active: NSCursor.resizeLeftRight.set()
                        case .ended: NSCursor.arrow.set()
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { onDrag($0.translation.width) }
                        .onEnded { _ in onEnd() })
            }
            .accessibilityHidden(true)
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

    @ViewBuilder
    private func viewport(_ series: LIFSeries) -> some View {
        let label = ViewerFormat.canvasAccessibilityLabel(name: series.name, z: document.z, depth: series.depth,
                                                          maxProjection: document.projection == .max, l10n: l10n)
        let split = document.viewMode == .split
        // One canvas for both modes (the split view adds bands around it), so keyboard focus stays on the image.
        ViewportView(model: model, document: document, canvas: model.canvas, probe: model.probe,
                     pixelSizeMicrons: series.pixelSizeMicrons.x,
                     accessibilityLabel: split ? label + ", " + l10n["Channel tiles — zoom, pan and Z are synchronised"]
                                               : label,
                     split: split, splitEmpty: split && document.splitTiles.isEmpty)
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
    /// The split view: bands above and below the canvas, tiles in the canvas (SplitView board).
    var split = false
    /// The split view with every channel hidden.
    var splitEmpty = false
    @AppStorage("showScaleBar") private var showScaleBar = true
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(spacing: 0) {
            if split { SplitTopBand(model: model, document: document, tileCount: canvas.tiles.count) }
            canvasView
            if split { SplitBottomBand(document: document, probe: probe, analysisHover: model.analysis.hover) }
        }
        .background(Color.black)
    }

    private var canvasView: some View {
        // The split view shows its tiles once they are rendered (until then, the last frame).
        let tiles = split ? canvas.tiles : []
        return ImageCanvas(image: canvas.image, tiles: tiles.isEmpty ? nil : tiles.map(\.image),
                           viewport: model.viewport, accessibilityLabel: accessibilityLabel,
                           onFocusChange: { model.canvasFocusChanged(firstResponder: $0, windowIsKey: $1,
                                                                     hasAttachedSheet: $2) },
                           onPointer: { model.pointerMoved(toImagePixel: $0) },
                           onPointerTile: { model.analysis.pointerTile = $0 },
                           onKey: { Self.handle($0, model: model) },
                           onTileDoubleClick: { index in
                               if tiles.indices.contains(index) { model.openTile(tiles[index].tile) }
                           },
                           editing: model.analysis.editing)
            .overlay {
                AnalysisOverlayCanvas(state: model.analysis.overlay, hover: model.analysis.hover,
                                      viewport: model.viewport, tileCount: split && !tiles.isEmpty ? tiles.count : nil,
                                      splitEmpty: splitEmpty, imageSize: imageSize(tiles))
            }
            .overlay(alignment: .topTrailing) {
                if !split { ZoomCapsule(viewport: model.viewport).padding(12) }
            }
            .overlay(alignment: .topLeading) {
                // The split view shows the clipping and solo chips in its band; the analysis chips stay on the image.
                VStack(alignment: .leading, spacing: 8) {
                    if !split {
                        CanvasStatusChips(document: document, clipping: model.clipping) { model.exitSolo() }
                    }
                    AnalysisCanvasChips(state: model.analysis.overlay, model: model.analysis, document: document) {
                        model.setZ($0)
                    }
                    CellEditTools(editing: model.analysis.editing)
                }
                .padding(12)
            }
            .overlay {
                if split, let first = tiles.first {
                    SplitTileOverlay(document: document, viewport: model.viewport, tiles: tiles.map(\.tile),
                                     imageSize: CGSize(width: first.image.width, height: first.image.height),
                                     pixelSizeMicrons: pixelSizeMicrons, showScaleBar: showScaleBar)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !split, showScaleBar, canvas.image != nil {
                    ScaleBarOverlay(pixelSizeMicrons: pixelSizeMicrons, viewport: model.viewport)
                        .padding(.trailing, 28)
                        .padding(.bottom, 26)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if !split, let readout = probe.readout {
                    PixelReadoutView(readout: readout, analysisHover: model.analysis.hover).padding(12)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if splitEmpty { SplitEmptyMessage() }
            }
            .overlay {
                CellEditOverlay(model: model.analysis, viewport: model.viewport,
                                tileCount: split && !tiles.isEmpty ? tiles.count : nil, splitEmpty: splitEmpty,
                                imageSize: imageSize(tiles))
            }
            .overlay {
                AnalysisTooltip(state: model.analysis.overlay, hover: model.analysis.hover,
                                pointer: model.analysis.hover.pointer, viewport: model.viewport,
                                tileCount: split && !tiles.isEmpty ? tiles.count : nil, splitEmpty: splitEmpty,
                                imageSize: imageSize(tiles))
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

    /// The image's size in pixels (the first tile's in the split view).
    private func imageSize(_ tiles: [TileImage]) -> CGSize {
        if let first = tiles.first { return CGSize(width: first.image.width, height: first.image.height) }
        if let image = canvas.image { return CGSize(width: image.width, height: image.height) }
        return .zero
    }

    static func handle(_ key: CanvasKey, model: WindowModel) {
        switch key {
        case .previousSlice: model.stepZ(by: -1)
        case .nextSlice: model.stepZ(by: 1)
        case .toggleProjection: model.toggleProjection()
        case .zoomIn: model.viewport.zoomIn()
        case .toggleClipping: model.toggleClipping()
        case .exitSolo: model.exitSolo()
        case .toggleAnalysisOverlay: model.toggleAnalysisOverlay()
        }
    }
}

/// Hides the window's own title text (the toolbar shows `ToolbarTitle` centred instead) while keeping the
/// title for the Window menu, Mission Control and tabs, and reports when the NSWindow really closes
/// (`willCloseNotification`). Hiding a native tab or other view-tree changes do not close the window.
private struct WindowConfigurator: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void
    var onWillClose: () -> Void

    func makeNSView(context: Context) -> ConfiguratorView {
        let view = ConfiguratorView()
        view.onWindow = onWindow
        view.onWillClose = onWillClose
        return view
    }

    func updateNSView(_ nsView: ConfiguratorView, context: Context) {
        nsView.onWindow = onWindow
        nsView.onWillClose = onWillClose
    }

    final class ConfiguratorView: NSView {
        var onWindow: (NSWindow) -> Void = { _ in }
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
            onWindow(window)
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
