import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LIFKit
import LIFRender
import OdakCore

/// "Export N Series" (BatchExport board): the series to include (this file and any other .lif files or folders
/// added), the display settings source, the export options, file names and destination. Starting runs a
/// background job (the toolbar's progress control follows it) and closes the sheet.
public struct BatchExportSheet: View {
    @ObservedObject var window: WindowModel
    @StateObject private var model: BatchExportModel
    @State private var starting = false
    @State private var failure: UserFacingError?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.l10n) private var l10n

    @MainActor
    public init(window: WindowModel, document: OpenDocument, zMode: BatchZMode? = nil) {
        self.window = window
        _model = StateObject(wrappedValue: BatchExportModel(document: document, selection: window.selection,
                                                            store: window.exporter.store, zMode: zMode))
    }

    @MainActor
    init(window: WindowModel, model: BatchExportModel) {
        self.window = window
        _model = StateObject(wrappedValue: model)
    }

    private let labelWidth: CGFloat = 92

    public var body: some View {
        let count = model.selectedRows.count
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.format("Export %lld Series", count)).font(.system(size: 15, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(EdgeInsets(top: 20, leading: 24, bottom: 0, trailing: 24))

            HStack(alignment: .top, spacing: 24) {
                seriesColumn.frame(width: 330)
                options.frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(EdgeInsets(top: 16, leading: 24, bottom: 0, trailing: 24))
            .frame(maxHeight: .infinity, alignment: .top)

            Divider().padding(EdgeInsets(top: 14, leading: 24, bottom: 0, trailing: 24))
            saveSection.padding(EdgeInsets(top: 14, leading: 24, bottom: 0, trailing: 24))

            if let message = failure?.message(l10n) ?? model.blocker?.message(l10n) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(failure != nil ? Color.red : Color.secondary)
                    .padding(EdgeInsets(top: 10, leading: 24, bottom: 0, trailing: 24))
            }

            Divider().padding(.top, 16)
            HStack(spacing: 10) {
                Text(model.fileCount == 1 ? l10n["1 file"] : l10n.format("%lld files", model.fileCount))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button(l10n["Cancel"]) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(l10n.format("Export %lld Series", count)) { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canStart || starting)
            }
            .padding(EdgeInsets(top: 14, leading: 24, bottom: 18, trailing: 24))
        }
        .font(.system(size: 13))
        .frame(width: 820, height: 760)
        .onChange(of: model.batch.preferences.kind) { _, kind in
            // Raw data is exported per slice.
            if kind == .raw, model.batch.zMode == .maxProjection { model.batch.zMode = .currentSlice }
        }
    }

    private var subtitle: String {
        let files = model.sources.filter { source in source.rows.contains { model.included.contains($0.id) } }
        let from = files.count > 1 ? l10n.format("%lld files", files.count)
            : (files.first ?? model.sources[0]).url.lastPathComponent
        return l10n.format("From %@ · each file is rendered exactly as set below", from)
    }

    private func start() {
        let spec = model.spec(sessionSettings: window.viewer.sessionSettings())
        let batch = model.batch
        starting = true
        failure = nil
        Task {
            let failed = await window.startBatch(spec, batch: batch)
            starting = false
            if let failed { failure = failed } else { dismiss() }
        }
    }

    // MARK: Series

    private var seriesColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { model.allSelected }, set: { model.setAll($0) })) {
                    Text(l10n["Series"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel(l10n["Select all series"])
                Spacer()
                Text(l10n.format("%lld of %lld", model.selectedRows.count, model.readableRows.count))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            List {
                ForEach(model.sources) { source in
                    Section {
                        ForEach(source.rows) { row in seriesRow(row, isCurrent: source.url == model.document.file.url) }
                    } header: {
                        Label(source.url.lastPathComponent, systemImage: "folder")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
            HStack(spacing: 8) {
                Button {
                    Task {
                        guard let urls = await LIFChooser.choose(l10n: l10n) else { return }
                        await model.addFiles(urls)
                    }
                } label: {
                    Label(l10n["Also Export from Other .lif Files…"], systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(model.isAdding)
                if model.isAdding { ProgressView().controlSize(.small) }
            }
            Text(l10n["Add .lif files or whole folders. Their series appear here, grouped by file, and you pick which to include."])
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !model.unreadableFiles.isEmpty {
                Text(l10n.format("Couldn’t read %@.", model.unreadableFiles.joined(separator: ", ")))
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    private func seriesRow(_ row: BatchSeriesRow, isCurrent: Bool) -> some View {
        Toggle(isOn: Binding(get: { model.included.contains(row.id) }, set: { _ in model.toggle(row) })) {
            HStack(spacing: 9) {
                BatchRowThumbnail(thumbnails: isCurrent ? window.thumbnails : nil, index: row.index,
                                  readable: row.readable,
                                  settings: isCurrent ? model.document.channelSettings[row.index] : nil)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(row.readable ? row.dims(l10n) : l10n["Can’t read this series"])
                        .font(.system(size: 11))
                        .foregroundStyle(row.readable ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                        .lineLimit(1)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!row.readable)
    }

    // MARK: Options

    private var options: some View {
        let prefs = model.batch.preferences
        let rendered = prefs.kind == .rendered
        let channelCount = model.document.currentSettings.count
        return VStack(alignment: .leading, spacing: 10) {
            Text(l10n["Display settings"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Picker(l10n["Display settings"], selection: $model.batch.applyCurrent) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(l10n["Each series’ own saved settings"])
                    Text(l10n["Colours, contrast and gamma as last set for that series."])
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .tag(false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(l10n.format("Apply settings of %@ to all", model.document.seriesInfo.name))
                        .lineLimit(1).truncationMode(.middle)
                    Text(l10n.format("Matched by channel number (Ch1–Ch%lld). The series themselves are not changed.",
                                     channelCount))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(!rendered)
            .padding(.bottom, 4)

            row(l10n["What"]) {
                Picker(l10n["What"], selection: $model.batch.preferences.kind) {
                    Text(l10n["Rendered image"]).tag(ExportPreferences.Kind.rendered)
                    Text(l10n["Raw TIFF"]).tag(ExportPreferences.Kind.raw)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            row(l10n["Z-stacks"]) {
                Picker(l10n["Z-stacks"], selection: $model.batch.zMode) {
                    Text(l10n["Max projection"]).tag(BatchZMode.maxProjection)
                    Text(l10n["Current slice"]).tag(BatchZMode.currentSlice)
                    Text(l10n["Every slice"]).tag(BatchZMode.everySlice)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(model.stackCount == 0)
            }
            Text(model.stackCount == 1 ? l10n["Applies to 1 Z-stack"]
                                       : l10n.format("Applies to the %lld Z-stacks", model.stackCount))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.leading, labelWidth + 10).padding(.top, -5)
            row(l10n["Format"]) {
                Picker(l10n["Format"], selection: $model.batch.preferences.format) {
                    Text(verbatim: "JPEG").tag(ExportPreferences.Format.jpeg)
                    Text(verbatim: "PNG").tag(ExportPreferences.Format.png)
                    Text(verbatim: "TIFF").tag(ExportPreferences.Format.tiff)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!rendered)
            }
            row(l10n["Quality"]) {
                Slider(value: $model.batch.preferences.quality, in: 0.5...1, step: 0.01)
                    .disabled(!rendered || prefs.format != .jpeg)
                    .accessibilityLabel(l10n["Quality"])
                Text(verbatim: String(Int((prefs.quality * 100).rounded())))
                    .font(.system(size: 11).monospacedDigit()).frame(width: 28, alignment: .trailing)
            }
            row(l10n["Size"]) {
                Picker(l10n["Size"], selection: $model.batch.preferences.scale) {
                    Text(verbatim: "1×").tag(1)
                    Text(verbatim: "2×").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!rendered)
            }
            row(l10n["Channels"]) {
                Picker(l10n["Channels"], selection: $model.batch.preferences.separateChannels) {
                    Text(l10n["Composite"]).tag(false)
                    Text(l10n["Each separately"]).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            VStack(alignment: .leading, spacing: 7) {
                Toggle(l10n["Scale bar"], isOn: $model.batch.preferences.scaleBar).disabled(!rendered)
                Toggle(l10n["Tint separate channels with LUT"], isOn: $model.batch.preferences.tintSeparate)
                    .disabled(!rendered || !prefs.separateChannels)
                Toggle(isOn: $model.batch.preferences.embedMetadata) {
                    Text(l10n["Embed metadata"]) + Text(verbatim: " ") +
                        Text(l10n["objective, pixel size, channel names"]).foregroundColor(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .padding(.leading, labelWidth + 10)
        }
    }

    // MARK: Save

    private var saveSection: some View {
        let prefs = model.batch.preferences
        let names = model.previewNames()
        let more = model.selectedRows.count - names.count
        return VStack(alignment: .leading, spacing: 9) {
            row(l10n["File names"]) {
                TextField(l10n["File names"], text: $model.batch.preferences.template.pattern)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12).monospaced())
                    .labelsHidden()
                    .frame(width: 240)
                Text(verbatim: "." + prefs.fileExtension).font(.system(size: 12).monospaced()).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                ForEach(NamingTemplate.tokens, id: \.self) { token in
                    Button { model.batch.preferences.template.pattern += token } label: {
                        Text(verbatim: token).font(.system(size: 11).monospaced())
                    }
                    .controlSize(.small)
                    .help(l10n.format("Insert %@", token))
                }
            }
            HStack(spacing: 6) {
                Text(l10n["Preview"]).foregroundStyle(.secondary)
                Text(verbatim: names.joined(separator: " · ")).font(.system(size: 11).monospaced())
                    .lineLimit(1).truncationMode(.tail)
                if more > 0 { Text(l10n.format("+ %lld more", more)).foregroundStyle(.secondary) }
            }
            .font(.system(size: 11))
            .padding(.leading, labelWidth + 10)
            .accessibilityElement(children: .combine)
            Text(l10n["{mode} becomes MIP, z03 or nothing for single planes."])
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.leading, labelWidth + 10).padding(.top, -5)
            row(l10n["Destination"]) {
                DestinationPicker(selection: $model.batch.destination, lifURL: model.document.file.url,
                                  store: model.store)
                    .fixedSize()
                Spacer(minLength: 12)
                Text(l10n["If file exists"]).foregroundStyle(.secondary)
                Picker(l10n["If file exists"], selection: $model.batch.preferences.conflict) {
                    Text(l10n["Add number"]).tag(ConflictPolicy.addNumber)
                    Text(l10n["Replace"]).tag(ConflictPolicy.replace)
                    Text(l10n["Skip"]).tag(ConflictPolicy.skip)
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: labelWidth, alignment: .leading)
            content()
        }
    }
}

/// A row's 26 pt thumbnail: the sidebar's for series of the open file, a placeholder for other files.
private struct BatchRowThumbnail: View {
    let thumbnails: ThumbnailStore?
    let index: Int
    let readable: Bool
    let settings: [ChannelSettings]?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Group {
            if !readable {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    .frame(width: 26, height: 26).background(.quaternary, in: shape)
            } else if let thumbnails {
                ObservedThumbnail(thumbnails: thumbnails, index: index, side: 26, settings: settings)
            } else {
                shape.fill(.quaternary).frame(width: 26, height: 26)
            }
        }
        .clipShape(shape)
    }
}

/// A thumbnail from the window's store (drawn lazily, like the sidebar's).
struct ObservedThumbnail: View {
    @ObservedObject var thumbnails: ThumbnailStore
    let index: Int
    let side: CGFloat
    var settings: [ChannelSettings]? = nil

    var body: some View {
        Group {
            if let image = thumbnails.images[index] {
                Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
                    .background(Color.black)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: side, height: side)
        .task(id: index) { await thumbnails.load(index, settings: settings) }
    }
}

/// An `NSOpenPanel` for .lif files and folders.
@MainActor
enum LIFChooser {
    static func choose(l10n: L10n) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [OpenCoordinator.lifType]
        panel.prompt = l10n["Add"]
        panel.message = l10n["Choose .lif files or folders to export from"]
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        return response == .OK ? panel.urls : nil
    }
}
