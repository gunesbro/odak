import Foundation
import LIFKit
import LIFRender

// The non-UI half of an export, shared by the export sheet (`OdakUI.ExportController`) and MCP `export_image`
// (`ViewerMCPHost`): file names, the pre-flight and staging folder, the export itself and the atomic placement
// under the conflict policy. Moved here from OdakUI unchanged (Task 11) so both callers run the same path.

/// What an export produced.
public struct ExportOutcome: Equatable, Sendable {
    public var written: [URL]
    /// Targets left alone because they existed and the policy was Skip.
    public var skipped: Int

    public init(written: [URL], skipped: Int) {
        self.written = written
        self.skipped = skipped
    }
}

/// Lexical and resolved spellings of folder paths (one spelling per folder for the recents).
public enum FolderPath {
    /// Lexical only, never the file system (safe on the main actor; a folder may be on a slow or unmounted
    /// volume): expands `~`, drops empty and `.` components, applies `..`, removes a trailing slash.
    public static func normalize(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/")
        var parts: [Substring] = []
        for part in expanded.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty, parts.last != ".." { parts.removeLast() } else if !absolute { parts.append(part) }
            default: parts.append(part)
            }
        }
        let joined = parts.joined(separator: "/")
        if absolute { return "/" + joined }
        return joined.isEmpty ? "." : joined
    }

    /// `path` with symbolic links resolved (and a leading `/private` stripped where macOS does), then
    /// normalised. Touches the file system: call it off the main actor.
    public static func resolved(_ path: String) -> String {
        normalize(URL(fileURLWithPath: normalize(path), isDirectory: true).resolvingSymlinksInPath().path)
    }
}

/// Moves freshly exported files from a staging folder to their final names, applying the conflict policy.
/// File IO only; runs off the main actor. Tested without a GPU.
public enum ExportPlacement {
    /// Longest file name (with extension) most file systems accept, in UTF-8 bytes.
    public static let maxNameBytes = 255

    /// A channel's name in export file names and the `{channel}` token: always "Ch1", so file names do not
    /// depend on the UI language.
    public static func fileChannelName(_ index: Int) -> String { "Ch\(index + 1)" }

    /// What a "Panel (as shown)" export adds to its file name, in place of a channel ("…_panel.png").
    public static let panelFileSuffix = "panel"

    /// `produced[i]` goes to `folder/names[i].ext`, resolved with `policy`. Replace swaps the file in with
    /// `replaceItemAt`, so the old file survives a failed replacement. Add number and Skip move with an exclusive
    /// rename (`RENAME_EXCL`), so a file that appears meanwhile (another export placing at the same time) is never
    /// overwritten: Add number then takes the next number, Skip leaves it and drops the new one. On volumes without
    /// exclusive renames, an existence check and a move stand in (a small race remains there). Any directory entry
    /// counts as taken, a dangling symbolic link included. `onPlaced` hears of each file as it lands, so a caller
    /// knows what was placed even when a later file fails or the task is cancelled.
    public static func place(_ produced: [URL], names: [String], fileExtension ext: String, in folder: URL,
                             policy: ConflictPolicy, fileManager: FileManager = .default,
                             onPlaced: ((URL) -> Void)? = nil,
                             rename: (String, String) -> Int32 = ExportPlacement.exclusiveRename) throws -> ExportOutcome {
        HeavyWorkProbe.note("place")
        var outcome = ExportOutcome(written: [], skipped: 0)
        for (source, name) in zip(produced, names) {
            let wanted = folder.appendingPathComponent(name).appendingPathExtension(ext)
            var placed: URL?
            var attempts = 0
            while true {
                try Task.checkCancellation()
                attempts += 1
                guard attempts <= 10_000 else { throw CocoaError(.fileWriteFileExists) }
                guard let target = resolveConflict(wanted, policy: policy, fileManager: fileManager) else {
                    outcome.skipped += 1
                    try? fileManager.removeItem(at: source)
                    break
                }
                if policy == .replace, entryExists(target) {
                    placed = try fileManager.replaceItemAt(target, withItemAt: source) ?? target
                    break
                }
                let code = rename(source.path, target.path)
                if code == 0 {
                    placed = target
                    break
                }
                if code == ENOTSUP || code == ENOSYS || code == EINVAL {
                    // No exclusive rename on this volume: check, then move.
                    if entryExists(target) { continue }
                    try fileManager.moveItem(at: source, to: target)
                    placed = target
                    break
                }
                // Taken since it was resolved: resolve again (the next number, Skip, or Replace swapping it).
                guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            }
            if let placed {
                outcome.written.append(placed)
                onPlaced?(placed)
            }
        }
        return outcome
    }

