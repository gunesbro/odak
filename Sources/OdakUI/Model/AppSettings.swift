import Foundation
import AppKit
import OdakCore

/// Settings ▸ General ▸ Appearance.
public enum AppAppearance: String, CaseIterable, Sendable {
    case system, light, dark

    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// `UserDefaults` keys of the Settings window and how the app applies them.
public enum AppSettings {
    public static let appearanceKey = "appearance"
    /// Zero-friction open: apply auto contrast once to series without saved settings (also batch export).
    public static let autoContrastOnOpenKey = "autoContrastOnOpen"
    public static let defaultAutoContrastOnOpen = true
    public static let sidecarEnabledKey = "sidecarEnabled"
    public static let gpuBudgetKey = "gpuBudgetMB"
    public static let mcpEnabledKey = MCPController.enabledKey
    public static let mcpPortKey = MCPController.portKey

    public static let gpuBudgetChoices = [256, 512, 1024, 2048]
    public static let defaultGPUBudgetMB = RenderService.defaultTextureBudgetBytes / (1024 * 1024)
    public static let defaultMCPPort = MCPController.defaultPort

    /// Registers the defaults, so readers outside the Settings window agree with it. Call at launch.
    public static func registerDefaults(_ defaults: UserDefaults = .standard) {
        defaults.register(defaults: [autoContrastOnOpenKey: defaultAutoContrastOnOpen])
    }

    /// Applies the stored settings to the running app: appearance, auto contrast on open, sidecar switch and GPU budget. Called at
    /// launch and whenever Settings changes one of them.
    @MainActor
    public static func apply(defaults: UserDefaults = .standard, viewer: ViewerState? = nil,
                             appearance applyAppearance: Bool = true) {
        let viewer = viewer ?? ViewerState.shared
        if applyAppearance {
            let appearance = AppAppearance(rawValue: defaults.string(forKey: appearanceKey) ?? "") ?? .system
            NSApplication.shared.appearance = appearance.nsAppearance
        }
        viewer.autoContrastOnOpen = defaults.object(forKey: autoContrastOnOpenKey) as? Bool ?? defaultAutoContrastOnOpen
        viewer.sidecarEnabled = defaults.object(forKey: sidecarEnabledKey) as? Bool ?? true
        let megabytes = budgetMB(defaults)
        let service = viewer.renderService
        Task { await service.setTextureBudget(megabytes * 1024 * 1024) }
    }

    static func budgetMB(_ defaults: UserDefaults) -> Int {
        let stored = defaults.integer(forKey: gpuBudgetKey)
        return gpuBudgetChoices.contains(stored) ? stored : defaultGPUBudgetMB
    }

    /// "http://127.0.0.1:7421/mcp" (never `localhost`: the server binds IPv4 loopback only).
    public static func endpoint(port: Int) -> String { MCPController.endpoint(port: port) }

    /// The stored MCP port if valid, else the default; the server reads the port only through this.
    public static func mcpPort(_ stored: Int) -> Int { MCPController.validatedPort(stored) }

    /// Valid listening ports for the MCP server (unprivileged).
    public static func isValidPort(_ port: Int) -> Bool { MCPController.isValidPort(port) }

    /// The stdio bridge (inside the app bundle: Contents/MacOS/odak-mcp).
    public static var bridgePath: String { MCPController.bridgePath }

    /// The clients with a snippet box in Settings ▸ Agents (the endpoint row covers the generic case).
    public static let snippetClients: [MCPController.ClientKind] = [.claudeCode, .claudeDesktop, .cursor, .codex]

    /// The ready-made client snippets of Settings ▸ Agents.
    public static func snippets(port: Int, bridgePath: String = AppSettings.bridgePath) -> [Snippet] {
        snippetClients.map { client in
            Snippet(client: client.displayName,
                    text: MCPController.configSnippet(for: client, port: port, bridgePath: bridgePath))
        }
    }

    public struct Snippet: Equatable, Sendable, Identifiable {
        public let client: String
        public let text: String
        public var id: String { client }
    }
}
