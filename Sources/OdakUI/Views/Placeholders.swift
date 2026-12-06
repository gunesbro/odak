import SwiftUI

/// Centered window title and subtitle in the toolbar (the design's principal item). The real window title is
/// still set with `navigationTitle` for the Window menu, Mission Control and tabs.
public struct ToolbarTitle: View {
    let title: String
    let subtitle: String

    public init(title: String, subtitle: String) {
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(minWidth: 160, maxWidth: 460)
        .accessibilityElement(children: .combine)
    }
}

/// The trailing inspector. Task 9b builds the Channels, Info and Export tabs.
public struct InspectorPlaceholder: View {
    @ObservedObject var model: WindowModel
    @Environment(\.l10n) private var l10n

    public init(model: WindowModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 12) {
            Picker(l10n["Inspector"], selection: $model.inspectorTab) {
                Text(l10n["Channels"]).tag(InspectorTab.channels)
                Text(l10n["Info"]).tag(InspectorTab.info)
                Text(l10n["Export"]).tag(InspectorTab.export)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Spacer()
            // TODO(Task 9b): channel cards, metadata table and export form replace this.
            Text(l10n["Coming soon"])
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .accessibilityLabel(l10n["Inspector"])
    }
}

/// Placeholder export sheet; Task 9b replaces it with the export form.
public struct ExportPlaceholderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.l10n) private var l10n
    let seriesCount: Int

    public init(seriesCount: Int = 1) {
        self.seriesCount = seriesCount
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(seriesCount > 1 ? l10n.format("Export %lld Series…", seriesCount) : l10n["Export…"])
                .font(.headline)
            Text(l10n["Export options arrive in a later update."])
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(l10n["Close"]) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// Settings window placeholder; Task 9b adds Settings ▸ General (with the language picker) and Task 12 Agents.
public struct SettingsPlaceholder: View {
    @Environment(\.l10n) private var l10n

    public init() {}

    public var body: some View {
        Form {
            Text(l10n["Settings arrive in a later update."])
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 420, height: 160)
    }
}
