import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore

// MARK: - Destination pop-up

/// Desktop, Same folder as the .lif, up to three recent folders, Choose… (an `NSOpenPanel` for a folder).
/// Used by the export sheet, the inspector's Export tab and Settings ▸ General ▸ Default export folder.
struct DestinationPicker: View {
    @Binding var selection: ExportDestination
    /// The open file (nil in Settings: "Same folder as the .lif" then has no path to show).
    let lifURL: URL?
    let store: ExportSettingsStore
    @State private var menu = DestinationMenuModel()
    @Environment(\.l10n) private var l10n

    var body: some View {
        Menu {
            let items = menu.items(selection: selection)
            ForEach(items.filter { !$0.isRecent }) { item in toggle(item) }
            if items.contains(where: \.isRecent) {
                Divider()
                Section(l10n["Recent folders"]) {
                    ForEach(items.filter(\.isRecent)) { item in toggle(item) }
                }
            }
            Divider()
            Button(l10n["Choose…"]) { choose() }
        } label: {
            Label(DestinationPicker.name(selection, l10n: l10n), systemImage: "folder")
        }
        .fixedSize()
        .help(selection.folderURL(lifURL: lifURL).path)
        .accessibilityLabel(l10n["Destination"])
        .accessibilityValue(DestinationPicker.name(selection, l10n: l10n))
        .onAppear { menu = store.menu }
    }

    private func toggle(_ item: DestinationMenuModel.Item) -> some View {
        Toggle(isOn: Binding(get: { item.isChecked }, set: { if $0 { selection = item.destination } })) {
            Label(DestinationPicker.name(item.destination, l10n: l10n),
                  systemImage: item.destination == .desktop ? "menubar.dock.rectangle" : "folder")
        }
    }

    static func name(_ destination: ExportDestination, l10n: L10n) -> String {
        switch destination {
        case .desktop: return l10n["Desktop"]
        case .sameFolder: return l10n["Same folder as the .lif"]
        // The folder's own name, without touching the file system (a recent folder may be on a slow or
        // unmounted volume).
        case .folder(let path): return URL(fileURLWithPath: path).lastPathComponent
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = l10n["Choose"]
        panel.message = l10n["Choose a folder for exports"]
        panel.directoryURL = selection.folderURL(lifURL: lifURL)
        let window = NSApp.keyWindow
        Task { @MainActor in
            let response: NSApplication.ModalResponse
            if let window {
                response = await panel.beginSheetModal(for: window)
            } else {
                response = await panel.begin()
            }
            guard response == .OK, let url = panel.url else { return }
            var updated = store.menu
            updated.note(url.path)
            store.menu = updated
            menu = updated
            selection = .folder(DestinationMenuModel.normalize(url.path))
        }
    }
}

/// The destination menu's entries drawn as a list (snapshots: an open `NSMenu` cannot be captured).
struct DestinationMenuPreview: View {
    let menu: DestinationMenuModel
    let selection: ExportDestination
    @Environment(\.l10n) private var l10n

    var body: some View {
        let items = menu.items(selection: selection)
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
            Image(systemName: item.destination == .desktop ? "menubar.dock.rectangle" : "folder")
                .foregroundStyle(Color.accentColor).frame(width: 16)
            Text(verbatim: DestinationPicker.name(item.destination, l10n: l10n))
        }
        .frame(height: 22)
    }
}

// MARK: - Export tab (inspector)

