import SwiftUI
import AppKit
import OdakCore
import OdakUI
import LIFMCP

/// Odak: one window per .lif file (the macOS document-window model; the system's window tabbing merges
/// windows into tabs when the user prefers tabs). The views live in OdakUI so they can be tested.
/// Started by `OdakMain` (which handles `--self-check` first).
struct OdakApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Settings ▸ General ▸ Language. Changing it re-renders without a relaunch.
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system

    /// Runs before any window, restored or opened from Finder, can open a document: the stored auto contrast
    /// and sidecar switches must already be in effect then. The appearance follows in `applicationDidFinishLaunching`.
    @MainActor
    init() {
        AppSettings.registerDefaults()
        AppSettings.apply(appearance: false)
    }

    var body: some Scene {
        let l10n = L10n(language)
        WindowGroup(id: "viewer", for: URL.self) { $url in
            MainWindow(fileURL: $url)
                .localized(l10n)
        }
        .defaultSize(width: 1440, height: 900)
        // One 52-point bar (Main board, "Unified toolbar"); the toolbar's centred title replaces the window's.
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { OdakCommands(l10n: l10n) }

        // One results window for the app (all open documents' analysed series); Window ▸ Show Results (⌥⌘R)
        // opens it, so the scene's own Window menu item is removed.
        Window(l10n["Results"], id: ResultsCenter.windowID) {
            ResultsWindow()
                .localized(l10n)
        }
        .defaultSize(width: 1280, height: 820)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commandsRemoved()

        Settings {
            SettingsView(store: .shared)
                .localized(l10n)
        }
    }
}

/// AppKit hooks SwiftUI does not cover: saving sidecars on quit and files opened from Finder or the Dock.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Applies the stored settings again, now with the appearance (`OdakApp.init` applied the others), then
    /// starts the MCP server (Settings ▸ Agents) once the first window is on screen.
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.registerDefaults()
        AppSettings.apply()
        // Documents an agent opens and closes again before a window claims them never get a window.
        AppUIBridge.shared.observe(ViewerState.shared)
        let controller = MCPController.shared
        controller.hostFactory = {
            ViewerMCPHost(viewer: .shared, bridge: AppUIBridge.shared, exportSettings: ExportSettingsStore.shared)
        }
        // Off the launch path: the next main-queue turn comes after SwiftUI has put up the first window, and
        // the listener itself becomes ready on its own queue (`start()` returns at once).
        DispatchQueue.main.async {
            MainActor.assumeIsolated { controller.applySettings() }
        }
    }

    /// Display settings are saved with a 500 ms debounce; write anything pending before the process exits.
    /// Then, while an export or batch job runs, ask first; quitting anyway cancels it and removes its staging.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ViewerState.shared.flushAllSidecarsNow()
        let language = AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "")
        return QuitGuard.terminateReply(sender, viewer: .shared, l10n: L10n(language ?? .system))
    }

    /// Closes the MCP listener and its connections before the process exits.
    func applicationWillTerminate(_ notification: Notification) {
        MCPController.shared.stop()
        WindowModel.removeAllShareFolders()
    }

    /// Files dropped on the Dock icon or opened from Finder (once the bundle declares the type, Task 13).
    func application(_ application: NSApplication, open urls: [URL]) {
        OpenCoordinator.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
