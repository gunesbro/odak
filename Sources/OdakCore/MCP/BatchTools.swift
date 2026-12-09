import Foundation
import LIFKit
import LIFRender
import LIFMCP

// MCP `export_batch`, `get_job` and `cancel_job` (Task 17): batch export as a background job. Series indices are
// 0-based; job ids are opaque strings; runtime failures are English `isError` sentences, malformed arguments
// `MCPError`s.

extension ToolCatalog {
    static let seriesList: JSONValue = {
        let indices: JSONValue = .object(["type": .string("array"),
                                          "items": .object(["type": .string("integer"), "minimum": .int(0)])])
        let all: JSONValue = .object(["type": .string("string"), "enum": .array([.string("all")])])
        return .object([
            "description": .string("Series of the document to export: a list of 0-based indices (see list_series) "
                + "or \"all\" (every readable series). Default: \"all\", or none when files is given."),
            "anyOf": .array([indices, all]),
        ])
    }()

    static let pathList: JSONValue = .object([
        "type": .string("array"),
        "items": .object(["type": .string("string")]),
        "description": .string("Absolute paths of other .lif files or folders (searched for .lif files) whose "
            + "readable series are exported too."),
    ])

    public static let exportBatch = ToolSpec(
        name: "export_batch",
        description: "Export many series in the background, as the batch export sheet does, and return a job id at "
            + "once. Each series is rendered at full resolution with its own saved display settings (or the current "
            + "series' settings with settings \"current\"); Z-stacks export their max projection, one slice or "
            + "every slice (z_mode); single planes export their plane. Files are named with template. At most two "
            + "series are exported at a time; a series that fails does not stop the others. Follow the job with "
            + "get_job and stop it with cancel_job.",
        inputSchema: object([
            "document": document,
            "series": seriesList,
            "files": pathList,
            "destination": string("Absolute path of an existing folder for the files."),
            "template": string("File name template without extension. Tokens: {series}, {channel}, {mode} (MIP, z03 "
                + "or nothing for single planes), {date}. Default: the app's template, normally \"{series}_{mode}\"."),
            "z_mode": string("How Z-stacks are exported: \"max_projection\", \"current_slice\" (the slice shown for "
                + "the series on screen, the middle slice otherwise) or \"every_slice\" (one file per slice).",
                enum: ["max_projection", "current_slice", "every_slice"], default: "max_projection"),
            "settings": string("\"own\": each series' saved display settings (as set in Odak, else defaults). "
                + "\"current\": the current series' settings for all, matched by channel index; series with another "
                + "channel count use defaults for the unmatched channels and are flagged.",
                enum: ["own", "current"], default: "own"),
            "format": string("\"jpeg\", \"png\" and \"tiff\" (8-bit) are rendered; \"tiff_raw\" writes native samples "
                + "without display settings (needs z_mode \"current_slice\" or \"every_slice\").",
                enum: ["jpeg", "png", "tiff", "tiff_raw"], default: "jpeg"),
            "quality": integer("JPEG quality, 1–100.", minimum: 1, maximum: 100, default: 90),
            "scale_bar": boolean("Draw a scale bar (rendered formats only).", default: true),
            "channels": string("\"composite\" writes one image per series; \"separate\" one file per visible channel; "
                + "\"panel\" one montage of the channel tiles and the merge (labels, scale bar on the last tile).",
                               enum: ["composite", "separate", "panel"], default: "composite"),
            "tint_separate": boolean("With channels \"separate\": tint each file with its channel colour.",
                                     default: false),
            "scale": integer("Resolution factor of rendered formats: 1 (native) or 2.", minimum: 1, maximum: 2,
                             default: 1),
            "embed_metadata": boolean("Write series name, objective, pixel size and channel names into the files.",
                                      default: true),
            "if_exists": string("When a target file exists: \"add_number\", \"replace\" or \"skip\".",
                                enum: ["add_number", "replace", "skip"], default: "add_number"),
        ], required: ["destination"]))

