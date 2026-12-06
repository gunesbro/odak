import SwiftUI
import AppKit
import OdakCore
import OdakUI

/// Odak: one window per .lif file (the macOS document-window model; the system's window tabbing merges
/// windows into tabs when the user prefers tabs). The views live in OdakUI so they can be tested.
@main
struct OdakApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Settings ▸ General ▸ Language. Changing it re-renders without a relaunch.
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system

    var body: some Scene {
        let l10n = L10n(language)
        WindowGroup(id: "viewer", for: URL.self) { $url in
            MainWindow(fileURL: $url)
                .localized(l10n)
        }
        .defaultSize(width: 1440, height: 900)
        .commands { OdakCommands(l10n: l10n) }

        Settings {
            SettingsView(store: .shared)
                .localized(l10n)
        }
    }
}

/// AppKit hooks SwiftUI does not cover: saving sidecars on quit and files opened from Finder or the Dock.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Applies the stored appearance, sidecar switch and GPU budget before the first window opens.
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.apply()
    }

    /// Display settings are saved with a 500 ms debounce; write anything pending before the process exits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ViewerState.shared.flushAllSidecarsNow()
        return .terminateNow
    }

    /// Files dropped on the Dock icon or opened from Finder (once the bundle declares the type, Task 13).
    func application(_ application: NSApplication, open urls: [URL]) {
        OpenCoordinator.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