    /// `renamex_np(RENAME_EXCL)`: 0, or the `errno` of the failure.
    public static func exclusiveRename(_ from: String, _ to: String) -> Int32 {
        renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }

    /// True when every target exists (Skip then has nothing to do).
    public static func allExist(_ names: [String], fileExtension ext: String, in folder: URL,
                                fileManager: FileManager = .default) -> Bool {
        names.allSatisfy {
            fileManager.fileExists(atPath: folder.appendingPathComponent($0).appendingPathExtension(ext).path)
        }
    }

    /// The final names (without extension), one per output file in the order `OpenDocument.export` returns
    /// them: one composite file, or one per visible channel. For separate channels a template without
    /// `{channel}` gets "_<channel>" appended to every name. Each name plus "." and `ext` fits in 255 UTF-8
    /// bytes: the series part is shortened first, the rest is kept.
    public static func names(template: NamingTemplate, series: String, channels: [String], separate: Bool,
                             panel: Bool = false, mode: String, date: Date, fileExtension ext: String) -> [String] {
        if panel, !separate {
            // One montage: named like one channel file whose channel is "panel" ("{series}_z03_panel").
            return names(template: template, series: series, channels: [panelFileSuffix], separate: true, mode: mode,
                         date: date, fileExtension: ext)
        }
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

    /// The names for exporting `snapshot`: its series name, visible channels and mode (`{mode}` from its
    /// projection and Z). The export sheet and MCP `export_image` both name files with this.
    public static func names(for snapshot: ExportSnapshot, template: NamingTemplate, separate: Bool,
                             panel: Bool = false, date: Date, fileExtension ext: String) -> [String] {
        names(template: template, series: snapshot.seriesName,
              channels: snapshot.visibleChannels.map(fileChannelName),
              separate: separate, panel: panel,
              mode: NamingTemplate.mode(maxProjection: snapshot.projection == .max, z: snapshot.z,
                                        depth: snapshot.depth),
              date: date, fileExtension: ext)
    }
}

/// The destination and the default folder with symbolic links resolved (by the pre-flight, off the main actor).
public struct ResolvedFolders: Sendable, Equatable {
    public let folder: String
    public let defaultFolder: String

    public init(folder: String, defaultFolder: String) {
        self.folder = folder
        self.defaultFolder = defaultFolder
    }
}

/// Everything an export needs besides the document and its snapshot.
public struct ExportPlan: Sendable {
    /// Where the files go.
    public var folder: URL
    /// One name (without extension) per output file, from `ExportPlacement.names`.
    public var names: [String]
    public var fileExtension: String
    public var policy: ConflictPolicy
    public var options: ExportOptions
    /// Create `folder` when it is missing (only the fallback default folder); any other missing folder fails
    /// with `ExportRunError.folderMissing`.
    public var createFolderIfMissing: Bool
    /// Hears of each file as it is placed (batch export keeps a series' files when a later one fails).
    var onPlaced: (@Sendable (URL) -> Void)?
    /// The default folder, resolved with the destination for the recents rule ("the default folder takes no
    /// recent slot").
    public var defaultFolder: URL