    public static let getJob = ToolSpec(
        name: "get_job",
        description: "The state of a job started with export_batch or analyze_batch: running, paused, finished or "
            + "cancelled; counts of queued, running, done, failed, skipped and cancelled series; and per series its "
            + "status and, for a failure, the reason. Export jobs list the files written; analysis jobs (\"kind\": "
            + "\"analysis\") give the overall progress (0–1), each running series' stage, each finished series' slice, "
            + "counts and warnings, and the totals (get_analysis gives a series' cells).",
        inputSchema: object([
            "job": string("The job id export_batch or analyze_batch returned."),
        ], required: ["job"]))

    public static let cancelJob = ToolSpec(
        name: "cancel_job",
        description: "Cancel a job. Export: queued series are not exported and running ones stop after the plane "
            + "they are writing (no half-written file is left); files already written stay complete and are listed "
            + "in files, also for a series stopped partway. Analysis: queued and running series are not analysed "
            + "(nothing of them is stored); finished series stay saved. Returns the job state.",
        inputSchema: object([
            "job": string("The job id export_batch or analyze_batch returned."),
        ], required: ["job"]))
}

extension ViewerMCPHost {
    static let batchCommands: [Command] = [
        Command(tool: ToolCatalog.exportBatch, title: "Export Series in Background",
                summary: "Export many series as a background job (export_batch)") { host, args in
            try await host.exportBatch(args)
        },
        Command(tool: ToolCatalog.getJob, title: "Get Export Job",
                summary: "Progress and results of a background export (get_job)") { host, args in
            try await host.getJob(args)
        },
        Command(tool: ToolCatalog.cancelJob, title: "Cancel Export Job",
                summary: "Stop a background export (cancel_job)") { host, args in
            try await host.cancelJob(args)
        },
    ]

    private enum SeriesSelection {
        case all
        case list([Int])
    }

