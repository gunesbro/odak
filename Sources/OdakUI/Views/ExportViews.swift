import SwiftUI
import AppKit
import Combine
import LIFKit
import LIFRender
import OdakCore

// MARK: - Destination pop-up

/// The default folder, Same folder as the .lif, up to three recent folders, Choose… (an `NSOpenPanel` for a
/// folder). Used by the export sheet and the inspector's Export tab. Choosing never changes the default folder
/// or the recents: the recents change after an export, the default only in Settings ▸ Export.
struct DestinationPicker: View {
    @Binding var selection: ExportDestination
    let lifURL: URL?
    let store: ExportSettingsStore
    @Environment(\.l10n) private var l10n

    var body: some View {
        Menu {
            let items = store.menuItems(selection: selection)
            ForEach(items.filter { !$0.isRecent }) { item in toggle(item) }
            if items.contains(where: \.isRecent) {
                Divider()
                Section(l10n["Recent folders"]) {
                    ForEach(items.filter(\.isRecent)) { item in toggle(item) }
                }
            }
            Divider()
            Button(l10n["Choose…"]) {
                let start = store.folderURL(selection, lifURL: lifURL)
                Task { @MainActor in
                    guard let url = await FolderChooser.choose(startingAt: start, l10n: l10n) else { return }
                    selection = DestinationMenuModel.canonical(.folder(url.path), defaultFolder: store.defaultFolder.path)
                }
            }
        } label: {
            Label(DestinationPicker.name(selection, store: store, l10n: l10n), systemImage: "folder")
        }
        .help(store.folderURL(selection, lifURL: lifURL).path)
        .accessibilityLabel(l10n["Destination"])
        .accessibilityValue(DestinationPicker.name(selection, store: store, l10n: l10n))
    }

    private func toggle(_ item: DestinationMenuModel.Item) -> some View {
        Toggle(isOn: Binding(get: { item.isChecked }, set: { if $0 { selection = item.destination } })) {
            Label(DestinationPicker.itemTitle(item.destination, store: store, l10n: l10n), systemImage: "folder")
        }
    }

    /// The pop-up's title: the folder's own name, without touching the file system (a recent folder may be on
    /// a slow or unmounted volume).
    static func name(_ destination: ExportDestination, store: ExportSettingsStore, l10n: L10n) -> String {
        switch destination {
        case .defaultFolder: return store.defaultFolder.lastPathComponent
        case .sameFolder: return l10n["Same folder as the .lif"]
        case .folder(let path): return URL(fileURLWithPath: path).lastPathComponent
        }
    }

    /// A menu entry's title: the default folder says so ("Odak Exports (default)").
    static func itemTitle(_ destination: ExportDestination, store: ExportSettingsStore, l10n: L10n) -> String {
        let title = name(destination, store: store, l10n: l10n)
        return destination == .defaultFolder ? l10n.format("%@ (default)", title) : title
    }
}

/// An `NSOpenPanel` for one folder, as a sheet on the key window when there is one.
@MainActor
enum FolderChooser {
    /// The chosen folder, or nil when cancelled.
    static func choose(startingAt directory: URL, l10n: L10n) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = l10n["Choose"]
        panel.message = l10n["Choose a folder for exports"]
        panel.directoryURL = directory
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        return response == .OK ? panel.url : nil
    }
}

#if DEBUG
/// The destination menu's entries drawn as a list (snapshots: an open `NSMenu` cannot be captured). Debug builds
/// only (the tests); the app never shows it.
struct DestinationMenuPreview: View {
    let store: ExportSettingsStore
    let selection: ExportDestination
    @Environment(\.l10n) private var l10n

    var body: some View {
        let items = store.menuItems(selection: selection)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(items.filter { !$0.isRecent }) { row($0) }
            Divider().padding(.vertical, 3)
            Text(l10n["Recent folders"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 26)
            ForEach(items.filter(\.isRecent)) { row($0) }
            Divider().padding(.vertical, 3)
            Text(l10n["Choose…"]).padding(.leading, 26).frame(height: 22)
        }
        .font(.system(size: 13))
        .padding(6)
        .frame(width: 280, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }

    private func row(_ item: DestinationMenuModel.Item) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: item.isChecked ? "✓" : "").frame(width: 14)
            Image(systemName: "folder").foregroundStyle(Color.accentColor).frame(width: 16)
            Text(verbatim: DestinationPicker.itemTitle(item.destination, store: store, l10n: l10n))
        }
        .frame(height: 22)
    }
}
#endif

