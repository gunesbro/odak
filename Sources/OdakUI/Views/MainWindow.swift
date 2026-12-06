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
            .frame(minWidth: 760, minHeight: 480)
            .navigationTitle(windowTitle)
            .navigationSubtitle(windowSubtitle)
            .toolbar { toolbar }
            .background(WindowConfigurator())
            .dropDestination(for: URL.self) { urls, _ in
                let lifs = urls.filter(OpenCoordinator.isLIF)
                guard !lifs.isEmpty else { return false }
                coordinator.open(lifs, preferring: model.id)
                return true
            } isTargeted: { dropTargeted = $0 }
            .focusedSceneObject(model)
            .sheet(isPresented: $model.showExportSheet) {
                ExportPlaceholderSheet(seriesCount: model.selection.count).localized(l10n)
            }
            .task(id: fileURL) {
                if let fileURL { await model.load(fileURL) }
            }
            .onAppear { coordinator.windowAppeared(model.id, openWindow: openWindow) }
            .onChange(of: model.phase, initial: true) { syncRegistration() }
            .onChange(of: activeState, initial: true) { _, state in
                if state == .key {
                    coordinator.windowBecameKey(model.id)
                    model.becameKey()
                }
            }
            .onDisappear {
                coordinator.windowClosed(model.id)
                let model = self.model
                Task { await model.close() }
            }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let doc = model.document, let thumbnails = model.thumbnails {
            NavigationSplitView {
                SeriesList(model: model, document: doc, thumbnails: thumbnails)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 272, max: 420)
            } detail: {
                ViewerDetail(model: model, document: doc)
            }
            .inspector(isPresented: $model.showInspector) {
                InspectorPlaceholder(model: model)
                    .inspectorColumnWidth(min: 280, ideal: 320, max: 440)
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
        switch reason {
        case .notALIF: return (url.lastPathComponent, l10n["This file isn’t a Leica LIF file."])
        case .other(let detail): return (url.lastPathComponent, detail)
        }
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
                .help(l10n["Back (⌘[)"])
                .accessibilityLabel(l10n["Back"])
                .disabled(!model.canGoBack)
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                .help(l10n["Forward (⌘])"])
                .accessibilityLabel(l10n["Forward"])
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
            } else {
                ProjectionPickerDisabled()
            }
            Button { model.showMetadata() } label: { Image(systemName: "info.circle") }
                .help(l10n["Metadata (⌘I)"])
                .accessibilityLabel(l10n["Metadata"])
                .disabled(model.document == nil)
            Button { model.showExportSheet = true } label: {
                Label(model.isMultiSelect ? l10n.format("Export %lld Series…", model.selection.count) : l10n["Export"],
                      systemImage: "square.and.arrow.down")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .help(model.isMultiSelect ? l10n["Batch export arrives in a later update."] : l10n["Export… (⇧⌘E)"])
            // Batch export is Task 17.
            .disabled(model.document == nil || model.isMultiSelect)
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
        .help(l10n["Slice or maximum-intensity projection (M)"])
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

    var body: some View {
        ViewportView(model: model, probe: model.probe, pixelSizeMicrons: document.seriesInfo.pixelSizeMicrons.x)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if document.seriesInfo.depth > 1, !model.isMultiSelect {
                    ZBar(document: document) { model.setZ($0) }
                }
            }
    }
}

/// The black canvas with its overlays.
struct ViewportView: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var probe: PixelProbe
    let pixelSizeMicrons: Double
    @AppStorage("showScaleBar") private var showScaleBar = true
    @Environment(\.l10n) private var l10n

    var body: some View {
        ImageCanvas(image: model.image, viewport: model.viewport, accessibilityLabel: l10n["Image"],
                    onFocusChange: { model.canvasFocusChanged($0) },
                    onPointer: { model.pointerMoved(toImagePixel: $0) },
                    onKey: { handle($0) })
            .overlay(alignment: .topTrailing) {
                ZoomCapsule(viewport: model.viewport).padding(12)
            }
            .overlay(alignment: .bottomTrailing) {
                if showScaleBar, model.image != nil {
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
                    if model.isRenderingSlowly {
                        StatusPill(text: l10n["Rendering…"],
                                   detail: l10n["You can work while the rest loads"])
                    } else if let error = model.renderError {
                        StatusPill(text: l10n["Couldn’t render this view"], detail: error, showsProgress: false)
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
        }
    }
}

/// Hides the window's own title text (the toolbar shows `ToolbarTitle` centred instead) while keeping the
/// title for the Window menu, Mission Control and tabs.
private struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ConfiguratorView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ConfiguratorView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titleVisibility = .hidden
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
