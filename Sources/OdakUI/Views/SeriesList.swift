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
    /// A fixed status (snapshots and previews); nil follows `MCPController.shared`.
    var mcpStatus: MCPStatus?
    @Environment(\.l10n) private var l10n
    @Environment(\.controlActiveState) private var activeState
    @State private var collapsed: Set<String> = []

    public init(model: WindowModel, document: OpenDocument, thumbnails: ThumbnailStore, mcpStatus: MCPStatus? = nil) {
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
        // The selection is drawn by the rows (accent whenever the window is key, Main board), not by the table,
        // which would grey it out whenever the canvas has keyboard focus.
        .background(TableSelectionStyle(token: SelectionStyleToken(selection: model.selection,
                                                                   search: model.searchText, collapsed: collapsed)))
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
        let selected = model.selection.contains(index)
        let emphasized = activeState == .key
        SeriesRow(series: series, index: index, error: error, thumbnails: thumbnails,
                  settings: document.channelSettings[index], highlight: selected ? (emphasized ? .accent : .inactive) : nil,
                  badges: model.analysis.badges)
            .tag(index)
            .selectionDisabled(error != nil)
            .listRowBackground(SelectionBackground(highlight: selected ? (emphasized ? .accent : .inactive) : nil))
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
                model.setSelection(items)
                model.startExport()
            }
            if sorted.count > 1 {
                Button(l10n["Export Max Projections…"]) {
                    model.setSelection(items)
                    model.exportMaxProjections()
                }
                .disabled(!sorted.contains { file.series[$0].depth > 1 })
            } else {
                Button(l10n["Export Max Projection…"]) {
                    guard let only = sorted.first else { return }
                    model.setSelection([only])
                    model.setProjection(.max)
                    model.showExportSheet = true
                }
                .disabled(sorted.first.map { file.series[$0].depth <= 1 } ?? true)
            }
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
    /// How the row is selected (nil: not selected); white text on the accent fill.
    var highlight: RowHighlight? = nil
    /// Analysed series get a badge (v1.1 analysis).
    var badges: AnalysisBadges? = nil
    @Environment(\.l10n) private var l10n

    private var onAccent: Bool { highlight == .accent }

    var body: some View {
        HStack(spacing: 10) {
            thumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(series.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(onAccent ? AnyShapeStyle(Color.white)
                                     : error == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                if error != nil {
                    Text(l10n["Can’t read this series"])
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    Text(ViewerFormat.dims(series, l10n: l10n))
                        .font(.subheadline)
                        .foregroundStyle(onAccent ? AnyShapeStyle(Color.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let badges { AnalysedBadge(badges: badges, index: index, onAccent: onAccent) }
            if series.depth > 1, error == nil {
                Text(verbatim: "Z")
                    .font(.caption.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .foregroundStyle(onAccent ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
                    .background(onAccent ? Color.white.opacity(0.25) : Color.secondary.opacity(0.22),
                                in: RoundedRectangle(cornerRadius: 4))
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

/// How a selected sidebar row is drawn: the accent fill in the key window, the neutral selection otherwise.
enum RowHighlight: Equatable {
    case accent, inactive
}

/// A selected row's background, inset like the system's sidebar selection.
struct SelectionBackground: View {
    let highlight: RowHighlight?

    var body: some View {
        if let highlight {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(highlight == .accent ? Color.accentColor
                                           : Color(nsColor: .unemphasizedSelectedContentBackgroundColor))
                .padding(.horizontal, 10)
        } else {
            Color.clear
        }
    }
}

/// What changes the list's rows (and may make SwiftUI reconfigure its table): the style is re-applied then.
struct SelectionStyleToken: Equatable {
    let selection: Set<Int>
    let search: String
    let collapsed: Set<String>
}

/// Turns off the table's own selection drawing for the list it is placed behind (the rows draw it). Selection,
/// keyboard navigation and VoiceOver's selected trait are the table's as before. Re-applied whenever `token`
/// changes; only the table of the list this view backs is touched (the scroll view whose frame it shares).
private struct TableSelectionStyle: NSViewRepresentable {
    let token: SelectionStyleToken

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ nsView: Finder, context: Context) { nsView.apply() }

    final class Finder: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // The list's table may be added after this view: look again on the next turn.
            Task { @MainActor [weak self] in self?.apply() }
        }

        func apply() {
            guard let table = listTable() else { return }
            if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
        }

        /// The table in the nearest ancestor that has one, whose scroll view covers this view the most.
        private func listTable() -> NSTableView? {
            guard window != nil else { return nil }
            let mine = convert(bounds, to: nil)
            var ancestor = superview
            for _ in 0..<6 {
                guard let view = ancestor else { return nil }
                let tables = view.scrollViews().compactMap { scroll -> (NSTableView, CGFloat)? in
                    guard let table = scroll.documentView as? NSTableView else { return nil }
                    let overlap = scroll.convert(scroll.bounds, to: nil).intersection(mine)
                    return overlap.isNull ? nil : (table, overlap.width * overlap.height)
                }
                if let best = tables.max(by: { $0.1 < $1.1 }) { return best.0 }
                ancestor = view.superview
            }
            return nil
        }
    }
}

private extension NSView {
    func scrollViews() -> [NSScrollView] {
        var out: [NSScrollView] = []
        if let scroll = self as? NSScrollView { out.append(scroll) }
        for sub in subviews { out += sub.scrollViews() }
        return out
    }
}

/// Sidebar footer: "29 series · 192 MB" (or the selection count, or thumbnail progress) and the MCP dot.
struct SidebarFooter: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var thumbnails: ThumbnailStore
    let seriesCount: Int
    let mcpStatus: MCPStatus?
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
            if let mcpStatus {
                MCPStatusView(status: mcpStatus)
            } else {
                LiveMCPStatusView()
            }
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

/// The MCP dot following `MCPController.shared`. Only this small view observes the controller, so a change
/// of the client count never re-renders the sidebar.
struct LiveMCPStatusView: View {
    @ObservedObject var controller: MCPController = .shared

    var body: some View {
        MCPStatusView(status: MCPStatus(controller))
    }
}

/// The MCP server dot: green while running (tooltip: endpoint and open connections), grey when off or
/// starting, red when the server could not start.
struct MCPStatusView: View {
    let status: MCPStatus
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
        }
        .help(Self.help(status, l10n: l10n))
        .accessibilityElement(children: .combine)
        .accessibilityHint(Self.help(status, l10n: l10n))
    }

    private var color: Color {
        switch status {
        case .on: return .green
        case .failed: return .red
        case .off, .starting: return Color.secondary.opacity(0.6)
        }
    }

    private var label: String {
        switch status {
        case .on: return l10n["MCP on"]
        case .starting: return l10n["MCP starting…"]
        case .failed: return l10n["MCP error"]
        case .off: return l10n["MCP off"]
        }
    }

    static func help(_ status: MCPStatus, l10n: L10n) -> String {
        switch status {
        case .off:
            return l10n["MCP server is off"]
        case .starting:
            return l10n["MCP server is starting…"]
        case .on(let port, let clients):
            let endpoint = MCPController.endpoint(port: port)
            return clients == 1 ? l10n.format("MCP server · %@ · 1 connection", endpoint)
                                : l10n.format("MCP server · %@ · %lld connections", endpoint, clients)
        case .failed(let failure):
            return failureText(failure, l10n: l10n)
        }
    }

    /// The localized form of `MCPController.sentence(for:)`.
    static func failureText(_ failure: MCPController.Failure, l10n: L10n) -> String {
        switch failure {
        case .portInUse(let port):
            return l10n.format("Port %@ is in use by another app. Choose another port in Settings ▸ Agents.", String(port))
        case .stoppedUnexpectedly:
            return l10n["The MCP server stopped unexpectedly. Turn it off and on again in Settings ▸ Agents."]
        case .other(let message):
            return l10n.format("The MCP server couldn’t start: %@", message)
        }
    }
}