// MARK: - Export tab (inspector)

/// Quick presets (the export defaults plus each preset's own choices) that export at once to the Destination
/// below them, plus More Options… (InspectorExport board).
struct ExportTab: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    @ObservedObject var exporter: ExportController
    @State private var destination: ExportDestination = .defaultFolder
    /// Settings ▸ Export as last seen; refreshed when `export.defaults` or `export.defaultFolder` change, so the
    /// subtitles, the blockers and the Default folder badge follow Settings while the tab is open.
    @State private var defaults: ExportPreferences?
    @State private var defaultFolderPath: String?
    @Environment(\.l10n) private var l10n

    /// The preset's choices on top of the export defaults *as stored now*: the buttons call this when clicked,
    /// so a change in Settings ▸ Export is never missed.
    nonisolated static func presetPreferences(_ preset: ExportPreset, store: ExportSettingsStore) -> ExportPreferences {
        preset.apply(to: store.defaultPreferences)
    }

    var body: some View {
        let base = defaults ?? exporter.store.defaultPreferences
        // Both @State values are read here, so a change in Settings re-renders the tab.
        let defaultPath = defaults == nil ? exporter.store.defaultFolder.path
            : (defaultFolderPath ?? exporter.store.fallbackFolder.path)
        let series = document.seriesInfo
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n["Quick export"].uppercased(with: l10n.locale))
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 2)
                .accessibilityAddTraits(.isHeader)
            ForEach(ExportPreset.allCases, id: \.self) { preset in
                let prefs = preset.apply(to: base)
                let blocker = ExportController.blocker(document, prefs, l10n: l10n)
                Button {
                    // Read at click time; the export refuses a blocked choice itself (and says why).
                    let current = Self.presetPreferences(preset, store: exporter.store)
                    Task { await model.export(preferences: current, destination: destination, l10n: l10n) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: icon(preset))
                            .font(.system(size: 16))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 36, height: 36)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.08)))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title(preset)).font(.system(size: 13, weight: .semibold))
                            Text(blocker ?? subtitle(preset, prefs: prefs, series: series))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.05)))
                .disabled(exporter.isExporting || model.isMultiSelect || blocker != nil)
                .help(title(preset))
                .accessibilityLabel(title(preset))
            }
            Divider().padding(.vertical, 4)
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n["Destination"].uppercased(with: l10n.locale))
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 2)
                HStack(spacing: 6) {
                    DestinationPicker(selection: $destination, lifURL: document.file.url, store: exporter.store)
                        .frame(maxWidth: .infinity)
                    if DestinationMenuModel.canonical(destination, defaultFolder: defaultPath) == .defaultFolder {
                        Text(l10n["Default folder"]).font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(1).fixedSize()
                    }
                }
            }
            if let failure = exporter.failure {
                Text(failure.message(l10n)).font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if exporter.isExporting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(l10n["Exporting…"]).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Button { model.showExportSheet = true } label: {
                HStack(spacing: 6) {
                    Text(l10n["More Options…"])
                    Text(verbatim: "⇧⌘E").font(.system(size: 10).monospaced()).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding(.top, 6)
            .help(l10n["Export… (⇧⌘E)"])
            Text(l10n["Exports use the current view: series, slice or max projection, visible channels."])
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.horizontal, 2)
            Spacer()
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
        .onAppear {
            // The pop-up starts at the last destination used; picking another one is not remembered until an
            // export to it succeeds (ExportController.remember).
            destination = exporter.store.lastDestination
            refreshDefaults()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)) { _ in refreshDefaults() }
    }

    /// Re-reads the two Settings ▸ Export values the tab shows; assigns only on change (no extra renders).
    private func refreshDefaults() {
        let store = exporter.store
        let stored = store.defaultPreferences
        if defaults != stored { defaults = stored }
        let folder = store.defaultFolderPath
        if defaultFolderPath != folder { defaultFolderPath = folder }
    }

    private func icon(_ preset: ExportPreset) -> String {
        switch preset {
        case .jpeg1x: return "photo"
        case .png2x: return "chart.xyaxis.line"
        case .rawTIFF: return "square.on.square"
        }
    }

    private func title(_ preset: ExportPreset) -> String {
        switch preset {
        case .jpeg1x: return l10n["JPEG · 1× · scale bar"]
        case .png2x: return l10n["PNG · 2× · scale bar"]
        case .rawTIFF: return l10n["Raw TIFF · visible channels"]
        }
    }

    private func subtitle(_ preset: ExportPreset, prefs: ExportPreferences, series: LIFSeries) -> String {
        let width = series.width * prefs.scale
        switch preset {
        case .jpeg1x:
            return l10n.format("Exports now, quality %lld, %lld px", Int((prefs.quality * 100).rounded()), width)
        case .png2x:
            return l10n.format("Lossless, %lld px, exports now", width)
        case .rawTIFF:
            // Raw pages are 8-bit or 16-bit (12-bit data is stored in 16-bit samples).
            let bits = (series.channels.map(\.bytesPerSample).max() ?? 1) * 8
            return l10n.format("%lld-bit data for Fiji / QuPath", bits)
        }
    }
}

