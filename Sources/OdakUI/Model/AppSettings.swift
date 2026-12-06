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
    /// Read by Task 14 (zero-friction open): apply auto contrast once to series without saved settings.
    public static let autoContrastOnOpenKey = "autoContrastOnOpen"
    public static let sidecarEnabledKey = "sidecarEnabled"
    public static let gpuBudgetKey = "gpuBudgetMB"
    public static let mcpEnabledKey = "mcp.enabled"
    public static let mcpPortKey = "mcp.port"

    public static let gpuBudgetChoices = [256, 512, 1024, 2048]
    public static let defaultGPUBudgetMB = RenderService.defaultTextureBudgetBytes / (1024 * 1024)
    public static let defaultMCPPort = 7421

    /// Applies the stored settings to the running app: appearance, sidecar switch and GPU budget. Called at
    /// launch and whenever Settings changes one of them.
    @MainActor
    public static func apply(defaults: UserDefaults = .standard, viewer: ViewerState? = nil,
                             appearance applyAppearance: Bool = true) {
        let viewer = viewer ?? ViewerState.shared
        if applyAppearance {
            let appearance = AppAppearance(rawValue: defaults.string(forKey: appearanceKey) ?? "") ?? .system
            NSApplication.shared.appearance = appearance.nsAppearance
        }
        viewer.sidecarEnabled = defaults.object(forKey: sidecarEnabledKey) as? Bool ?? true
        let megabytes = budgetMB(defaults)
        let service = viewer.renderService
        Task { await service.setTextureBudget(megabytes * 1024 * 1024) }
    }

    static func budgetMB(_ defaults: UserDefaults) -> Int {
        let stored = defaults.integer(forKey: gpuBudgetKey)
        return gpuBudgetChoices.contains(stored) ? stored : defaultGPUBudgetMB
    }

    /// "http://127.0.0.1:7421/mcp".
    public static func endpoint(port: Int) -> String { "http://127.0.0.1:\(port)/mcp" }

    /// The stored MCP port if valid, else the default. TODO(Task 12): the server must read the port through
    /// this, never the raw value.
    public static func mcpPort(_ stored: Int) -> Int { isValidPort(stored) ? stored : defaultMCPPort }

    /// Valid listening ports for the MCP server (unprivileged).
    public static func isValidPort(_ port: Int) -> Bool { (1024...65535).contains(port) }

    /// The stdio bridge next to the running executable (inside the app bundle: Contents/MacOS/odak-mcp).
    public static var bridgePath: String {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: "/Applications/Odak.app/Contents/MacOS/Odak")
        return executable.deletingLastPathComponent().appendingPathComponent("odak-mcp").path
    }

    /// The ready-made client snippets of Settings ▸ Agents.
    public static func snippets(port: Int, bridgePath: String = AppSettings.bridgePath) -> [Snippet] {
        let url = endpoint(port: port)
        return [
            Snippet(client: "Claude Code", text: "claude mcp add --transport http odak \(url)"),
            Snippet(client: "Claude Desktop", text: "\"odak\": { \"command\": \"\(bridgePath)\" }"),
            Snippet(client: "Cursor / Codex", text: "\"odak\": { \"url\": \"\(url)\" }"),
        ]
    }

    public struct Snippet: Equatable, Sendable, Identifiable {
        public let client: String
        public let text: String
        public var id: String { client }
    }
}