/// Quick presets that export at once with the remembered destination and name, plus More Options….
struct ExportTab: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    @ObservedObject var exporter: ExportController
    @State private var destination: ExportDestination = .desktop
    @Environment(\.l10n) private var l10n

    var body: some View {
        let base = exporter.store.preferences
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n["Quick export"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(ExportPreset.allCases, id: \.self) { preset in
                let prefs = preset.apply(to: base)
                let blocker = ExportController.blocker(document, prefs, l10n: l10n)
                Button {
                    Task { await model.export(preferences: prefs, destination: destination, l10n: l10n) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: icon(preset)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title(preset)).font(.system(size: 12, weight: .medium))
                            Text(blocker ?? subtitle(preset)).font(.system(size: 11)).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                .disabled(exporter.isExporting || model.isMultiSelect || blocker != nil)
                .help(title(preset))
            }
            HStack(spacing: 8) {
                Text(l10n["Destination"]).font(.system(size: 12)).foregroundStyle(.secondary)
                DestinationPicker(selection: $destination, lifURL: document.file.url, store: exporter.store)
            }
            if let failure = exporter.failure {
                Text(failure.message(l10n)).font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if exporter.isExporting {
                    ProgressView().controlSize(.small)
                    Text(l10n["Exporting…"]).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button(l10n["More Options…"]) { model.showExportSheet = true }
                    .help(l10n["Export… (⇧⌘E)"])
            }
            Spacer()
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12))
        .onAppear { destination = exporter.store.destination }
        .onChange(of: destination) { _, new in exporter.store.destination = new }
    }

    private func icon(_ preset: ExportPreset) -> String {
        switch preset {
        case .jpegComposite: return "photo"
        case .pngChannels: return "square.stack.3d.up"
        case .rawTIFF: return "tablecells"
        }
    }

    private func title(_ preset: ExportPreset) -> String {
        switch preset {
        case .jpegComposite: return l10n["JPEG with scale bar"]
        case .pngChannels: return l10n["PNG, each channel in grey"]
        case .rawTIFF: return l10n["Raw TIFF for Fiji / QuPath"]
        }
    }

    private func subtitle(_ preset: ExportPreset) -> String {
        switch preset {
        case .jpegComposite: return l10n["What you see, for slides and notes"]
        case .pngChannels: return l10n["One file per visible channel"]
        case .rawTIFF: return l10n["Native bit depth, no display settings"]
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
    @State private var destination: ExportDestination = .desktop
    @State private var loaded = false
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
                        if await model.export(preferences: prefs, destination: destination, l10n: l10n) { dismiss() }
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
            prefs = exporter.store.preferences
            destination = exporter.store.destination
            exporter.failure = nil
            // A blocked choice (raw data of a projection, no visible channel) stays as it was, so the sheet
            // shows why ⌘E could not run it.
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
                if let image = previewImage ?? model.canvas.image {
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
        let rendered = prefs.kind == .rendered
        return VStack(alignment: .leading, spacing: 12) {
            Text(l10n["WHAT"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Picker(l10n["What"], selection: $prefs.kind) {
                Text(l10n["Rendered image — what you see"]).tag(ExportPreferences.Kind.rendered)
                Text(l10n["Raw data (TIFF) — for Fiji / QuPath"]).tag(ExportPreferences.Kind.raw)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            row(l10n["Format"]) {
                Picker(l10n["Format"], selection: $prefs.format) {
                    Text(verbatim: "JPEG").tag(ExportPreferences.Format.jpeg)
                    Text(verbatim: "PNG").tag(ExportPreferences.Format.png)
                    Text(verbatim: "TIFF").tag(ExportPreferences.Format.tiff)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!rendered)
            }
            row(l10n["Quality"]) {
                Slider(value: $prefs.quality, in: 0.5...1, step: 0.01)
                    .disabled(!rendered || prefs.format != .jpeg)
                    .accessibilityLabel(l10n["Quality"])
                Text(verbatim: String(Int((prefs.quality * 100).rounded())))
                    .font(.system(size: 11).monospacedDigit()).frame(width: 28, alignment: .trailing)
            }
            row(l10n["Size"]) {
                Picker(l10n["Size"], selection: $prefs.scale) {
                    Text(verbatim: "1× · \(series.width) px").tag(1)
                    Text(verbatim: "2× · \(series.width * 2) px").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!rendered)
            }
            row(l10n["Channels"]) {
                Picker(l10n["Channels"], selection: $prefs.separateChannels) {
                    Text(l10n["Composite"]).tag(false)
                    Text(l10n["Each separately"]).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle(l10n["Scale bar"], isOn: $prefs.scaleBar).disabled(!rendered)
                Toggle(l10n["Tint separate channels with LUT"], isOn: $prefs.tintSeparate)
                    .disabled(!rendered || !prefs.separateChannels)
                Toggle(isOn: .constant(true)) {
                    Text(l10n["Embed metadata"]) + Text(verbatim: " ") +
                        Text(l10n["objective, pixel size, channel names"]).foregroundColor(.secondary)
                }
                .disabled(true)
                .help(l10n["Odak always writes the series name, objective and pixel size into exported files."])
            }
            .toggleStyle(.checkbox)
            .padding(.leading, labelWidth + 10)
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func saveSection(_ series: LIFSeries) -> some View {
        let names = previewNames(series)
        return VStack(alignment: .leading, spacing: 9) {
            row(l10n["File name"]) {
                TextField(l10n["File name"], text: $prefs.template.pattern)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12).monospaced())
                    .labelsHidden()
                Text(verbatim: "." + prefs.fileExtension).font(.system(size: 12).monospaced()).foregroundStyle(.secondary)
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
            HStack(spacing: 6) {
                Text(l10n["Saves as"]).foregroundStyle(.secondary)
                Text(verbatim: names.first.map { $0 + "." + prefs.fileExtension } ?? "")
                    .font(.system(size: 12).monospaced())
                    .lineLimit(1).truncationMode(.middle)
                if names.count > 1 {
                    Text(l10n.format("+ %lld more", names.count - 1)).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11))
            .padding(.leading, labelWidth + 10)
            .accessibilityElement(children: .combine)
            row(l10n["Destination"]) {
                DestinationPicker(selection: $destination, lifURL: document.file.url, store: exporter.store)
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
        .font(.system(size: 13))
    }

    private func previewNames(_ series: LIFSeries) -> [String] {
        let visible = document.currentSettings.indices.filter { document.currentSettings[$0].visible }
        return ExportPlacement.names(template: prefs.template, series: series.name,
                                     channels: visible.map { ViewerFormat.fileChannelName($0) },
                                     separate: prefs.separateChannels,
                                     mode: NamingTemplate.mode(maxProjection: document.projection == .max,
                                                               z: document.z, depth: series.depth),
                                     date: Date(), fileExtension: prefs.fileExtension)
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: labelWidth, alignment: .leading)
            content()
        }
    }
}
