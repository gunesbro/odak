import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore

/// The sidebar: series grouped by experiment, searchable, multi-selectable (⌘/⇧-click), with lazily drawn
/// thumbnails and a status footer.
public struct SeriesList: View {
    @ObservedObject var model: WindowModel
    let document: OpenDocument
    @ObservedObject var thumbnails: ThumbnailStore
    var mcpStatus: MCPStatus = .off
    @Environment(\.l10n) private var l10n
    @State private var collapsed: Set<String> = []

    public init(model: WindowModel, document: OpenDocument, thumbnails: ThumbnailStore, mcpStatus: MCPStatus = .off) {
        self.model = model
        self.document = document
        self.thumbnails = thumbnails
        self.mcpStatus = mcpStatus
    }

    private var file: LIFFile { document.file }

    /// Groups of the series whose names match the search field.
    var groups: [SeriesGroup] {
        let query = model.searchText.trimmingCharacters(in: .whitespaces)
        let matching = file.series.indices
            .filter { query.isEmpty || file.series[$0].name.localizedStandardContains(query) }
            .map { (index: $0, name: file.series[$0].name) }
        return SeriesGrouping.groups(for: matching)
    }

    public var body: some View {
        let groups = self.groups
        // Headers only help when something is actually grouped.
        let flat = groups.allSatisfy { $0.members.count == 1 }
        List(selection: Binding(get: { model.selection }, set: { model.setSelection($0) })) {
            if flat {
                ForEach(groups.flatMap(\.members), id: \.self) { row($0) }
            } else {
                ForEach(groups) { group in
                    Section(isExpanded: expansion(group)) {
                        ForEach(group.members, id: \.self) { row($0) }
                    } header: {
                        HStack(spacing: 5) {
                            Text(group.name).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 4)
                            Text(verbatim: "\(group.members.count)")
                                .fontWeight(.regular)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .layoutPriority(1)
                                .accessibilityLabel(l10n.format("%lld series", group.members.count))
                        }
                        // The header runs to the column's edge; inset the count like the rows' trailing content.
                        .padding(.trailing, SeriesRow.trailingInset)
                        .contextMenu {
                            Button(l10n.format("Select All in “%@”", group.name)) { selectAll(in: group) }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if groups.isEmpty {
                Text(l10n["No Matches"])
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .searchable(text: $model.searchText, placement: .sidebar, prompt: Text(l10n["Search"]))
        .contextMenu(forSelectionType: Int.self) { items in
            contextMenu(for: items)
        } primaryAction: { items in
            if let first = items.first { model.setSelection([first]) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarFooter(model: model, thumbnails: thumbnails, seriesCount: file.series.count, mcpStatus: mcpStatus)
        }
        .accessibilityLabel(l10n["Series"])
    }

    @ViewBuilder
    private func row(_ index: Int) -> some View {
        let series = file.series[index]
        let error = file.unreadable[series.id]
        SeriesRow(series: series, index: index, error: error, thumbnails: thumbnails,
                  settings: document.channelSettings[index])
            .tag(index)
            .selectionDisabled(error != nil)
    }

    private func expansion(_ group: SeriesGroup) -> Binding<Bool> {
        Binding(get: { !collapsed.contains(group.id) },
                set: { expanded in
                    if expanded { collapsed.remove(group.id) } else { collapsed.insert(group.id) }
                })
    }

    private func selectAll(in group: SeriesGroup) {
        model.setSelection(Set(group.members))
    }

    @ViewBuilder
    private func contextMenu(for items: Set<Int>) -> some View {
        if !items.isEmpty {
            let sorted = items.sorted()
            if sorted.count == 1, let only = sorted.first {
                Button(l10n["Open"]) { model.setSelection([only]) }
            }
            Button(sorted.count > 1 ? l10n.format("Export %lld Series…", sorted.count) : l10n["Export…"]) {
                guard sorted.count == 1, let only = sorted.first else { return }
                model.setSelection([only])
                model.showExportSheet = true
            }
            .disabled(sorted.count > 1)   // batch export: Task 17
            Button(l10n["Export Max Projection…"]) {
                guard sorted.count == 1, let only = sorted.first else { return }
                model.setSelection([only])
                model.setProjection(.max)
                model.showExportSheet = true
            }
            .disabled(sorted.count > 1 || sorted.first.map { file.series[$0].depth <= 1 } ?? true)
            Divider()
            Button(sorted.count > 1 ? l10n["Copy Names"] : l10n["Copy Name"]) {
                let names = sorted.map { file.series[$0].name }.joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(names, forType: .string)
            }
            Button(l10n["Show .lif in Finder"]) {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            }
            if let first = sorted.first, let group = groups.first(where: { $0.members.contains(first) }),
               group.members.count > 1 {
                Divider()
                Button(l10n.format("Select All in “%@”", group.name)) { selectAll(in: group) }
            }
        }
    }
}

/// One sidebar row: 36 pt thumbnail, name, dimensions line and a Z badge for stacks.
struct SeriesRow: View {
    /// Space between the row's trailing content (the Z badge) and the list row's edge; group header counts
    /// use the same inset so they line up and are not clipped.
    static let trailingInset: CGFloat = 6

    let series: LIFSeries
    let index: Int
    let error: LIFError?
    @ObservedObject var thumbnails: ThumbnailStore
    /// Display settings to draw the thumbnail with (nil: defaults).
    let settings: [ChannelSettings]?
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 10) {
            thumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(series.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(error == nil ? HierarchicalShapeStyle.primary : HierarchicalShapeStyle.secondary)
                if error != nil {
                    Text(l10n["Can’t read this series"])
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    Text(ViewerFormat.dims(series, l10n: l10n))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if series.depth > 1, error == nil {
                Text(verbatim: "Z")
                    .font(.caption.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                    .help(l10n["Z-stack"])
                    .accessibilityLabel(l10n["Z-stack"])
            }
        }
        .padding(.vertical, 6)
        .padding(.trailing, Self.trailingInset)
        .help(error.map(errorHelp) ?? series.name)
        .accessibilityElement(children: .combine)
        .task(id: index) {
            // Cancelled when the row scrolls away (List rows are created lazily).
            await thumbnails.load(index, settings: settings)
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Group {
            if error != nil {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .frame(width: 36, height: 36)
                    .background(.quaternary, in: shape)
            } else if let image = thumbnails.images[index] {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .background(Color.black)
            } else {
                shape.fill(.quaternary).frame(width: 36, height: 36)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
    }

    private func errorHelp(_ error: LIFError) -> String {
        switch error {
        case .truncated: return l10n["Data block truncated — the file may be incomplete."]
        case .missingBlock: return l10n["Data block missing — the file may be incomplete."]
        default: return l10n["Can’t read this series"]
        }
    }
}

/// Sidebar footer: "29 series · 192 MB" (or the selection count, or thumbnail progress) and the MCP dot.
struct SidebarFooter: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var thumbnails: ThumbnailStore
    let seriesCount: Int
    let mcpStatus: MCPStatus
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if thumbnails.loadingCount > 0 {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(l10n["Loading thumbnails…"])
                    }
                } else if model.isMultiSelect {
                    Text(l10n.format("%lld of %lld selected", model.selection.count, seriesCount))
                } else {
                    Text(summary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 6)
            MCPStatusView(status: mcpStatus)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var summary: String {
        var text = l10n.format("%lld series", seriesCount)
        if let bytes = model.fileBytes { text += " · " + ViewerFormat.fileSize(bytes, locale: l10n.locale) }
        return text
    }
}

/// The MCP server dot (Tasks 10–12 make it live).
struct MCPStatusView: View {
    let status: MCPStatus
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isOn ? Color.green : Color.secondary.opacity(0.6))
                .frame(width: 7, height: 7)
            Text(isOn ? l10n["MCP on"] : l10n["MCP off"])
        }
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private var isOn: Bool {
        if case .on = status { return true }
        return false
    }

    private var help: String {
        switch status {
        case .off: return l10n["MCP server is off"]
        case .on(let port): return l10n.format("MCP server · 127.0.0.1:%lld", port)
        }
    }
}
