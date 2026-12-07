import SwiftUI
import AppKit
import OdakCore

/// The Settings window: General, Agents and Export.
public struct SettingsView: View {
    let store: ExportSettingsStore
    @Environment(\.l10n) private var l10n

    public init(store: ExportSettingsStore) {
        self.store = store
    }

    public var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label(l10n["General"], systemImage: "gearshape") }
            AgentsSettings()
                .tabItem { Label(l10n["Agents"], systemImage: "point.3.connected.trianglepath.dotted") }
            ExportSettingsTab(store: store)
                .tabItem { Label(l10n["Export (Settings tab)"], systemImage: "square.and.arrow.up") }
        }
        .frame(width: 600)
    }
}

/// Settings ▸ General (SettingsGeneral board). The default export folder moved to Settings ▸ Export.
struct GeneralSettings: View {
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system
    @AppStorage(AppSettings.appearanceKey) private var appearance: AppAppearance = .system
    @AppStorage(AppSettings.autoContrastOnOpenKey) private var autoContrastOnOpen = AppSettings.defaultAutoContrastOnOpen
    @AppStorage(AppSettings.sidecarEnabledKey) private var sidecarEnabled = true
    @AppStorage(AppSettings.gpuBudgetKey) private var gpuBudgetMB = AppSettings.defaultGPUBudgetMB
    @Environment(\.l10n) private var l10n

    var body: some View {
        Form {
            Section {
                Picker(l10n["Language"], selection: $language) {
                    Text(l10n.format("System (%@)", Self.languageName(AppLanguage.system.resolved()))).tag(AppLanguage.system)
                    Text(verbatim: "English").tag(AppLanguage.en)
                    Text(verbatim: "Türkçe").tag(AppLanguage.tr)
                }
                .fixedSize()
                note(l10n["Changes apply immediately — no restart needed."])
                Picker(l10n["Appearance"], selection: $appearance) {
                    Text(l10n["System"]).tag(AppAppearance.system)
                    Text(l10n["Light"]).tag(AppAppearance.light)
                    Text(l10n["Dark"]).tag(AppAppearance.dark)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Divider().padding(.vertical, 4)
            Section {
                LabeledContent(l10n["On open"]) {
                    Toggle(l10n["Apply auto contrast to new files"], isOn: $autoContrastOnOpen)
                }
                note(l10n["Series with saved settings keep them."])
                LabeledContent(l10n["Display settings"]) {
                    Toggle(l10n["Remember display settings next to each .lif (.odak.json)"], isOn: $sidecarEnabled)
                }
                note(l10n["Settings travel with the data; the .lif itself is never modified."])
            }
            Divider().padding(.vertical, 4)
            Section {
                Picker(l10n["GPU memory"], selection: $gpuBudgetMB) {
                    ForEach(AppSettings.gpuBudgetChoices, id: \.self) { mb in
                        Text(budgetLabel(mb)).tag(mb)
                    }
                }
                .fixedSize()
                note(l10n["Texture budget on the GPU. More keeps more Z slices ready while you scrub."])
            }
        }
        .formStyle(.columns)
        .toggleStyle(.checkbox)
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 24, trailing: 28))
        .onChange(of: appearance) { _, new in NSApplication.shared.appearance = new.nsAppearance }
        .onChange(of: autoContrastOnOpen) { _, new in ViewerState.shared.autoContrastOnOpen = new }
        .onChange(of: sidecarEnabled) { _, new in ViewerState.shared.sidecarEnabled = new }
        .onChange(of: gpuBudgetMB) { _, new in
            let service = ViewerState.shared.renderService
            Task { await service.setTextureBudget(new * 1024 * 1024) }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 380, alignment: .leading)
    }

    private func budgetLabel(_ mb: Int) -> String {
        let size = mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
        return mb == AppSettings.defaultGPUBudgetMB ? l10n.format("%@ (default)", size) : size
    }

    static func languageName(_ code: String) -> String { code == "tr" ? "Türkçe" : "English" }
}

/// Settings ▸ Export (SettingsExport board): the defaults the export sheet opens with and the inspector
/// presets build on, and the default folder. Saved as `export.defaults` / `export.defaultFolder`; ⌘E keeps
/// repeating the last used choices.
struct ExportSettingsTab: View {
    let store: ExportSettingsStore
    @State private var prefs = ExportPreferences()
    @State private var loaded = false
    @Environment(\.l10n) private var l10n

