import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The trailing inspector: Channels | Info | Export | Analyze.
public struct InspectorView: View {
    @ObservedObject var model: WindowModel
    let document: OpenDocument
    @Environment(\.l10n) private var l10n

    public init(model: WindowModel, document: OpenDocument) {
        self.model = model
        self.document = document
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker(l10n["Inspector"], selection: $model.inspectorTab) {
                Text(l10n["Channels"]).tag(InspectorTab.channels)
                Text(l10n["Info"]).tag(InspectorTab.info)
                Text(l10n["Export"]).tag(InspectorTab.export)
                Text(l10n["Analyze"]).tag(InspectorTab.analyze)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(EdgeInsets(top: 10, leading: 12, bottom: 4, trailing: 12))
            switch model.inspectorTab {
            case .channels:
                ChannelsTab(document: document, histograms: model.histograms, panel: model.channelPanel,
                            clipping: model.clipping)
            case .info:
                InfoTab(document: document, fileBytes: model.fileBytes)
            case .export:
                ExportTab(model: model, document: document, exporter: model.exporter)
            case .analyze:
                AnalyzeTab(model: model, analysis: model.analysis, document: document)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n["Inspector"])
    }
}

// MARK: - Info tab

/// Grouped metadata with per-row and per-section copy, and Copy All as JSON. Values come from the file only.
struct InfoTab: View {
    @ObservedObject var document: OpenDocument
    let fileBytes: Int64?
    @Environment(\.l10n) private var l10n
    @State private var copied: String?
    @State private var hideCopied: Task<Void, Never>?

    var body: some View {
        let facts = InfoModel.FileFacts(fileName: document.file.url.lastPathComponent, bytes: fileBytes,
                                        seriesIndex: document.selectedSeries, seriesCount: document.file.series.count)
        let series = document.seriesInfo
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(InfoModel.groups(series, file: facts, l10n: l10n)) { group in
                        InfoSection(group: group, onCopy: copy)
                    }
                }
                .padding(EdgeInsets(top: 4, leading: 12, bottom: 12, trailing: 12))
            }
            .overlay(alignment: .bottom) {
                if let copied {
                    Text(verbatim: copied)
                        .font(.system(size: 11))
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(.regularMaterial))
                        .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                        .padding(.bottom, 8)
                        .transition(.opacity)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            Divider()
            Button {
                copy(InfoModel.json(series, file: facts), shown: l10n["JSON"])
            } label: {
                Label(l10n["Copy All as JSON"], systemImage: "doc.on.doc").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
            .help(l10n["Copies every value of this series as JSON"])
        }
    }

    private func copy(_ text: String, shown: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation(.easeOut(duration: 0.15)) { copied = l10n.format("Copied “%@”", shown) }
        hideCopied?.cancel()
        hideCopied = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { copied = nil }
        }
    }
}

private struct InfoSection: View {
    let group: InfoModel.Group
    let onCopy: (_ text: String, _ shown: String) -> Void
    @Environment(\.l10n) private var l10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: group.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { onCopy(group.text, group.title) } label: {
                    Image(systemName: "doc.on.doc").font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(l10n.format("Copy section — %@", group.title))
                .accessibilityLabel(l10n.format("Copy section — %@", group.title))
            }
            .frame(height: 22)
            ForEach(group.rows) { row in
                InfoRow(row: row, onCopy: onCopy)
            }
        }
        .padding(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 10))
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.white)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)))
    }
}

private struct InfoRow: View {
    let row: InfoModel.Row
    let onCopy: (_ text: String, _ shown: String) -> Void
    @State private var hovering = false
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: row.label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 104, alignment: .leading)
            Text(verbatim: row.value)
                .font(row.monospaced ? .system(size: 12).monospacedDigit() : .system(size: 12))
                .foregroundStyle(row.isMissing ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { onCopy(row.value, row.value) } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 10))
            }
            .buttonStyle(.borderless)
            .opacity(hovering && !row.isMissing ? 1 : 0)
            .disabled(row.isMissing)
            .help(l10n["Copy value"])
            .accessibilityLabel(l10n.format("Copy %@", row.label))
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
        .padding(.horizontal, -4)
        .onHover { hovering = $0 }
        .contextMenu {
            Button(l10n["Copy value"]) { onCopy(row.value, row.value) }.disabled(row.isMissing)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Toast

/// "Exported 3 files  Show in Finder" over the bottom of the canvas.
struct ToastOverlay: View {
    @ObservedObject var toasts: ToastCenter
    @Environment(\.l10n) private var l10n

    var body: some View {
        if let toast = toasts.current {
            HStack(spacing: 10) {
                Image(systemName: toast.reveal.isEmpty ? "info.circle" : "checkmark.circle.fill")
                    .foregroundStyle(toast.reveal.isEmpty ? Color(white: 0.8) : Color.green)
                Text(verbatim: toast.message).font(.system(size: 12))
                if !toast.reveal.isEmpty {
                    Button(l10n["Show in Finder"]) {
                        NSWorkspace.shared.activateFileViewerSelecting(toast.reveal)
                        toasts.dismiss()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .controlAccentColor))
                }
                Button { toasts.dismiss() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.plain)
                    .help(l10n["Dismiss"])
                    .accessibilityLabel(l10n["Dismiss"])
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .canvasChrome(cornerRadius: 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
        }
    }
}
