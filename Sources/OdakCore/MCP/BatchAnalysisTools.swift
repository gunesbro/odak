import Foundation
import LIFKit
import LIFMCP
import LIFAnalysis

// MCP `analyze_batch` (v1.1 Task D4): puncta analysis of many series of a document as a background job, followed
// with `get_job` and stopped with `cancel_job` like `export_batch`. Each finished series' full result is read with
// `get_analysis`. 0-based series and slice indices; malformed arguments are `MCPError`s, runtime failures English
// `isError` sentences.

extension ToolCatalog {
    public static let analyzeBatch = ToolSpec(
        name: "analyze_batch",
        description: "Count LC3 puncta per cell in many series of a document in the background, as analyze_puncta "
            + "does for one, and return a job id at once. Each series is analysed on one slice chosen by slice; at "
            + "most two series run at a time; a series that can't be analysed (no nuclear channel, no nuclei found, "
            + "missing mRFP/GFP channel, unreadable) is reported in its item and the others go on. Every finished "
            + "series is saved and shown like an analysis made in the app. Follow the job with get_job (progress, "
            + "per-series counts and warnings), read each series' cells with get_analysis, stop it with cancel_job "
            + "(finished series stay saved). One document per call: to analyse several files, call it once per "
            + "document (batches over several files come in a later version). A series that already has an analysis "
            + "is analysed again by default (if_analysed \"reanalyse\"): cells edited or marked by hand are kept and "
            + "the puncta recounted inside them, and the old analysis can be restored with undo; \"skip\" leaves "
            + "such series as they are.",
        inputSchema: object([
            "document": document,
            "series": .object([
                "description": .string("Series to analyse: a list of 0-based indices (see list_series) or \"all\" "
                    + "(every readable series). Default: \"all\"."),
                "anyOf": .array([
                    .object(["type": .string("array"),
                             "items": .object(["type": .string("integer"), "minimum": .int(0)])]),
                    .object(["type": .string("string"), "enum": .array([.string("all")])]),
                ]),
            ]),
            "slice": string("Which Z slice of each series: \"middle\" (⌈depth/2⌉ in 1-based numbering), \"current\" "
                + "(the slice shown for the series on screen, the slice each other series was last shown on, else "
                + "the one it opens on) or \"best_focus\" (the sharpest mRFP slice: highest variance of the "
                + "Laplacian, chosen per series).", enum: ["middle", "current", "best_focus"], default: "middle"),
            "preset": string("Name of an experiment preset (see list_presets). Default: \"\(AnalysisPreset.defaultName)\"."),
            "params": punctaParams,
            "roles": channelRoles,
            "cells": string("\"nuclei\" finds cells from the nuclear channel; \"existing\" counts again in each "
                + "series' current cells (series without cells are skipped).",
                enum: ["nuclei", "existing"], default: "nuclei"),
            "if_analysed": string("What to do with a series that already has an analysis: \"reanalyse\" (hand-edited "
                + "cells are kept and recounted; the old analysis stays available to undo) or \"skip\" (left as it "
                + "is; its item is \"kept\").", enum: ["reanalyse", "skip"], default: "reanalyse"),
        ]))
}

extension ViewerMCPHost {
    static let batchAnalysisCommands: [Command] = [
        Command(tool: ToolCatalog.analyzeBatch, title: "Analyze Series in Background",
                summary: "Count puncta in many series as a background job (analyze_batch)") { host, args in
            try await host.analyzeBatch(args)
        },
    ]