    var body: some View {
        Form {
            Section {
                Picker(l10n["Default format"], selection: $prefs.format) {
                    Text(verbatim: "JPEG").tag(ExportPreferences.Format.jpeg)
                    Text(verbatim: "PNG").tag(ExportPreferences.Format.png)
                    Text(verbatim: "TIFF").tag(ExportPreferences.Format.tiff)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                LabeledContent(l10n["JPEG quality"]) {
                    HStack(spacing: 8) {
                        Slider(value: $prefs.quality, in: 0.5...1, step: 0.01)
                            .frame(width: 200)
                            .accessibilityLabel(l10n["JPEG quality"])
                        Text(verbatim: String(Int((prefs.quality * 100).rounded())))
                            .font(.system(size: 12).monospacedDigit()).frame(width: 28, alignment: .leading)
                    }
                    .disabled(prefs.format != .jpeg)
                }
                Picker(l10n["Size"], selection: $prefs.scale) {
                    Text(verbatim: "1×").tag(1)
                    Text(verbatim: "2×").tag(2)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Picker(l10n["Channels"], selection: $prefs.layout) {
                    Text(l10n["Composite"]).tag(ExportLayout.composite)
                    Text(l10n["Each separately"]).tag(ExportLayout.separate)
                    Text(l10n["Panel (as shown)"]).tag(ExportLayout.panel)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                LabeledContent(l10n["Overlays"]) {
                    Toggle(l10n["Scale bar"], isOn: $prefs.scaleBar)
                }
                LabeledContent(l10n["Metadata"]) {
                    Toggle(l10n["Embed metadata"], isOn: $prefs.embedMetadata)
                }
                note(l10n["objective, pixel size, channel names"])
            }
            Divider().padding(.vertical, 4)
            Section {
                LabeledContent(l10n["File name template"]) {
                    TextField(l10n["File name template"], text: $prefs.template.pattern)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12).monospaced())
                        .frame(width: 260)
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
                HStack(spacing: 6) {
                    Text(l10n["e.g."]).foregroundStyle(.secondary)
                    Text(verbatim: Self.example(prefs)).font(.system(size: 11).monospaced())
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 11))
                .accessibilityElement(children: .combine)
                Picker(l10n["If file exists"], selection: $prefs.conflict) {
                    Text(l10n["Add number"]).tag(ConflictPolicy.addNumber)
                    Text(l10n["Replace"]).tag(ConflictPolicy.replace)
                    Text(l10n["Skip"]).tag(ConflictPolicy.skip)
                }
                .fixedSize()
            }
            Divider().padding(.vertical, 4)
            Section {
                LabeledContent(l10n["Default folder"]) {
                    DefaultFolderPicker(store: store)
                }
                note(l10n["Recent folders appear in the export sheet; using them never changes this default."])
            }
        }
        .formStyle(.columns)
        .toggleStyle(.checkbox)
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 24, trailing: 28))
        .onAppear {
            guard !loaded else { return }
            loaded = true
            var stored = store.defaultPreferences
            stored.kind = .rendered   // the defaults are always a rendered image; Raw is chosen per export
            prefs = stored
        }
        .onChange(of: prefs) { _, new in
            guard loaded else { return }
            store.defaultPreferences = new
        }
    }

    /// The live preview of the template for a sample series in max projection: "rfp gfp lc3_MIP.jpg".
    nonisolated static func example(_ prefs: ExportPreferences, date: Date = Date()) -> String {
        let names = ExportPlacement.names(template: prefs.template, series: "rfp gfp lc3",
                                          channels: ["Ch1", "Ch2", "Ch3"], separate: prefs.separateChannels,
                                          mode: "MIP", date: date, fileExtension: prefs.fileExtension)
        return (names.first ?? "") + "." + prefs.fileExtension
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 380, alignment: .leading)
    }
}

/// Settings ▸ Export ▸ Default folder: the current default (checked), back to ~/Pictures/Odak Exports when
/// another folder is set, and Choose…. The only place that changes `export.defaultFolder`.
struct DefaultFolderPicker: View {
    let store: ExportSettingsStore
    /// nil: the fallback folder.
    @State private var path: String?
    @Environment(\.l10n) private var l10n

    var body: some View {
        let current = path.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? store.fallbackFolder
        Menu {
            Toggle(isOn: .constant(true)) {
                Label(current.lastPathComponent, systemImage: "folder")
            }
            if path != nil {
                Button(l10n.format("Use %@", (store.fallbackFolder.path as NSString).abbreviatingWithTildeInPath)) {
                    set(nil)
                }
            }
            Divider()
            Button(l10n["Choose…"]) {
                Task { @MainActor in
                    guard let url = await FolderChooser.choose(startingAt: current, l10n: l10n) else { return }
                    set(url.path)
                }
            }
        } label: {
            Label(current.lastPathComponent, systemImage: "folder")
        }
        .fixedSize()
        .help((current.path as NSString).abbreviatingWithTildeInPath)
        .accessibilityLabel(l10n["Default folder"])
        .accessibilityValue(current.lastPathComponent)
        .onAppear { path = store.defaultFolderPath }
    }

    private func set(_ newPath: String?) {
        store.defaultFolderPath = newPath
        path = store.defaultFolderPath
    }
}

