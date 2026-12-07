import SwiftUI
import OdakCore

/// The window with no file: a drop zone with the Open button, three dismissible tips and recent files.
/// No modal onboarding; everything here is also in the menus.
public struct EmptyStateView: View {
    @ObservedObject var recents: RecentFiles
    var isDropTargeted: Bool
    /// A failed open to report: file name and message.
    var failure: (name: String, message: String)?
    /// A fixed MCP status (snapshots); nil follows `MCPController.shared`.
    var mcpStatus: MCPStatus?
    var onOpen: () -> Void
    var onOpenRecent: (URL) -> Void
    var onDismissFailure: () -> Void
    @AppStorage("emptyState.tipsHidden") private var tipsHidden = false
    @Environment(\.l10n) private var l10n

    public init(recents: RecentFiles, isDropTargeted: Bool = false, failure: (name: String, message: String)? = nil,
                mcpStatus: MCPStatus? = nil, onOpen: @escaping () -> Void = {},
                onOpenRecent: @escaping (URL) -> Void = { _ in }, onDismissFailure: @escaping () -> Void = {}) {
        self.recents = recents
        self.isDropTargeted = isDropTargeted
        self.failure = failure
        self.mcpStatus = mcpStatus
        self.onOpen = onOpen
        self.onOpenRecent = onOpenRecent
        self.onDismissFailure = onDismissFailure
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                dropZone
                if let failure { failureBanner(failure) }
                if !tipsHidden { tips }
                if !recents.items.isEmpty { recentList }
                if let mcpStatus {
                    if case .on(let port, _) = mcpStatus { AgentLine(port: port) }
                } else {
                    LiveAgentLine()
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 32)
            .padding(.top, 44)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
    }

    private var dropZone: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(spacing: 10) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(l10n["Drop a .lif file here or press ⌘O"])
                .font(.system(size: 17, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(l10n["Leica LAS X projects open in place — nothing is copied or converted."])
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(action: { onOpen() }) {
                HStack(spacing: 6) {
                    Text(l10n["Open…"])
                    Text(verbatim: "⌘O").font(.system(size: 10).monospaced()).opacity(0.85)
                }
                .padding(.horizontal, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 240)
        .background(isDropTargeted ? AnyShapeStyle(Color.accentColor.opacity(0.12)) : AnyShapeStyle(.background.secondary),
                    in: shape)
        .overlay(shape.strokeBorder(isDropTargeted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary),
                                    style: StrokeStyle(lineWidth: 2, dash: [7, 5])))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n["Drop zone"])
    }

    private func failureBanner(_ failure: (name: String, message: String)) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.format("Couldn’t open “%@”", failure.name)).fontWeight(.semibold)
                Text(failure.message).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button { onDismissFailure() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help(l10n["Dismiss"])
                .accessibilityLabel(l10n["Dismiss"])
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(l10n["Try"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { tipsHidden = true } label: {
                    Label(l10n["Hide tips"], systemImage: "xmark").font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 10) {
                tip(key: "⇣", l10n["Drag a .lif onto this window or the Dock icon"])
                tip(key: "⌘K", l10n["Press ⌘K to find any command by name"])
                tip(key: "MCP", l10n["Ask an agent: “open the newest .lif and export max projections”"])
            }
        }
    }

    private func tip(key: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            KeyCap(key).foregroundStyle(.primary)
            Text(text)
                .font(.system(size: 12))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    }

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(l10n["Recent"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(l10n["Clear Menu"]) { recents.clear() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            ForEach(recents.items.prefix(6)) { item in
                RecentRow(item: item) { onOpenRecent(item.url) }
            }
        }
    }
}

/// "Agents can open files and export for you — MCP is on at 127.0.0.1:7421."
struct AgentLine: View {
    let port: Int
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(.green).frame(width: 7, height: 7)
            Text(l10n.format("Agents can open files and export for you — MCP is on at 127.0.0.1:%@.", String(port)))
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }
}

/// `AgentLine` while `MCPController.shared` runs.
struct LiveAgentLine: View {
    @ObservedObject var controller: MCPController = .shared

    var body: some View {
        if case .running(let port) = controller.status { AgentLine(port: port) }
    }
}

private struct RecentRow: View {
    let item: RecentFile
    var action: () -> Void
    @State private var hovering = false
    @Environment(\.l10n) private var l10n

    var body: some View {
        Button(action: { action() }) {
            HStack(spacing: 12) {
                Image(systemName: "doc.richtext")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(meta).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(date).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 56)
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(item.path)
    }

    private var meta: String {
        var text = l10n.format("%lld series", item.seriesCount)
        if item.bytes > 0 { text += " · " + ViewerFormat.fileSize(item.bytes, locale: l10n.locale) }
        return text
    }

    private var date: String {
        if Calendar.current.isDateInToday(item.opened) { return l10n["Today"] }
        return item.opened.formatted(.dateTime.day().month(.abbreviated).year().locale(l10n.locale))
    }
}