// MARK: - Export sheet

/// File ▸ Export… (⇧⌘E): what to export, how to name it and where to put it. Exports off the main actor with
/// progress in the button; errors show as sentences; success dismisses and shows a toast.
public struct ExportSheet: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    @ObservedObject var exporter: ExportController
    @State private var prefs = ExportPreferences()
    @State private var destination: ExportDestination = .defaultFolder
    @State private var loaded = false
    /// The panel's "Grayscale single channels": starts as the split view shows it.
    @State private var panelGrayscale = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.l10n) private var l10n
    /// Snapshot tests pass a stub image; the window passes nothing and the canvas image is used.
    let previewImage: CGImage?

    public init(model: WindowModel, document: OpenDocument, exporter: ExportController, previewImage: CGImage? = nil) {
        self.model = model
        self.document = document
        self.exporter = exporter
        self.previewImage = previewImage
    }

    private let labelWidth: CGFloat = 92

    public var body: some View {
        let series = document.seriesInfo
        let blocker = ExportController.blocker(document, prefs, l10n: l10n)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.format("Export “%@”", series.name)).font(.system(size: 15, weight: .semibold))
                Text(subtitle(series)).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(EdgeInsets(top: 20, leading: 24, bottom: 0, trailing: 24))

            HStack(alignment: .top, spacing: 20) {
                preview
                options(series)
            }
            .padding(EdgeInsets(top: 18, leading: 24, bottom: 0, trailing: 24))

            Divider().padding(EdgeInsets(top: 16, leading: 24, bottom: 0, trailing: 24))
            saveSection(series)
                .padding(EdgeInsets(top: 14, leading: 24, bottom: 0, trailing: 24))

            if let message = exporter.failure?.message(l10n) ?? blocker {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(exporter.failure != nil ? Color.red : Color.secondary)
                    .padding(EdgeInsets(top: 10, leading: 24, bottom: 0, trailing: 24))
            }

            HStack(spacing: 10) {
                Text(l10n["⌘E exports again with these settings"]).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button(l10n["Cancel"]) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    Task {
                        if await model.export(preferences: prefs, destination: destination, l10n: l10n,
                                              panelGrayscale: panelGrayscale) { dismiss() }
                    }
                } label: {
                    if exporter.isExporting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(l10n["Exporting…"])
                        }
                    } else {
                        Text(l10n["Export"])
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(exporter.isExporting || blocker != nil)
            }
            .padding(EdgeInsets(top: 16, leading: 24, bottom: 20, trailing: 24))
        }
        .frame(width: 620)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            // The defaults (Settings ▸ Export), except when ⌘E found its last used choices blocked (raw data of
            // a projection, no visible channel): those then stay as they were, so the sheet shows why.
            let lastUsed = model.exportSheetStartsFromLastUsed ? exporter.store.lastPreferences : nil
            model.exportSheetStartsFromLastUsed = false
            prefs = lastUsed ?? exporter.store.defaultPreferences
            // Opened from the split view: the panel is what the user sees, so it is offered first.
            if lastUsed == nil, document.viewMode == .split, prefs.kind == .rendered { prefs.layout = .panel }
            panelGrayscale = document.splitGrayscale
            destination = exporter.store.lastDestination
            exporter.failure = nil
        }
    }

    private func subtitle(_ series: LIFSeries) -> String {
        var parts = [l10n["Full image at native resolution"], ViewerFormat.size(series)]
        if series.pixelSizeMicrons.x.isFinite, series.pixelSizeMicrons.x > 0 {
            parts.append(ViewerFormat.microns(series.pixelSizeMicrons.x, digits: 3, locale: l10n.locale) + "/px")
        }
        if document.projection == .max {
            parts.append(l10n.format("Max projection of %lld slices", series.depth))
        } else if series.depth > 1 {
            parts.append(l10n.format("Slice %lld of %lld", document.z + 1, series.depth))
        }
        return parts.joined(separator: " · ")
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.black
                if prefs.exportsPanel, previewImage == nil, !model.canvas.tiles.isEmpty {
                    PanelPreview(tiles: model.canvas.tiles, document: document, labels: prefs.panelLabels)
                } else if let image = previewImage ?? model.canvas.image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium).scaledToFit()
                }
            }
            .frame(width: 240, height: 240)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
            Text(l10n["Preview of the current view"]).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(width: 240)
    }

    private func options(_ series: LIFSeries) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ExportOptionRows(prefs: $prefs, sizeLabels: sizeLabels(series), labelWidth: labelWidth,
                             panelGrayscale: $panelGrayscale)
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "1× · 1024 px", or the panel's width for "Panel (as shown)".
    private func sizeLabels(_ series: LIFSeries) -> [String] {
        [1, 2].map { scale in
            var width = series.width * scale
            if prefs.exportsPanel {
                width = Int(PanelComposer.size(count: max(panelTiles.count, 1),
                                               tile: CGSize(width: series.width * scale, height: series.height * scale),
                                               gutter: PanelComposer.gutter(scale: scale)).width)
            }
            return "\(scale)× · \(width) px"
        }
    }

    /// The panel's tiles for the current view.
    private var panelTiles: [SplitTile] {
        let settings = document.currentSettings
        return SplitGrid.tiles(visible: settings.indices.filter { settings[$0].visible }, merge: document.splitShowsMerge)
    }

    private func saveSection(_ series: LIFSeries) -> some View {
        let names = previewNames(series)
        return ExportNamingRows(prefs: $prefs, destination: $destination, fileNameLabel: l10n["File name"],
                                lifURL: document.file.url, store: exporter.store, labelWidth: labelWidth) {
            HStack(spacing: 6) {
                Text(l10n["Saves as"]).foregroundStyle(.secondary)
                Text(verbatim: names.first.map { $0 + "." + prefs.fileExtension } ?? "")
                    .font(.system(size: 12).monospaced())
                    .lineLimit(1).truncationMode(.middle)
                if names.count > 1 {
                    Text(l10n.format("+ %lld more", names.count - 1)).foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: 13))
    }

    private func previewNames(_ series: LIFSeries) -> [String] {
        let visible = document.currentSettings.indices.filter { document.currentSettings[$0].visible }
        return ExportPlacement.names(template: prefs.template, series: series.name,
                                     channels: visible.map { ViewerFormat.fileChannelName($0) },
                                     separate: prefs.separateChannels, panel: prefs.exportsPanel,
                                     mode: NamingTemplate.mode(maxProjection: document.projection == .max,
                                                               z: document.z, depth: series.depth),
                                     date: Date(), fileExtension: prefs.fileExtension)
    }
}