/// Settings ▸ Agents (Settings board): the server switch with its live status, the port (applied when the
/// field is committed: Return or leaving the field), the endpoint and a snippet per client, each with Copy.
struct AgentsSettings: View {
    @AppStorage(AppSettings.mcpEnabledKey) private var enabled = true
    @AppStorage(AppSettings.mcpPortKey) private var port = AppSettings.defaultMCPPort
    /// The field's value; only a valid port is ever stored (`commit`).
    @State private var draftPort = AppSettings.defaultMCPPort
    /// The last commit was out of range and was reverted.
    @State private var portRejected = false
    @ObservedObject var controller: MCPController = .shared
    /// The `odak-mcp` path in the Claude Desktop snippet. Settable for the README screenshot, which runs in the
    /// test runner and would otherwise show the runner's own folder.
    let bridgePath: String
    @Environment(\.l10n) private var l10n

    init(bridgePath: String = AppSettings.bridgePath) {
        self.bridgePath = bridgePath
    }

    var body: some View {
        Form {
            LabeledContent(l10n["MCP server"]) {
                HStack(spacing: 12) {
                    Toggle(l10n["Allow AI agents to control Odak on this Mac"], isOn: $enabled)
                    HStack(spacing: 5) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(Self.statusText(controller.status, clients: controller.clientCount, l10n: l10n))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            LabeledContent(l10n["Port"]) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        // A number field commits on Return or when it loses focus; only then is the port applied.
                        TextField(l10n["Port"], value: $draftPort, format: .number.grouping(.never))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                            .font(.system(size: 12).monospacedDigit())
                        Text(portRejected ? l10n["Use a port between 1024 and 65535."]
                                          : l10n["Loopback only (127.0.0.1). Nothing leaves this Mac."])
                            .font(.system(size: 11))
                            .foregroundStyle(portRejected ? Color.red : Color.secondary)
                    }
                    if enabled, let failure = controller.lastFailure, case .failed = controller.status {
                        Text(MCPStatusView.failureText(failure, l10n: l10n))
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 400, alignment: .leading)
                    }
                }
            }
            .disabled(!enabled)
            LabeledContent(l10n["Endpoint"]) {
                HStack(spacing: 8) {
                    Text(verbatim: AppSettings.endpoint(port: AppSettings.mcpPort(port)))
                        .font(.system(size: 12).monospaced())
                        .textSelection(.enabled)
                    CopyButton(text: AppSettings.endpoint(port: AppSettings.mcpPort(port)))
                }
            }
            Divider().padding(.vertical, 6)
            VStack(alignment: .leading, spacing: 8) {
                Text(l10n["CONNECT A CLIENT"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ForEach(AppSettings.snippets(port: AppSettings.mcpPort(port), bridgePath: bridgePath)) { snippet in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: snippet.client).font(.system(size: 12, weight: .semibold))
                            Spacer()
                            CopyButton(text: snippet.text)
                                .accessibilityLabel(l10n.format("Copy %@", snippet.client))
                        }
                        Text(verbatim: snippet.text)
                            .font(.system(size: 11).monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    }
                }
                Text(l10n["Agents see the same commands as ⌘K: open files, switch series, set channels, Z, projection, export, and a snapshot of the view."])
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.columns)
        .toggleStyle(.checkbox)
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 24, trailing: 28))
        .onAppear { draftPort = AppSettings.mcpPort(port) }
        .onChange(of: enabled) { _, _ in controller.applySettings() }
        .onChange(of: draftPort) { _, typed in commit(typed) }
    }

    /// A committed port: a valid one is stored and applied (the server restarts on it); an invalid one is
    /// never stored, the field reverts to the stored port and the range hint turns red.
    private func commit(_ typed: Int) {
        let stored = AppSettings.mcpPort(port)
        switch Self.portCommit(typed, stored: stored) {
        case .apply(let value):
            portRejected = false
            port = value
            controller.applySettings()
        case .unchanged:
            break   // also the revert below arriving back here: keep the hint
        case .reject:
            portRejected = true
            draftPort = stored
        }
    }

    enum PortCommit: Equatable {
        case apply(Int), unchanged, reject
    }

    static func portCommit(_ typed: Int, stored: Int) -> PortCommit {
        guard AppSettings.isValidPort(typed) else { return .reject }
        return typed == stored ? .unchanged : .apply(typed)
    }

    private var statusColor: Color {
        switch controller.status {
        case .running: return .green
        case .failed: return .red
        case .disabled, .starting: return .secondary
        }
    }

    /// "Running · 1 connection", "Starting…", "Not running". One agent may hold several HTTP connections, so the
    /// count is shown as connections, not agents.
    static func statusText(_ status: MCPController.Status, clients: Int, l10n: L10n) -> String {
        switch status {
        case .disabled, .failed: return l10n["Not running"]
        case .starting: return l10n["Starting…"]
        case .running:
            switch clients {
            case 0: return l10n["Running · no connections"]
            case 1: return l10n["Running · 1 connection"]
            default: return l10n.format("Running · %lld connections", clients)
            }
        }
    }
}

/// "Copy" with a brief "Copied" confirmation in place.
struct CopyButton: View {
    let text: String
    @State private var copied = false
    @Environment(\.l10n) private var l10n

    var body: some View {
        Button(copied ? l10n["Copied"] : l10n["Copy"]) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .controlSize(.small)
        .help(l10n["Copy to the clipboard"])
    }
}