    public init(folder: URL, names: [String], fileExtension: String, policy: ConflictPolicy, options: ExportOptions,
                createFolderIfMissing: Bool = false, defaultFolder: URL? = nil) {
        self.folder = folder
        self.names = names
        self.fileExtension = fileExtension
        self.policy = policy
        self.options = options
        self.createFolderIfMissing = createFolderIfMissing
        self.defaultFolder = defaultFolder ?? folder
    }
}

public enum ExportRunError: Error, Equatable, Sendable {
    /// The destination folder does not exist (or is not a folder).
    case folderMissing(URL)
}

/// What `ExportRunner.run` did.
public struct ExportRunResult: Sendable, Equatable {
    public var outcome: ExportOutcome
    public var paths: ResolvedFolders
}

/// Runs one export: pre-flight and staging off the main actor, `OpenDocument.export` (GPU work in the render
/// actor, encoding and IO detached), then the placement under the conflict policy. The caller freezes the view
/// with `exportSnapshot()` and derives the names from that snapshot.
public enum ExportRunner {
    public static func run(_ document: OpenDocument, snapshot: ExportSnapshot,
                           plan: ExportPlan) async throws -> ExportRunResult {
        let options = plan.options
        return try await run(plan: plan) { base in try await document.export(snapshot, to: base, options: options) }
    }

    /// The same export without a document (batch export): `snapshot` is rendered in `service`, the shared
    /// render actor.
    static func run(service: RenderService, snapshot: ExportSnapshot, plan: ExportPlan) async throws -> ExportRunResult {
        let options = plan.options
        let request = snapshot.request
        return try await run(plan: plan) { base in
            try await OpenDocument.export(request, service: service, to: base, options: options)
        }
    }

    /// Pre-flight, staging, `produce` (writes the files for a base URL inside the staging folder and returns
    /// them), placement. The staging folder is removed afterwards whatever happens (success, failure or
    /// cancellation), so a half-written file never appears under a final name. Staging folders are registered
    /// with `ExportStaging` (removed on quit; stale left-overs are swept by the next export into the folder).
    static func run(plan: ExportPlan, staging registry: ExportStaging = .shared,
                    produce: @Sendable (URL) async throws -> [URL]) async throws -> ExportRunResult {
        try registry.beginRun()
        defer { registry.endRun() }
        let folder = plan.folder
        let defaultFolder = plan.defaultFolder
        let names = plan.names
        let ext = plan.fileExtension
        let policy = plan.policy
        let createIfMissing = plan.createFolderIfMissing
        let onPlaced = plan.onPlaced
        // Checks and staging off the main actor (a network volume can stall). A missing folder is not
        // re-created: the destination was moved or deleted. Staging sits next to the targets (same volume,
        // so placing is a rename and a half-written file never carries a real name).
        let preflight = try await detached { () throws -> (staging: URL?, paths: ResolvedFolders) in
            let fm = FileManager.default
            var isDirectory: ObjCBool = false
            if createIfMissing, !fm.fileExists(atPath: folder.path) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ExportRunError.folderMissing(folder)
            }
            // Symbolic links are resolved here, once, so the recents and the default-folder comparison
            // see one spelling per folder (/var and /private/var are the same folder).
            let paths = ResolvedFolders(folder: FolderPath.resolved(folder.path),
                                        defaultFolder: FolderPath.resolved(defaultFolder.path))
            if policy == .skip, ExportPlacement.allExist(names, fileExtension: ext, in: folder) {
                return (nil, paths)
            }
            return (try registry.create(in: folder), paths)
        }
        guard let staging = preflight.staging else {
            return ExportRunResult(outcome: ExportOutcome(written: [], skipped: names.count), paths: preflight.paths)
        }
        let base = staging.appendingPathComponent("export").appendingPathExtension(ext)
        let outcome: Result<ExportOutcome, Error>
        do {
            let produced = try await produce(base)
            outcome = .success(try await detached {
                try ExportPlacement.place(produced, names: names, fileExtension: ext, in: folder, policy: policy,
                                          onPlaced: onPlaced)
            })
        } catch {
            outcome = .failure(error)
        }
        // The staging folder is gone before this returns (also when cancelled: the detached removal is not), so a
        // finished export or batch never leaves one behind for a moment.
        await Task.detached(priority: .utility) { registry.remove(staging) }.value
        return ExportRunResult(outcome: try outcome.get(), paths: preflight.paths)
    }

    private static func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: body).value
    }
}
