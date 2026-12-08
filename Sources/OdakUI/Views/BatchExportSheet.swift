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
        let spec = model.spec(sessionSettings: window.viewer.sessionSettings(),
                              panel: window.panelStyle(model.document, l10n: l10n))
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
        let rendered = model.batch.preferences.kind == .rendered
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
                    // Two short lines rather than one long one, so neither language truncates.
                    Group {
                        Text(l10n.format("Matched by channel number (Ch1–Ch%lld).", channelCount))
                        Text(l10n["The series themselves are not changed."])
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(!rendered)
            .padding(.bottom, 4)

            ExportLabeledRow(label: l10n["Z-stacks"], labelWidth: labelWidth) {
                // Segments where they fit; a pop-up where they don't (Turkish labels are wider).
                ViewThatFits(in: .horizontal) {
                    zModePicker.pickerStyle(.segmented)
                    zModePicker.pickerStyle(.menu)
                }
                .disabled(model.stackCount == 0)
            }
            Text(model.stackCount == 1 ? l10n["Applies to 1 Z-stack"]
                                       : l10n.format("Applies to the %lld Z-stacks", model.stackCount))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.leading, labelWidth + 10).padding(.top, -5)
            ExportOptionRows(prefs: $model.batch.preferences, sizeLabels: ["1×", "2×"], labelWidth: labelWidth)
        }
    }

    private var zModePicker: some View {
        Picker(l10n["Z-stacks"], selection: $model.batch.zMode) {
            Text(l10n["Max projection"]).tag(BatchZMode.maxProjection)
            Text(l10n["Current slice"]).tag(BatchZMode.currentSlice)
            Text(l10n["Every slice"]).tag(BatchZMode.everySlice)
        }
        .labelsHidden().fixedSize()
    }

    // MARK: Save

    private var saveSection: some View {
        let names = model.previewNames()
        let more = model.selectedRows.count - names.count
        return ExportNamingRows(prefs: $model.batch.preferences, destination: $model.batch.destination,
                                fileNameLabel: l10n["File names"], lifURL: model.document.file.url,
                                store: model.store, labelWidth: labelWidth) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(l10n["Preview"]).foregroundStyle(.secondary)
                    Text(verbatim: names.joined(separator: " · ")).monospaced()
                        .lineLimit(1).truncationMode(.tail)
                    if more > 0 { Text(l10n.format("+ %lld more", more)).foregroundStyle(.secondary) }
                }
                Text(l10n["{mode} becomes MIP, z03 or nothing for single planes."]).foregroundStyle(.secondary)
            }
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