/// The export sheet's preview of "Panel (as shown)": the split view's tiles on the white grid of the exported
/// panel, with labels. Only the tiles the canvas has rendered (the split view); otherwise the sheet shows the image.
struct PanelPreview: View {
    let tiles: [TileImage]
    let document: OpenDocument
    let labels: Bool
    @Environment(\.l10n) private var l10n

    var body: some View {
        GeometryReader { geometry in
            let first = tiles[0].image
            let aspect = first.height > 0 ? CGFloat(first.width) / CGFloat(first.height) : 1
            let frames = SplitGrid.frames(count: tiles.count, in: geometry.size, gutter: 2, aspect: aspect)
            let grid = frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
            ZStack(alignment: .topLeading) {
                Color.black
                Rectangle().fill(Color.white).frame(width: grid.width, height: grid.height)
                    .offset(x: grid.minX, y: grid.minY)
                ForEach(Array(zip(tiles, frames).enumerated()), id: \.offset) { _, pair in
                    Image(decorative: pair.0.image, scale: 1).resizable().interpolation(.medium)
                        .frame(width: pair.1.width, height: pair.1.height)
                        .overlay(alignment: .topLeading) {
                            if labels {
                                Text(name(pair.0.tile)).font(.system(size: 7, weight: .semibold))
                                    .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.7)))
                                    .padding(4)
                            }
                        }
                        .offset(x: pair.1.minX, y: pair.1.minY)
                }
            }
        }
    }

    private func name(_ tile: SplitTile) -> String {
        tile.channel.map { ViewerFormat.channelName($0, l10n: l10n) } ?? l10n["Merge"]
    }
}