    func analyzeBatch(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let list = try Self.analysisSeriesList(args)
        let policy = try args.choice("slice", ["middle": SlicePolicy.middle, "current": .current,
                                               "best_focus": .bestFocus]) ?? .middle
        let presetName = try args.string("preset")
        let overrides = try Self.punctaOverrides(args)
        let roleOverrides = try Self.roleOverrides(args)
        let cells = try args.choice("cells", ["nuclei": AnalysisCellSource.nuclei, "existing": .existing]) ?? .nuclei
        let existing = try args.choice("if_analysed", ["reanalyse": BatchExistingPolicy.reanalyse, "skip": .skip])
            ?? .reanalyse
        let store = analysisPresets
        let (summary, json) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            let file = doc.file
            let indices: [Int]
            if let list {
                for i in list where !file.series.indices.contains(i) {
                    throw ToolFailure("Series \(i) doesn't exist: this file has \(file.series.count) series (indices "
                        + "0–\(file.series.count - 1)). Call list_series to see them.")
                }
                var seen = Set<Int>()
                indices = list.filter { seen.insert($0).inserted }
            } else {
                indices = file.series.indices.filter { file.unreadable[file.series[$0].id] == nil }
            }
            guard !indices.isEmpty else {
                throw ToolFailure("There is nothing to analyse: no readable series were selected. Check series "
                    + "(list_series shows which series are readable).")
            }
            let preset: AnalysisPreset
            if let presetName {
                guard let found = store.preset(named: presetName) else {
                    throw ToolFailure(AnalysisError.presetNotFound(presetName).message)
                }
                preset = found
            } else {
                preset = store.defaultPreset
            }
            var parameters = preset.puncta
            if let v = overrides.spotSize { parameters.spotSizeMicrons = v }
            if let v = overrides.peakNstd { parameters.peakNstd = v }
            if let v = overrides.redMinimumSD { parameters.redMinimumSD = v }
            if let v = overrides.rThresh { parameters.rThresh = v }
            do {
                parameters = try parameters.validated()
            } catch let error as PunctaError {
                throw ToolFailure(AnalysisError(error).message)
            }
            var roles: [Int: ChannelRoles] = [:]
            if !roleOverrides.isEmpty {
                for i in indices {
                    var r = doc.resolvedRoles(series: i, preset: preset)
                    for (role, value) in roleOverrides { r[role] = value }
                    roles[i] = r
                }
            }
            if let running = viewer.jobs.runningAnalysis(of: doc.id) {
                throw ToolFailure("A batch analysis of this document is already running (job \(running.id)). Follow "
                    + "it with get_job, or stop it with cancel_job first.")
            }
            let spec = BatchAnalysisSpec(series: indices, policy: policy, preset: preset, parameters: parameters,
                                         roles: roles, cells: cells, existing: existing)
            guard let job = viewer.startBatchAnalysis(spec, document: doc) else {
                throw ToolFailure("A batch analysis of this document is already running. Follow it with get_job.")
            }
            surface(doc)
            let summary = "Started analysis job \(job.id): \(indices.count) series of \(file.url.lastPathComponent) "
                + "(document \(doc.id.raw)), \(Self.policyName(policy)). Call get_job with job \"\(job.id)\" to follow "
                + "it; when a series is done, get_analysis with document \(doc.id.raw) and its series gives its cells."
            let json: JSONValue = ["job": .string(job.id), "document": .int(doc.id.raw), "items": .int(indices.count),
                                   "state": .string(job.state.rawValue)]
            return (summary, json)
        }
        return ToolResult(content: [.text(summary), .text(Self.text(json))])
    }

    // MARK: get_job / cancel_job for analysis jobs

    /// `get_job` of a batch analysis, or nil when `id` is not one.
    @MainActor func analysisJobResult(_ id: String, cancel: Bool) -> ToolResult? {
        guard let job = viewer.jobs.analysisJob(id: id) else { return nil }
        let wasOver = job.isFinished || job.state == .cancelled
        if cancel { job.cancel() }
        let c = job.counts
        let summary: String
        if cancel {
            summary = wasOver ? "Job \(job.id) had already \(job.state.rawValue); nothing was cancelled."
                : "Job \(job.id) is cancelled: \(c.done) series were analysed before it stopped; their results are "
                    + "saved (get_analysis). The series that were running store nothing."
        } else {
            var text = "Job \(job.id) is \(job.state.rawValue): \(c.finished) of \(c.total) series finished"
            if c.skipped > 0 { text += ", \(c.skipped) skipped" }
            if c.failed > 0 { text += ", \(c.failed) failed" }
            text += "; \(c.cells) cell\(c.cells == 1 ? "" : "s"), \(c.yellow) yellow, \(c.red) red-only and \(c.black) "
                + "black puncta so far. get_analysis with document \(job.documentID.raw) and a done series gives its cells."
            summary = text
        }
        return ToolResult(content: [.text(summary), .text(Self.text(Self.analysisJobJSON(job)))])
    }

    @MainActor static func analysisJobJSON(_ job: BatchAnalysisJob) -> JSONValue {
        let c = job.counts
        let entries: [JSONValue] = job.items.map { item in
            var o: [String: JSONValue] = [
                "series": .int(item.series),
                "name": .string(item.seriesName),
                "slice": item.slice.map(JSONValue.int) ?? .null,
                "status": .string(item.status.rawValue),
            ]
            if let p = item.progress, item.status == .running {
                o["stage"] = .string(p.stage.rawValue)
                o["fraction"] = .double(rounded(p.fraction))
            }
            if item.status == .done || item.status == .kept || (item.status == .skipped && item.error == .noCells) {
                o["cells"] = .int(item.cells)
                o["yellow"] = .int(item.yellow)
                o["red"] = .int(item.red)
                o["black"] = .int(item.black)
                o["yellow_red_ratio"] = optionalNumber(ResultsTable.ratio(yellow: item.yellow, red: item.red))
                o["warnings"] = .array(item.warnings.map { .string($0.message) })
            }
            if let note = item.note, item.message == nil { o["note"] = .string(note.message) }
            if item.keptHandEditedCells { o["kept_hand_edited_cells"] = true }
            if var message = item.message {
                if item.error == .maxProjection {
                    message = "This series is shown as a max projection; call set_projection with mode \"none\" and "
                        + "run it again."
                }
                o["error"] = .string(message)
            }
            return .object(o)
        }
        return [
            "job": .string(job.id),
            "kind": "analysis",
            "document": .int(job.documentID.raw),
            "file": .string(job.fileURL.path),
            "state": .string(job.state.rawValue),
            "slice_policy": .string(policyKey(job.spec.policy)),
            "preset": .string(job.spec.preset.name),
            "progress": .double(rounded(job.fraction)),
            "total": .int(c.total),
            "queued": .int(c.queued),
            "running": .int(c.running),
            "done": .int(c.done),
            "skipped": .int(c.skipped),
            "failed": .int(c.failed),
            "cancelled": .int(c.cancelled),
            "kept": .int(c.kept),
            "summary": [
                "cells": .int(c.cells), "yellow": .int(c.yellow), "red": .int(c.red), "black": .int(c.black),
                "yellow_red_ratio": optionalNumber(ResultsTable.ratio(yellow: c.yellow, red: c.red)),
            ],
            "items": .array(entries),
            "results": .string("Per-cell rows of a done series: get_analysis with document \(job.documentID.raw) and its "
                + "series."),
        ]
    }

    static func policyKey(_ policy: SlicePolicy) -> String {
        switch policy {
        case .middle: return "middle"
        case .current: return "current"
        case .bestFocus: return "best_focus"
        }
    }

    static func policyName(_ policy: SlicePolicy) -> String {
        switch policy {
        case .middle: return "middle slice"
        case .current: return "current slice"
        case .bestFocus: return "best-focus slice"
        }
    }

    /// Several documents or files in one call: a clear refusal (v1.1 batches cover one document).
    static func rejectCrossDocumentBatch(_ arguments: JSONValue) throws {
        guard let o = arguments.objectValue else { return }
        let manyKeys = ["documents", "files", "file", "paths", "path"].filter { o[$0] != nil && o[$0]?.isNull == false }
        let documentList = o["document"]?.arrayValue != nil
        guard !manyKeys.isEmpty || documentList else { return }
        throw MCPError.invalidParams("analyze_batch analyses series of one open document: pass \"document\" (one id "
            + "from list_documents, or none for the frontmost) and call it once per file. Batches over several files "
            + "come in a later version.")
    }

    /// `series`: nil (all readable), or the listed 0-based indices.
    static func analysisSeriesList(_ args: ToolArguments) throws -> [Int]? {
        guard let value = args.values["series"] else { return nil }
        if value.stringValue == "all" { return nil }
        guard let list = value.arrayValue else {
            throw MCPError.invalidParams("analyze_batch: \"series\" must be a list of series indices or \"all\".")
        }
        guard !list.isEmpty else {
            throw MCPError.invalidParams("analyze_batch: \"series\" must list at least one series index (or be "
                + "\"all\").")
        }
        return try list.map { entry in
            guard let i = entry.intValue, i >= 0 else {
                throw MCPError.invalidParams("analyze_batch: \"series\" must list integers from 0 (0-based indices).")
            }
            return i
        }
    }
}
