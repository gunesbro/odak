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
    /// `produced[i]` goes to `folder/names[i].ext`, resolved with `policy` (Replace removes the old file
    /// first; Skip leaves it and drops the new one).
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
            if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
            try fileManager.moveItem(at: source, to: target)
            outcome.written.append(target)
        }
        return outcome
    }

    /// The final names (without extension), one per output file in the order `OpenDocument.export` returns
    /// them: one composite file, or one per visible channel.
    static func names(template: NamingTemplate, series: String, channels: [String], separate: Bool,
                      mode: String, date: Date) -> [String] {
        if separate {
            var used = Set<String>()
            return channels.map { channel in
                var name = template.expand(series: series, channel: channel, mode: mode, date: date)
                // A template without {channel} would give every channel the same name: add it.
                if used.contains(name) {
                    name = template.expand(series: series, channel: nil, mode: mode, date: date) + "_" + channel
                }
                used.insert(name)
                return name
            }
        }
        return [template.expand(series: series, channel: nil, mode: mode, date: date)]
    }
}

/// Runs exports for one window and remembers the last choices for ⌘E. The sheet and the inspector's Export
/// tab observe it (only `isExporting` and `failure` change, and only around an export).
@MainActor
public final class ExportController: ObservableObject {
    @Published public private(set) var isExporting = false
    @Published public var failure: UserFacingError?

    public let store: ExportSettingsStore
    private var running: Task<ExportOutcome?, Never>?

    public init(store: ExportSettingsStore = ExportSettingsStore()) {
        self.store = store
    }

    /// True once something was exported (⌘E has settings to repeat).
    public var canExportAgain: Bool { store.lastPreferences != nil }

    /// Why `document` cannot be exported with `preferences` right now, worded for people; nil when it can.
    public static func blocker(_ document: OpenDocument, _ preferences: ExportPreferences, l10n: L10n) -> String? {
        if !document.currentSettings.contains(where: \.visible) {
            return l10n["Turn on at least one channel to export."]
        }
        if preferences.kind == .raw, document.projection == .max {
            return l10n["Raw data is exported per slice. Switch to Slice to export it."]
        }
        return nil
    }

    /// Exports the current view of `document`; remembers `preferences` and `destination` on success.
    /// Returns nil on failure (`failure` says why) or when cancelled.
    @discardableResult
    public func export(_ document: OpenDocument, preferences: ExportPreferences,
                       destination: ExportDestination, date: Date = Date()) async -> ExportOutcome? {
        guard !isExporting else { return nil }
        isExporting = true
        failure = nil
        defer { isExporting = false }

        let info = document.seriesInfo
        let folder = destination.folderURL(lifURL: document.file.url)
        let visible = document.currentSettings.indices.filter { document.currentSettings[$0].visible }
        let names = ExportPlacement.names(
            template: preferences.template, series: info.name,
            channels: visible.map { ViewerFormat.fileChannelName($0) },
            separate: preferences.separateChannels, mode: NamingTemplate.mode(
                maxProjection: document.projection == .max, z: document.z, depth: info.depth),
            date: date)
        let ext = preferences.fileExtension
        let policy = preferences.conflict
        let fm = FileManager.default

        // Skip with every target present: nothing to do, and no GPU work.
        if policy == .skip,
           names.allSatisfy({ fm.fileExists(atPath: folder.appendingPathComponent($0).appendingPathExtension(ext).path) }) {
            remember(preferences, destination)
            return ExportOutcome(written: [], skipped: names.count)
        }

        do {
            // Stage in a hidden folder next to the targets (same volume, so the final move is a rename and a
            // half-written file never carries a real name).
            let staging = folder.appendingPathComponent(".odak-export-\(UUID().uuidString)", isDirectory: true)
            try await Self.detached { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true) }
            defer { Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staging) } }
            let base = staging.appendingPathComponent("export").appendingPathExtension(ext)
            let produced = try await document.export(to: base, options: preferences.options)
            let outcome = try await Self.detached {
                try ExportPlacement.place(produced, names: names, fileExtension: ext, in: folder, policy: policy)
            }
            remember(preferences, destination)
            return outcome
        } catch is CancellationError {
            return nil
        } catch {
            Logger.ui.error("Export failed: \(String(describing: error), privacy: .public)")
            failure = UserFacingError(exportError: error)
            return nil
        }
    }

    private func remember(_ preferences: ExportPreferences, _ destination: ExportDestination) {
        store.save(preferences)
        store.destination = destination
        if case .folder(let path) = destination {
            var menu = store.menu
            menu.note(path)
            store.menu = menu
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
