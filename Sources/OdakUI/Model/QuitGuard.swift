import AppKit
import OdakCore

/// Quitting while an export or a batch job runs (the app delegate's `applicationShouldTerminate`).
@MainActor
public enum QuitGuard {
    /// Asks whether to quit and cancel the running exports. True: quit anyway.
    public static func confirmQuitDuringExport(l10n: L10n) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n["Export in progress"]
        alert.informativeText = l10n["Quitting cancels it. Files that are not finished are not written."]
        alert.addButton(withTitle: l10n["Quit Anyway"])
        alert.addButton(withTitle: l10n["Cancel"])
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The reply for `applicationShouldTerminate`, after sidecars are flushed: quits at once when no export runs;
    /// otherwise asks, and on Quit Anyway cancels the exports, removes their staging folders (bounded wait, off
    /// the main actor) and then lets the app terminate.
    /// Asks whether to quit and stop a running batch analysis. True: quit anyway.
    public static func confirmQuitDuringAnalysis(l10n: L10n) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n["Batch analysis in progress"]
        alert.informativeText = l10n["Quitting stops it. Series already analysed are saved; the others are not analysed."]
        alert.addButton(withTitle: l10n["Quit Anyway"])
        alert.addButton(withTitle: l10n["Cancel"])
        return alert.runModal() == .alertFirstButtonReturn
    }

    public static func terminateReply(_ app: NSApplication, viewer: ViewerState,
                                      l10n: L10n) -> NSApplication.TerminateReply {
        guard viewer.exportsInProgress else {
            // A batch analysis would be dropped silently: its finished series are saved, the rest is not run.
            let analysing = viewer.jobs.analysisJobs.contains { !$0.isFinished }
            guard analysing, !confirmQuitDuringAnalysis(l10n: l10n) else { return .terminateNow }
            return .terminateCancel
        }
        guard confirmQuitDuringExport(l10n: l10n) else { return .terminateCancel }
        Task { @MainActor in
            await viewer.cancelExportsForQuit()
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
