import SwiftUI
import AppKit
import OdakCore

/// The Settings window: General and Agents.
public struct SettingsView: View {
    let store: ExportSettingsStore
    @Environment(\.l10n) private var l10n

    public init(store: ExportSettingsStore = ExportSettingsStore()) {
        self.store = store
    }

    public var body: some View {
        TabView {
            GeneralSettings(store: store)
                .tabItem { Label(l10n["General"], systemImage: "gearshape") }
            AgentsSettings()
                .tabItem { Label(l10n["Agents"], systemImage: "point.3.connected.trianglepath.dotted") }
        }
        .frame(width: 600)
    }
}

/// Settings ▸ General (SettingsGeneral board).
struct GeneralSettings: View {
    let store: ExportSettingsStore
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system
    @AppStorage(AppSettings.appearanceKey) private var appearance: AppAppearance = .system
    @AppStorage(AppSettings.autoContrastOnOpenKey) private var autoContrastOnOpen = false
    @AppStorage(AppSettings.sidecarEnabledKey) private var sidecarEnabled = true
    @AppStorage(AppSettings.gpuBudgetKey) private var gpuBudgetMB = AppSettings.defaultGPUBudgetMB
    @State private var destination: ExportDestination = .desktop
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
                LabeledContent(l10n["Default export folder"]) {
                    DestinationPicker(selection: $destination, lifURL: nil, store: store)
                }
            }
        }
        .formStyle(.columns)
        .toggleStyle(.checkbox)
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 24, trailing: 28))
        .onAppear { destination = store.destination }
        .onChange(of: destination) { _, new in store.destination = new }
        .onChange(of: appearance) { _, new in NSApplication.shared.appearance = new.nsAppearance }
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

/// Settings ▸ Agents (Settings board). The MCP server itself arrives with Tasks 10–12; these controls store
/// their values and the status reads "Not running" until then.
struct AgentsSettings: View {
    @AppStorage(AppSettings.mcpEnabledKey) private var enabled = true
    @AppStorage(AppSettings.mcpPortKey) private var port = AppSettings.defaultMCPPort
    @Environment(\.l10n) private var l10n

    var body: some View {
        Form {
            LabeledContent(l10n["MCP server"]) {
                HStack(spacing: 12) {
                    Toggle(l10n["Allow AI agents to control Odak on this Mac"], isOn: $enabled)
                    // TODO(Task 12): bind to the live server status ("Running · 1 client").
                    HStack(spacing: 5) {
                        Circle().fill(Color.secondary).frame(width: 7, height: 7)
                        Text(l10n["Not running"]).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            LabeledContent(l10n["Port"]) {
                HStack(spacing: 10) {
                    TextField(l10n["Port"], value: $port, format: .number.grouping(.never))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .font(.system(size: 12).monospacedDigit())
                    Text(AppSettings.isValidPort(port) ? l10n["Loopback only (127.0.0.1). Nothing leaves this Mac."]
                                                      : l10n["Use a port between 1024 and 65535."])
                        .font(.system(size: 11))
                        .foregroundStyle(AppSettings.isValidPort(port) ? Color.secondary : Color.red)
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
                ForEach(AppSettings.snippets(port: AppSettings.mcpPort(port))) { snippet in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: snippet.client).font(.system(size: 12, weight: .semibold))
                            Spacer()
                            CopyButton(text: snippet.text)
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
