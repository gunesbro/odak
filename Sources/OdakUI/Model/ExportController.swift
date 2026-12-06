import Foundation
import os
import LIFKit
import LIFRender
import OdakCore

/// What an export produced.
public struct ExportOutcome: Equatable, Sendable {
    public var written: [URL]
    /// Targets left alone because they existed and the policy was Skip.
    public var skipped: Int
}

/// Moves freshly exported files from a staging folder to their final names, applying the conflict policy.
/// File IO only; runs off the main actor. Tested without a GPU.
enum ExportPlacement {
    /// Longest file name (with extension) most file systems accept, in UTF-8 bytes.
    static let maxNameBytes = 255

    /// `produced[i]` goes to `folder/names[i].ext`, resolved with `policy`. Replace swaps the file in with
    /// `replaceItemAt`, so the old file survives a failed replacement; Skip leaves it and drops the new one.
    static func place(_ produced: [URL], names: [String], fileExtension ext: String, in folder: URL,
                      policy: ConflictPolicy, fileManager: FileManager = .default) throws -> ExportOutcome {
        var outcome = ExportOutcome(written: [], skipped: 0)
        for (source, name) in zip(produced, names) {
            try Task.checkCancellation()
            let wanted = folder.appendingPathComponent(name).appendingPathExtension(ext)
            guard let target = resolveConflict(wanted, policy: policy, fileManager: fileManager) else {
                outcome.skipped += 1
                try? fileManager.removeItem(at: source)
                continue
            }
            if fileManager.fileExists(atPath: target.path) {
                let result = try fileManager.replaceItemAt(target, withItemAt: source)
                outcome.written.append(result ?? target)
            } else {
                try fileManager.moveItem(at: source, to: target)
                outcome.written.append(target)
            }
        }
        return outcome
    }

    /// True when every target exists (Skip then has nothing to do).
    static func allExist(_ names: [String], fileExtension ext: String, in folder: URL,
                         fileManager: FileManager = .default) -> Bool {
        names.allSatisfy {
            fileManager.fileExists(atPath: folder.appendingPathComponent($0).appendingPathExtension(ext).path)
        }
    }

    /// The final names (without extension), one per output file in the order `OpenDocument.export` returns
    /// them: one composite file, or one per visible channel. For separate channels a template without
    /// `{channel}` gets "_<channel>" appended to every name. Each name plus "." and `ext` fits in 255 UTF-8
    /// bytes: the series part is shortened first, the rest is kept.
    static func names(template: NamingTemplate, series: String, channels: [String], separate: Bool,
                      mode: String, date: Date, fileExtension ext: String) -> [String] {
        let limit = maxNameBytes - 1 - ext.utf8.count
        let hasChannelToken = template.pattern.contains("{channel}")
        func build(_ series: String, _ channel: String?) -> String {
            if let channel, !hasChannelToken {
                return template.expand(series: series, channel: nil, mode: mode, date: date) + "_"
                    + NamingTemplate.sanitize(channel)
            }
            return template.expand(series: series, channel: channel, mode: mode, date: date)
        }
        func fitted(_ channel: String?) -> String {
            var s = series
            var name = build(s, channel)
            while name.utf8.count > limit, !s.isEmpty {
                s.removeLast()
                name = build(s, channel)
            }
            while name.utf8.count > limit { name.removeLast() }   // an overlong literal pattern
            return name
        }
        guard separate else { return [fitted(nil)] }
        var used = Set<String>()
        return channels.enumerated().map { i, channel in
            var name = fitted(channel)
            if used.contains(name) {
                var numbered = name + "_\(i + 1)"
                while numbered.utf8.count > limit { numbered.removeFirst() }
                name = numbered
            }
            used.insert(name)
            return name
        }
    }
}

/// Thrown when the destination folder does not exist any more.
private struct ExportFolderMissing: Error {}

/// The destination and the default folder with symbolic links resolved (by the pre-flight, off the main actor).
struct ResolvedFolders: Sendable, Equatable {
    let folder: String
    let defaultFolder: String
}

/// What the export's pre-flight found: the staging folder (nil when Skip has nothing to do) and the paths.
private struct Preflight: Sendable {
    let staging: URL?
    let paths: ResolvedFolders
}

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
    public func export(_ document: OpenDocument, preferences: ExportPreferences,
                       destination: ExportDestination, date: Date = Date()) async -> ExportOutcome? {
        guard !isExporting else {
            failure = .exportRunning
            return nil
        }
        // Everything the export needs, taken before the first suspension.
        let snapshot = document.exportSnapshot()
        let visible = snapshot.visibleChannels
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
        let names = ExportPlacement.names(
            template: preferences.template, series: snapshot.seriesName,
            channels: visible.map { ViewerFormat.fileChannelName($0) },
            separate: preferences.separateChannels,
            mode: NamingTemplate.mode(maxProjection: snapshot.projection == .max, z: snapshot.z, depth: snapshot.depth),
            date: date, fileExtension: ext)
        let policy = preferences.conflict
        let options = preferences.options

        do {
            // Checks and staging off the main actor (a network volume can stall). A missing folder is not
            // re-created: the destination was moved or deleted. Staging sits next to the targets (same volume,
            // so placing is a rename and a half-written file never carries a real name).
            let preflight = try await Self.detached { () throws -> Preflight in
                let fm = FileManager.default
                var isDirectory: ObjCBool = false
                if createIfMissing, !fm.fileExists(atPath: folder.path) {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    throw ExportFolderMissing()
                }
                // Symbolic links are resolved here, once, so the recents and the default-folder comparison
                // see one spelling per folder (/var and /private/var are the same folder).
                let paths = ResolvedFolders(folder: DestinationMenuModel.resolved(folder.path),
                                            defaultFolder: DestinationMenuModel.resolved(defaultFolder.path))
                if policy == .skip, ExportPlacement.allExist(names, fileExtension: ext, in: folder) {
                    return Preflight(staging: nil, paths: paths)
                }
                let staging = folder.appendingPathComponent(".odak-export-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                return Preflight(staging: staging, paths: paths)
            }
            guard let staging = preflight.staging else {
                remember(preferences, destination, preflight.paths)
                return ExportOutcome(written: [], skipped: names.count)
            }
            defer { Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staging) } }
            let base = staging.appendingPathComponent("export").appendingPathExtension(ext)
            let produced = try await document.export(snapshot, to: base, options: options)
            let outcome = try await Self.detached {
                try ExportPlacement.place(produced, names: names, fileExtension: ext, in: folder, policy: policy)
            }
            remember(preferences, destination, preflight.paths)
            return outcome
        } catch is CancellationError {
            return nil
        } catch is ExportFolderMissing {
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
        if paths.folder == paths.defaultFolder {
            store.lastDestination = .defaultFolder
            return
        }
        store.lastDestination = .folder(paths.folder)
        var menu = store.menu
        menu.note(paths.folder)
        store.menu = menu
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

    private static func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: body).value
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