// MARK: - Shared by the export sheet and the batch sheet

/// A label column and its controls.
struct ExportLabeledRow<Content: View>: View {
    let label: String
    let labelWidth: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 10) {
            Text(label).frame(width: labelWidth, alignment: .leading)
            content
        }
    }
}

/// What (rendered or raw), format, quality, size, channels, scale bar, tint and metadata.
struct ExportOptionRows: View {
    @Binding var prefs: ExportPreferences
    /// The Size choices' titles (1×, 2×).
    let sizeLabels: [String]
    let labelWidth: CGFloat
    /// The panel's "Grayscale single channels" (the export sheet; nil: the batch sheet, where it follows the view).
    var panelGrayscale: Binding<Bool>? = nil
    @Environment(\.l10n) private var l10n

    var body: some View {
        let rendered = prefs.kind == .rendered
        Text(l10n["WHAT"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
        Picker(l10n["What"], selection: $prefs.kind) {
            Text(l10n["Rendered image — what you see"]).tag(ExportPreferences.Kind.rendered)
            Text(l10n["Raw data (TIFF) — for Fiji / QuPath"]).tag(ExportPreferences.Kind.raw)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        ExportLabeledRow(label: l10n["Format"], labelWidth: labelWidth) {
            Picker(l10n["Format"], selection: $prefs.format) {
                Text(verbatim: "JPEG").tag(ExportPreferences.Format.jpeg)
                Text(verbatim: "PNG").tag(ExportPreferences.Format.png)
                Text(verbatim: "TIFF").tag(ExportPreferences.Format.tiff)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .disabled(!rendered)
        }
        ExportLabeledRow(label: l10n["Quality"], labelWidth: labelWidth) {
            Slider(value: $prefs.quality, in: 0.5...1, step: 0.01)
                .disabled(!rendered || prefs.format != .jpeg)
                .accessibilityLabel(l10n["Quality"])
            Text(verbatim: String(Int((prefs.quality * 100).rounded())))
                .font(.system(size: 11).monospacedDigit()).frame(width: 28, alignment: .trailing)
        }
        ExportLabeledRow(label: l10n["Size"], labelWidth: labelWidth) {
            Picker(l10n["Size"], selection: $prefs.scale) {
                Text(verbatim: sizeLabels[0]).tag(1)
                Text(verbatim: sizeLabels[1]).tag(2)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .disabled(!rendered)
        }
        // Three choices as radio rows, the panel's own options under them (SplitViewExport board).
        HStack(alignment: .top, spacing: 10) {
            Text(l10n["Channels"]).frame(width: labelWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                Picker(l10n["Channels"], selection: $prefs.layout) {
                    Text(l10n["Composite"]).tag(ExportLayout.composite)
                    Text(l10n["Each separately"]).tag(ExportLayout.separate)
                    Text(l10n["Panel (as shown)"]).tag(ExportLayout.panel).disabled(!rendered)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                // Raw data has no panel: the choice falls back to Composite and says why.
                .onChange(of: prefs.kind, initial: true) { _, _ in
                    if !rendered, prefs.layout == .panel { prefs.layout = .composite }
                }
                .onChange(of: prefs.layout) { _, layout in
                    if !rendered, layout == .panel { prefs.layout = .composite }
                }
                if !rendered {
                    Text(l10n["Raw data has no panel: it keeps each channel’s own plane."])
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 7) {
                    Toggle(l10n["Tile labels"], isOn: $prefs.panelLabels)
                    if let panelGrayscale {
                        Toggle(isOn: panelGrayscale) {
                            Text(l10n["Grayscale single channels"]) + Text(verbatim: " ") +
                                Text(l10n["merge stays in colour; follows the view"]).foregroundColor(.secondary)
                        }
                    }
                }
                .font(.system(size: 12))
                .toggleStyle(.checkbox)
                .padding(.leading, 20)
                .disabled(!rendered || prefs.layout != .panel)
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            Toggle(l10n["Scale bar"], isOn: $prefs.scaleBar).disabled(!rendered)
            Toggle(l10n["Tint separate channels with LUT"], isOn: $prefs.tintSeparate)
                .disabled(!rendered || !prefs.separateChannels)
            Toggle(isOn: $prefs.embedMetadata) {
                Text(l10n["Embed metadata"]) + Text(verbatim: " ") +
                    Text(l10n["objective, pixel size, channel names"]).foregroundColor(.secondary)
            }
            .help(l10n["Writes the series name, objective, pixel size and channel names into the file. The pixel calibration is always kept."])
        }
        .toggleStyle(.checkbox)
        .padding(.leading, labelWidth + 10)
    }
}

/// The file-name template with its tokens, a preview line, the Destination pop-up and "If file exists".
struct ExportNamingRows<Preview: View>: View {
    @Binding var prefs: ExportPreferences
    @Binding var destination: ExportDestination
    let fileNameLabel: String
    let lifURL: URL?
    let store: ExportSettingsStore
    let labelWidth: CGFloat
    @ViewBuilder let preview: Preview
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ExportLabeledRow(label: fileNameLabel, labelWidth: labelWidth) {
                TextField(fileNameLabel, text: $prefs.template.pattern)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12).monospaced())
                    .labelsHidden()
                Text(verbatim: "." + prefs.fileExtension).font(.system(size: 12).monospaced())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 5) {
                Text(l10n["Insert"]).font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach(NamingTemplate.tokens, id: \.self) { token in
                    Button { prefs.template.pattern += token } label: {
                        Text(verbatim: token).font(.system(size: 11).monospaced())
                    }
                    .controlSize(.small)
                    .help(l10n.format("Insert %@", token))
                }
            }
            .padding(.leading, labelWidth + 10)
            preview
                .font(.system(size: 11))
                .padding(.leading, labelWidth + 10)
                .accessibilityElement(children: .combine)
            ExportLabeledRow(label: l10n["Destination"], labelWidth: labelWidth) {
                DestinationPicker(selection: $destination, lifURL: lifURL, store: store)
                    .fixedSize()
                Spacer(minLength: 12)
                Text(l10n["If file exists"]).foregroundStyle(.secondary)
                Picker(l10n["If file exists"], selection: $prefs.conflict) {
                    Text(l10n["Add number"]).tag(ConflictPolicy.addNumber)
                    Text(l10n["Replace"]).tag(ConflictPolicy.replace)
                    Text(l10n["Skip"]).tag(ConflictPolicy.skip)
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}
