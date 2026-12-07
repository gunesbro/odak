import Foundation
import os
import LIFKit
import LIFRender
import OdakCore

// `ExportOutcome`, `ExportPlacement`, `ResolvedFolders` and the pre-flight, staging and placement
// (`ExportRunner`) live in OdakCore, shared with MCP `export_image`.

/// Runs exports for one window and remembers the last choices for ⌘E. The sheet and the inspector's Export
/// tab observe it (only `isExporting` and `failure` change, and only around an export).
@MainActor
public final class ExportController: ObservableObject {
    @Published public private(set) var isExporting = false
    @Published public var failure: UserFacingError?

    public let store: ExportSettingsStore

    public init(store: ExportSettingsStore = ExportSettingsStore()) {
        self.store = store
    }

    /// True once something was exported (⌘E has settings to repeat).
    public var canExportAgain: Bool { store.lastPreferences != nil }

    /// Why a view cannot be exported with `preferences`; nil when it can.
    public nonisolated static func blocker(visibleChannels: Int, maxProjection: Bool,
                                           _ preferences: ExportPreferences) -> UserFacingError? {
        if visibleChannels == 0 { return .noVisibleChannels }
        if preferences.kind == .raw, maxProjection { return .rawNeedsSlice }
        return nil
    }

    public static func blocker(_ document: OpenDocument, _ preferences: ExportPreferences) -> UserFacingError? {
        blocker(visibleChannels: document.currentSettings.filter(\.visible).count,
                maxProjection: document.projection == .max, preferences)
    }

    /// The blocker worded for people.
    public static func blocker(_ document: OpenDocument, _ preferences: ExportPreferences, l10n: L10n) -> String? {
        blocker(document, preferences)?.message(l10n)
    }

    /// Exports the current view of `document`; on success remembers `preferences` as the last used, `destination`
    /// as the last destination, and a `.folder` among the recents. Never changes the default folder.
    /// Returns nil when refused (blocked, or another export running), on failure (`failure` says why) or when
    /// cancelled. The view is frozen synchronously at the call, and the file names come from that snapshot.
    @discardableResult
    /// `panel`: the look of a "Panel (as shown)" export (nil: the document's split view, English labels); its
    /// labels follow `preferences.panelLabels`.
    public func export(_ document: OpenDocument, preferences: ExportPreferences,
                       destination: ExportDestination, date: Date = Date(),
                       panel: PanelStyle? = nil) async -> ExportOutcome? {
        guard !isExporting else {
            failure = .exportRunning
            return nil
        }
        // Everything the export needs, taken before the first suspension.
        let snapshot = document.exportSnapshot()
        let visible = snapshot.visibleChannels
        var options = preferences.options
        if options.channels == .panel {
            options.panel = panel ?? document.panelStyle()
            options.panel.labels = preferences.panelLabels
        }
        if let blocked = Self.blocker(visibleChannels: visible.count, maxProjection: snapshot.projection == .max,
                                      preferences) {
            failure = blocked
            return nil
        }
        isExporting = true
        failure = nil
        defer { isExporting = false }

        let folder = store.folderURL(destination, lifURL: document.file.url)
        // The fallback default folder (~/Pictures/Odak Exports) is created on first use; any other missing
        // folder is an error.
        let defaultFolder = store.defaultFolder
        let createIfMissing = store.defaultFolderIsFallback
            && DestinationMenuModel.normalize(folder.path) == DestinationMenuModel.normalize(defaultFolder.path)
        let ext = preferences.fileExtension
        let names = ExportPlacement.names(for: snapshot, template: preferences.template,
                                          separate: preferences.separateChannels,
                                          panel: preferences.exportsPanel, date: date, fileExtension: ext)
        let plan = ExportPlan(folder: folder, names: names, fileExtension: ext, policy: preferences.conflict,
                              options: options, createFolderIfMissing: createIfMissing,
                              defaultFolder: defaultFolder)
        do {
            let result = try await ExportRunner.run(document, snapshot: snapshot, plan: plan)
            remember(preferences, destination, result.paths)
            return result.outcome
        } catch is CancellationError {
            return nil
        } catch ExportRunError.folderMissing(_) {
            failure = .cannotWriteFolder
            forget(destination)
            return nil
        } catch {
            Logger.ui.error("Export failed: \(String(describing: error), privacy: .public)")
            failure = UserFacingError(exportError: error)
            return nil
        }
    }

    /// The only writer of the last used choices and the last destination: called after a successful export.
    /// A `.folder` is remembered by its resolved path; one that is the default folder counts as the default and
    /// takes no recent slot.
    private func remember(_ preferences: ExportPreferences, _ destination: ExportDestination, _ paths: ResolvedFolders) {
        store.saveLastUsed(preferences)
        guard case .folder = destination else {
            store.lastDestination = destination
            return
        }
        store.lastDestination = store.noteExportFolder(paths) ? .folder(paths.folder) : .defaultFolder
    }

    /// A recent folder that no longer exists leaves the recents and stops being the last destination (the
    /// default folder takes its place). A missing default folder is only reported: Settings owns it.
    private func forget(_ destination: ExportDestination) {
        guard case .folder(let path) = destination else { return }
        var menu = store.menu
        menu.remove(path)
        store.menu = menu
        if case .folder(let last) = store.lastDestination,
           DestinationMenuModel.normalize(last) == DestinationMenuModel.normalize(path) {
            store.lastDestination = .defaultFolder
        }
    }
}

extension UserFacingError {
    /// Export errors: write failures name the folder problem instead of a reading problem.
    init(exportError error: any Error) {
        if let cocoa = error as? CocoaError {
            switch cocoa.code {
            case .fileWriteNoPermission, .fileWriteVolumeReadOnly: self = .cannotWriteFolder; return
            case .fileWriteOutOfSpace: self = .diskFull; return
            case .fileNoSuchFile, .fileWriteInvalidFileName: self = .cannotWriteFolder; return
            default: break
            }
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EACCES) || ns.code == Int(EPERM) || ns.code == Int(EROFS) {
            self = .cannotWriteFolder
            return
        }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) {
            self = .diskFull
            return
        }
        let general = UserFacingError(error)
        self = general == .unknown ? .saveFailed : general
    }
}