    func exportBatch(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let selection = try Self.seriesSelection(args)
        let filePaths = try Self.stringList(args, "files")
        let destinationPath = try args.requiredString("destination")
        let pattern = try args.string("template")
        let zMode = try args.choice("z_mode", ["max_projection": BatchZMode.maxProjection,
                                               "current_slice": .currentSlice, "every_slice": .everySlice])
            ?? .maxProjection
        let useCurrent = try args.choice("settings", ["own": false, "current": true]) ?? false
        let (options, policy) = try Self.exportOptions(args)
        if options.format == .tiffRaw, zMode == .maxProjection {
            throw MCPError.invalidParams("export_batch: format \"tiff_raw\" exports Z planes, so z_mode must be "
                + "\"current_slice\" or \"every_slice\".")
        }

        // File system checks and header parsing off the main actor.
        let folder = try Self.absolute(destinationPath, what: "destination")
        try await Task.detached(priority: .userInitiated) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ToolFailure("The folder \(folder.path) doesn't exist. Give an existing folder as destination.")
            }
        }.value
        let extraURLs = try filePaths.map { try Self.absolute($0, what: "files") }
        let extra = try await Task.detached(priority: .userInitiated) { try Self.scanLIFs(extraURLs) }.value
        try Task.checkCancellation()

        let template = NamingTemplate(pattern: pattern ?? exportSettings?.exportNamingTemplate.pattern
                                      ?? NamingTemplate.defaultPattern)
        let (jobID, count) = try await MainActor.run { () throws -> (String, Int) in
            var items: [BatchItem] = []
            var seen = Set<String>()
            func add(_ url: URL, _ series: Int, _ name: String, slice: Int?) {
                let key = "\(url.standardizedFileURL.path)#\(series)"
                guard seen.insert(key).inserted else { return }
                items.append(BatchItem(file: url, series: series, seriesName: name, slice: slice))
            }
            var current: [ChannelSettings]?
            let wantsDocument = selection != nil || filePaths.isEmpty || useCurrent
            if wantsDocument {
                let doc = try resolve(id)
                let file = doc.file
                current = doc.currentSettings
                let indices: [Int]
                switch selection ?? (filePaths.isEmpty ? .all : .list([])) {
                case .all:
                    indices = file.series.indices.filter { file.unreadable[file.series[$0].id] == nil }
                case .list(let list):
                    for i in list where !file.series.indices.contains(i) {
                        throw ToolFailure("Series \(i) doesn't exist: this file has \(file.series.count) series "
                            + "(indices 0–\(file.series.count - 1)). Call list_series to see them.")
                    }
                    indices = list
                }
                for i in indices {
                    add(file.url, i, file.series[i].name, slice: i == doc.selectedSeries ? doc.z : nil)
                }
            }
            for scanned in extra {
                for (i, name) in scanned.series { add(scanned.url, i, name, slice: nil) }
            }
            guard !items.isEmpty else {
                throw ToolFailure("There is nothing to export: no readable series were selected. Check series and "
                    + "files (list_series shows which series are readable).")
            }
            let source: SettingsSource = useCurrent ? .applyCurrent(current ?? []) : .perSeries
            // "Panel (as shown)": the document's split view (Grayscale, Merge, Labels), as the batch sheet does.
            var jobOptions = options
            if options.channels == .panel, let doc = try? resolve(id) { jobOptions.panel = doc.panelStyle() }
            let spec = BatchJobSpec(items: items, options: jobOptions, settingsSource: source,
                                    destination: .folder(folder), template: template, conflict: policy,
                                    zMode: zMode, sessionSettings: viewer.sessionSettings())
            return (viewer.startBatch(spec).id, items.count)
        }
        let summary = "Started export job \(jobID): \(count) series to \(folder.path). Call get_job with "
            + "job \"\(jobID)\" to follow it."
        let json: JSONValue = ["job": .string(jobID), "items": .int(count), "state": "running"]
        return ToolResult(content: [.text(summary), .text(Self.text(json))])
    }

    func getJob(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.requiredString("job")
        if let result = await MainActor.run(body: { self.analysisJobResult(id, cancel: false) }) { return result }
        let job = try await self.job(args)
        let items = await job.items
        let state = await job.state
        let counts = BatchCounts(items)
        var summary = "Job \(job.id) is \(state.rawValue): \(counts.finished) of \(counts.total) series finished"
        if counts.failed > 0 { summary += ", \(counts.failed) failed" }
        summary += "; \(counts.files) file\(counts.files == 1 ? "" : "s") written."
        return ToolResult(content: [.text(summary), .text(Self.text(Self.jobJSON(job.id, state, items)))])
    }

    func cancelJob(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.requiredString("job")
        if let result = await MainActor.run(body: { self.analysisJobResult(id, cancel: true) }) { return result }
        let job = try await self.job(args)
        await job.cancel()
        let items = await job.items
        let state = await job.state
        let counts = BatchCounts(items)
        let summary = state == .cancelled
            ? "Job \(job.id) is cancelled: \(counts.done) series were exported before it stopped."
            : "Job \(job.id) had already \(state.rawValue); nothing was cancelled."
        return ToolResult(content: [.text(summary), .text(Self.text(Self.jobJSON(job.id, state, items)))])
    }

    // MARK: Helpers

    private func job(_ args: ToolArguments) async throws -> BatchExportJob {
        let id = try args.requiredString("job")
        let job = await MainActor.run { viewer.jobs.record(id: id)?.job }
        guard let job else {
            throw ToolFailure("There is no job with id \"\(id)\". Use the id export_batch or analyze_batch returned; "
                + "jobs of an earlier Odak session are gone.")
        }
        return job
    }

    static func jobJSON(_ id: String, _ state: BatchExportJob.State, _ items: [BatchItem]) -> JSONValue {
        let counts = BatchCounts(items)
        let entries: [JSONValue] = items.map { item in
            var o: [String: JSONValue] = [
                "file": .string(item.file.path),
                "series": .int(item.series),
                "name": .string(item.seriesName),
                "status": .string(statusName(item.status)),
                "files": .array(item.written.map { .string($0.path) }),
            ]
            if case .failed(let reason) = item.status { o["error"] = .string(reason) }
            if item.skippedFiles > 0 { o["skipped_files"] = .int(item.skippedFiles) }
            if let m = item.channelMismatch {
                o["warning"] = .string("This series has \(m.seriesChannels) channel\(m.seriesChannels == 1 ? "" : "s") "
                    + "and the applied settings \(m.sourceChannels); unmatched channels used default settings.")
            }
            return .object(o)
        }
        return [
            "job": .string(id),
            "kind": "export",
            "state": .string(state.rawValue),
            "total": .int(counts.total),
            "queued": .int(counts.queued),
            "running": .int(counts.running),
            "done": .int(counts.done),
            "failed": .int(counts.failed),
            "skipped": .int(counts.skipped),
            "cancelled": .int(counts.cancelled),
            "files": .int(counts.files),
            "items": .array(entries),
        ]
    }

    static func statusName(_ status: BatchItem.Status) -> String {
        switch status {
        case .queued: return "queued"
        case .running: return "running"
        case .done: return "done"
        case .failed: return "failed"
        case .skipped: return "skipped"
        case .cancelled: return "cancelled"
        }
    }

    private static func seriesSelection(_ args: ToolArguments) throws -> SeriesSelection? {
        guard let value = args.values["series"] else { return nil }
        if value.stringValue == "all" { return .all }
        guard let list = value.arrayValue else {
            throw MCPError.invalidParams("export_batch: \"series\" must be a list of series indices or \"all\".")
        }
        return .list(try list.map { entry in
            guard let i = entry.intValue, i >= 0 else {
                throw MCPError.invalidParams("export_batch: \"series\" must list integers from 0 (0-based indices).")
            }
            return i
        })
    }

    private static func stringList(_ args: ToolArguments, _ key: String) throws -> [String] {
        guard let value = args.values[key] else { return [] }
        guard let list = value.arrayValue else {
            throw MCPError.invalidParams("\(args.tool): \"\(key)\" must be a list of paths.")
        }
        return try list.map { entry in
            guard let s = entry.stringValue, !s.isEmpty else {
                throw MCPError.invalidParams("\(args.tool): \"\(key)\" must be a list of paths.")
            }
            return s
        }
    }

    private static func absolute(_ raw: String, what: String) throws -> URL {
        let path = (raw as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw ToolFailure("\(what) needs absolute paths, and \"\(raw)\" is relative. Give the full path.")
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    struct ScannedFile: Sendable {
        let url: URL
        /// Readable series: index and name.
        let series: [(Int, String)]
    }

    /// .lif files at `urls` (folders are searched, hidden files skipped), with their readable series. Parses
    /// headers only (memory-mapped). Off the main actor.
    static func scanLIFs(_ urls: [URL]) throws -> [ScannedFile] {
        let found = LIFFileScan.find(urls)
        if let url = found.missing.first {
            throw ToolFailure("No file or folder exists at \(url.path). Check the path.")
        }
        if let url = found.notLIF.first {
            throw ToolFailure("The file \(url.lastPathComponent) is not a .lif file. Odak exports Leica .lif files only.")
        }
        return try found.files.map { url in
            let file: LIFFile
            do {
                file = try LIFFile(url: url)
            } catch {
                throw ToolFailure("\(url.lastPathComponent) can't be read: \(ToolErrorText.sentence(for: error))")
            }
            let readable = file.series.indices.filter { file.unreadable[file.series[$0].id] == nil }
            return ScannedFile(url: url, series: readable.map { ($0, file.series[$0].name) })
        }
    }
}
