import Foundation
import LIFKit
import LIFMCP
import LIFAnalysis

// MCP `analyze_puncta`, `get_analysis` and `list_presets`: LC3 puncta analysis for agents, through the same
// `OpenDocument` methods the Analyze tab uses (same numbers, same sidecar, same undo). Series and slice indices are
// 0-based; malformed arguments are `MCPError`s, runtime failures English `isError` sentences.

extension ToolCatalog {
    static let punctaParams: JSONValue = .object([
        "type": .string("object"),
        "description": .string("Parameters instead of the preset's (the auto-QC counter's names in brackets): "
            + "spot_size_um (spotSize, µm, > 0 to 100), peak_nstd (peakNstd, > 0 to 1000), red_minimum_sd "
            + "(redMinimumSD, −1000 to 1000), r_thresh (rThresh, > 0 to 1000000). Omitted ones keep the preset's."),
        "properties": .object([
            "spot_size_um": number("σ of the small Gaussian of the DoG, µm."),
            "peak_nstd": number("Find Maxima prominence in SDs of the DoG image."),
            "red_minimum_sd": number("A spot is black when mRFP < cell mean + this many SDs."),
            "r_thresh": number("A spot is red-only when mRFP > GFP × r_thresh, otherwise yellow."),
        ]),
        "additionalProperties": false,
    ])

    static let channelRoles: JSONValue = .object([
        "type": .string("object"),
        "description": .string("Channel roles instead of the preset's or the guessed ones, 0-based channel indices "
            + "(see list_series): nuclei (DAPI/Hoechst; null for none), red (mRFP), green (GFP). Omitted ones keep "
            + "the preset's or guessed role."),
        "properties": .object([
            "nuclei": .object([
                "type": .array([.string("integer"), .string("null")]),
                "description": .string("Nuclear-stain channel, or null for none."),
                "minimum": .int(0),
            ]),
            "red": integer("mRFP channel (puncta are detected on it).", minimum: 0),
            "green": integer("GFP channel (compared with mRFP).", minimum: 0),
        ]),
        "additionalProperties": false,
    ])

    public static let analyzePuncta = ToolSpec(
        name: "analyze_puncta",
        description: "Count LC3 puncta per cell on one Z slice of raw pixels (tandem mRFP-GFP-LC3, auto-QC counter "
            + "method): cells are grown from nuclei (CellProfiler-style) or the existing cells are reused; puncta are "
            + "detected on mRFP and classed yellow (mRFP+ GFP+), red-only (mRFP+ GFP−) or black (rejected, too dim). "
            + "Display settings never change the counts. Refused while the series is shown as a max projection. The "
            + "result is shown on the image and saved like an analysis made in the app. Replacing an existing analysis "
            + "(hand-edited cells included) is an undo step \"Analyze Puncta\": undo brings the previous one back; "
            + "use cells \"existing\" to keep hand-edited cells. Returns a summary and one row per cell "
            + "(yellow_red_ratio is null when a cell has no red-only puncta). Decimal values are rounded to 4 "
            + "decimals (the CSV export keeps 6).",
        inputSchema: object([
            "document": document,
            "series": integer("Series index, 0-based. Optional: defaults to the series on screen.", minimum: 0),
            "slice": integer("Z slice, 0-based. Optional: defaults to the slice shown (the middle slice, ⌈depth/2⌉ in "
                + "1-based numbering, for a series not on screen).", minimum: 0),
            "preset": string("Name of an experiment preset (see list_presets). Default: \"\(AnalysisPreset.defaultName)\"."),
            "params": punctaParams,
            "roles": channelRoles,
            "cells": string("\"nuclei\" finds cells from the nuclear channel; \"existing\" counts again in the cells "
                + "of the series' current analysis (after edits or cells marked by hand).",
                enum: ["nuclei", "existing"], default: "nuclei"),
        ]))

    public static let getAnalysis = ToolSpec(
        name: "get_analysis",
        description: "The puncta analysis of a series (made in the app or with analyze_puncta): slice (0-based), "
            + "preset and parameters, channel roles, how the cells were made and corrected, warnings (saturation, "
            + "focus), totals and one row per cell; with include_spots every spot (pixel position, class, "
            + "median-filtered mRFP and GFP values). Decimal values are rounded to 4 decimals (the CSV export keeps "
            + "6).",
        inputSchema: object([
            "document": document,
            "series": integer("Series index, 0-based. Optional: defaults to the series on screen.", minimum: 0),
            "include_spots": boolean("Also list every spot.", default: false),
        ]))

    public static let listPresets = ToolSpec(
        name: "list_presets",
        description: "The experiment presets for analyze_puncta: name, parameters (spot_size_um, peak_nstd, "
            + "red_minimum_sd, r_thresh), fixed channel roles (or none: guessed per series), cell segmentation "
            + "settings and whether r_thresh was confirmed for the acquisition settings.",
        inputSchema: object([:]))
}

extension ViewerMCPHost {
    static let analysisCommands: [Command] = [
        Command(tool: ToolCatalog.analyzePuncta, title: "Analyze Puncta in Series",
                summary: "Count LC3 puncta per cell on one slice (analyze_puncta)") { host, args in
            try await host.analyzePuncta(args)
        },
        Command(tool: ToolCatalog.getAnalysis, title: "Get Puncta Analysis",
                summary: "Results of a series’ puncta analysis (get_analysis)") { host, args in
            try await host.getAnalysis(args)
        },
        Command(tool: ToolCatalog.listPresets, title: "List Analysis Presets",
                summary: "The experiment presets for puncta analysis (list_presets)") { host, args in
            try await host.listPresets(args)
        },
    ]

    // MARK: Handlers

    func analyzePuncta(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let seriesArg = try args.int("series", in: 0...Int.max)
        let slice = try args.int("slice", in: 0...Int.max)
        let presetName = try args.string("preset")
        let overrides = try Self.punctaOverrides(args)
        let roleOverrides = try Self.roleOverrides(args)
        let cells = try args.choice("cells", ["nuclei": AnalysisCellSource.nuclei, "existing": .existing]) ?? .nuclei
        let store = analysisPresets
        let (doc, index, preset, roles) = try await MainActor.run {
            () throws -> (OpenDocument, Int, AnalysisPreset, ChannelRoles) in
            let doc = try resolve(id)
            let index = seriesArg ?? doc.selectedSeries
            try Self.checkSeries(index, in: doc)
            let preset: AnalysisPreset
            if let presetName {
                guard let found = store.preset(named: presetName) else {
                    throw ToolFailure(AnalysisError.presetNotFound(presetName).message)
                }
                preset = found
            } else {
                preset = store.defaultPreset
            }
            var roles = doc.resolvedRoles(series: index, preset: preset)
            for (role, value) in roleOverrides { roles[role] = value }
            if let slice {
                let depth = doc.file.series[index].depth
                guard slice < depth else {
                    throw ToolFailure(AnalysisError.sliceOutOfRange(z: slice, depth: depth).message)
                }
            }
            surface(doc)
            return (doc, index, preset, roles)
        }
        var parameters = preset.puncta
        if let v = overrides.spotSize { parameters.spotSizeMicrons = v }
        if let v = overrides.peakNstd { parameters.peakNstd = v }
        if let v = overrides.redMinimumSD { parameters.redMinimumSD = v }
        if let v = overrides.rThresh { parameters.rThresh = v }
        let result: SeriesAnalysis
        let replaced = await MainActor.run { doc.analysis(for: index) != nil }
        do {
            result = try await doc.analyze(series: index, z: slice, preset: preset, parameters: parameters,
                                           roles: roles, cells: cells)
        } catch AnalysisError.maxProjection {
            throw ToolFailure("Analysis runs on a single slice — switch to Slice: call set_projection with mode "
                + "\"none\" first (the max projection merges puncta from different depths).")
        }
        // Both from this run's result: another change landing meanwhile can't make them disagree.
        let (summary, json) = await MainActor.run { () -> (String, JSONValue) in
            var text = Self.analysisSentence(doc, result)
            if replaced {
                text += " The previous analysis of this series can be restored with undo (\"Analyze Puncta\")."
            }
            return (text, Self.analysisJSON(doc, series: index, analysis: result, includeSpots: false))
        }
        return ToolResult(content: [.text(summary), .text(Self.text(json))])
    }

    func getAnalysis(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let seriesArg = try args.int("series", in: 0...Int.max)
        let includeSpots = try args.bool("include_spots") ?? false
        let json = try await MainActor.run { () throws -> JSONValue in
            let doc = try resolve(id)
            let index = seriesArg ?? doc.selectedSeries
            try Self.checkSeries(index, in: doc)
            guard doc.analysis(for: index) != nil else {
                let running = doc.analysesRunning.contains(index)
                throw ToolFailure("Series \(index) (\"\(doc.file.series[index].name)\") has not been analysed yet"
                    + (running ? "; an analysis is running. Call get_analysis again when it has finished."
                               : ". Call analyze_puncta first."))
            }
            return Self.analysisJSON(doc, series: index, includeSpots: includeSpots)
        }
        return .json(json)
    }

    func listPresets(_ args: ToolArguments) async throws -> ToolResult {
        let presets = analysisPresets.presets
        return .json([
            "default": .string(AnalysisPreset.defaultName),
            "presets": .array(presets.map(Self.presetJSON)),
        ])
    }

    // MARK: Arguments

    struct PunctaOverrides {
        var spotSize: Double?
        var peakNstd: Double?
        var redMinimumSD: Double?
        var rThresh: Double?
    }

    /// `params`: an object of known numeric keys within the parameter ranges (else `MCPError`).
    static func punctaOverrides(_ args: ToolArguments) throws -> PunctaOverrides {
        guard let value = args.values["params"] else { return PunctaOverrides() }
        guard let object = value.objectValue else {
            throw MCPError.invalidParams("\(args.tool): \"params\" must be an object such as {\"r_thresh\": 2.5}.")
        }
        let ranges: [(key: String, range: ClosedRange<Double>, openLow: Bool)] = [
            ("spot_size_um", 0...100, true), ("peak_nstd", 0...1000, true), ("red_minimum_sd", -1000...1000, false),
            ("r_thresh", 0...1_000_000, true),
        ]
        let known = Set(ranges.map(\.key))
        if let unknown = object.keys.filter({ !known.contains($0) }).sorted().first {
            throw MCPError.invalidParams("\(args.tool): \"params\" does not take \"\(unknown)\"; it accepts "
                + ranges.map(\.key).joined(separator: ", ") + ".")
        }
        var values: [String: Double] = [:]
        for (key, range, openLow) in ranges {
            guard let raw = object[key], !raw.isNull else { continue }
            let low = ToolArguments.format(range.lowerBound), high = ToolArguments.format(range.upperBound)
            let expectation = openLow ? "a number above \(low) and at most \(high)" : "a number from \(low) to \(high)"
            guard let d = raw.doubleValue, d.isFinite, range.contains(d), !(openLow && d == range.lowerBound) else {
                throw MCPError.invalidParams("\(args.tool): \"params.\(key)\" must be \(expectation).")
            }
            values[key] = d
        }
        return PunctaOverrides(spotSize: values["spot_size_um"], peakNstd: values["peak_nstd"],
                               redMinimumSD: values["red_minimum_sd"], rThresh: values["r_thresh"])
    }

    /// `roles`: an object of channel indices (≥ 0; `nuclei` may be null), else `MCPError`.
    static func roleOverrides(_ args: ToolArguments) throws -> [(ChannelRoles.Role, Int?)] {
        guard let value = args.values["roles"] else { return [] }
        guard let object = value.objectValue else {
            throw MCPError.invalidParams("\(args.tool): \"roles\" must be an object such as {\"red\": 2, \"green\": 1}.")
        }
        if let unknown = object.keys.filter({ ChannelRoles.Role(rawValue: $0) == nil }).sorted().first {
            throw MCPError.invalidParams("\(args.tool): \"roles\" does not take \"\(unknown)\"; it accepts nuclei, red, "
                + "green.")
        }
        var out: [(ChannelRoles.Role, Int?)] = []
        for role in ChannelRoles.Role.allCases {
            guard let raw = object[role.rawValue] else { continue }
            if raw.isNull {
                guard role == .nuclei else {
                    throw MCPError.invalidParams("\(args.tool): \"roles.\(role.rawValue)\" must be a channel index "
                        + "(0 or more).")
                }
                out.append((role, nil))
                continue
            }
            guard let i = raw.intValue, i >= 0 else {
                throw MCPError.invalidParams("\(args.tool): \"roles.\(role.rawValue)\" must be a channel index "
                    + "(0 or more)" + (role == .nuclei ? " or null." : "."))
            }
            out.append((role, i))
        }
        return out
    }

    @MainActor static func checkSeries(_ index: Int, in doc: OpenDocument) throws {
        let count = doc.file.series.count
        guard index < count else {
            throw ToolFailure("Series \(index) doesn't exist: this file has \(count) series (indices 0–\(count - 1)). "
                + "Call list_series to see them.")
        }
        let series = doc.file.series[index]
        if let error = doc.file.unreadable[series.id] {
            throw ToolFailure("Series \(index) (\"\(series.name)\") can't be read: \(ToolErrorText.lif(error))")
        }
    }

    // MARK: JSON

    static func optionalNumber(_ d: Double?) -> JSONValue { d.map { JSONValue.double(rounded($0)) } ?? .null }

    static func parametersJSON(_ p: PunctaParameters) -> JSONValue {
        [
            "spot_size_um": .double(p.spotSizeMicrons),
            "peak_nstd": .double(p.peakNstd),
            "red_minimum_sd": .double(p.redMinimumSD),
            "r_thresh": .double(p.rThresh),
        ]
    }

    static func rolesJSON(_ r: ChannelRoles) -> JSONValue {
        [
            "nuclei": r.nuclei.map(JSONValue.int) ?? .null,
            "red": r.red.map(JSONValue.int) ?? .null,
            "green": r.green.map(JSONValue.int) ?? .null,
        ]
    }

    static func presetJSON(_ p: AnalysisPreset) -> JSONValue {
        let s = p.segmentation
        return [
            "name": .string(p.name),
            "parameters": parametersJSON(p.puncta),
            "roles": p.roles.isEmpty ? .null : rolesJSON(p.roles),
            "r_thresh_confirmed": .bool(p.rThreshConfirmed),
            "segmentation": [
                "nucleus_diameter_um": .array([.double(s.nucleusDiameterMicrons.lowerBound),
                                               .double(s.nucleusDiameterMicrons.upperBound)]),
                "propagation_lambda": .double(s.propagationLambda),
                "discard_border_nuclei": .bool(s.discardBorderNuclei),
                "max_click_radius_um": .double(s.maxClickRadiusMicrons),
            ],
        ]
    }

    /// One sentence about a finished analysis, with its warnings.
    @MainActor static func analysisSentence(_ doc: OpenDocument, _ a: SeriesAnalysis) -> String {
        let c = a.counts()
        let ratio = ResultsTable.ratio(yellow: c.yellow, red: c.red).map { MethodsText.number($0, maxDecimals: 2) }
            ?? "— (no red-only puncta)"
        var text = "Analysed series \(a.series) (\"\(a.seriesName)\"), slice \(a.z) (\(a.z + 1) of \(a.depth)): "
            + "\(a.cells.count) cell\(a.cells.count == 1 ? "" : "s"), \(c.yellow) yellow, \(c.red) red-only and "
            + "\(c.black) black puncta; yellow/red \(ratio)."
        for warning in a.warnings { text += " Warning: " + warning.message }
        return text
    }

    /// The analysis of `series` (`analysis`, default: the stored one) as agents see it (snake_case; slice 0-based;
    /// decimals rounded to 4).
    @MainActor static func analysisJSON(_ doc: OpenDocument, series index: Int, analysis: SeriesAnalysis? = nil,
                                        includeSpots: Bool) -> JSONValue {
        guard let a = analysis ?? doc.analysis(for: index) else { return .null }
        let item = AnalysedSeries(file: doc.file.url.lastPathComponent, condition: doc.conditionLabel(for: index),
                                  analysis: a)
        let summary = ResultsTable.summary(item)
        let rows: [JSONValue] = ResultsTable.rows(item).map { r -> JSONValue in
            [
                "cell": .int(r.cell),
                "area_um2": .double(rounded(r.areaMicrons2)),
                "area_px": .int(r.areaPixels),
                "yellow": .int(r.yellow),
                "red": .int(r.red),
                "black": .int(r.black),
                "total": .int(r.total),
                "yellow_red_ratio": optionalNumber(r.ratio),
                "red_minimum": .double(rounded(r.redMinimum)),
            ]
        }
        let e = a.edits
        let edits: JSONValue = [
            "deleted": .int(e.deleted), "merged": .int(e.merged), "split": .int(e.split),
            "added_by_click": .int(e.addedByClick), "added_by_drawing": .int(e.addedByDrawing),
            "outlines_edited": .int(e.outlinesEdited),
        ]
        let saturation: [JSONValue] = a.saturation.keys.sorted().map { channel -> JSONValue in
            ["channel": .int(channel), "percent": .double(rounded(a.saturation[channel] ?? 0))]
        }
        var focus = JSONValue.null
        if let f = a.focus {
            focus = ["score": .double(rounded(f.score)), "best_slice": .int(f.bestZ), "relative": .double(rounded(f.relative))]
        }
        let totals: JSONValue = [
            "cells": .int(summary.cells),
            "area_um2": .double(rounded(summary.areaMicrons2)),
            "yellow": .int(summary.yellow),
            "red": .int(summary.red),
            "black": .int(summary.black),
            "total": .int(summary.total),
            "yellow_red_ratio": optionalNumber(summary.ratio),
        ]
        let warnings: [JSONValue] = a.warnings.map { .string($0.message) }
        var json: [String: JSONValue] = [:]
        json["document"] = .int(doc.id.raw)
        json["file"] = .string(doc.file.url.path)
        json["series"] = .int(index)
        json["series_name"] = .string(a.seriesName)
        json["condition"] = .string(item.condition)
        json["slice"] = .int(a.z)
        json["depth"] = .int(a.depth)
        json["stale"] = .bool(doc.isAnalysisStale(index))
        json["preset"] = .string(a.presetName)
        json["parameters"] = parametersJSON(a.parameters)
        json["roles"] = rolesJSON(a.roles)
        json["cell_source"] = .string(a.cellOrigin.rawValue)
        json["edits"] = edits
        json["pixel_size_um"] = .double(a.pixelSizeMicrons)
        json["saturation_pct"] = .array(saturation)
        json["focus"] = focus
        json["warnings"] = .array(warnings)
        json["summary"] = totals
        json["cells"] = .array(rows)
        json["odak_version"] = .string(a.odakVersion)
        json["date"] = .string(ISO8601DateFormatter().string(from: a.date))
        if includeSpots {
            let spots: [JSONValue] = a.spots.map { s -> JSONValue in
                [
                    "x": .int(s.x), "y": .int(s.y),
                    "x_um": .double(rounded(Double(s.x) * a.pixelSizeMicrons)),
                    "y_um": .double(rounded(Double(s.y) * a.pixelSizeMicrons)),
                    "cell": .int(s.cell), "class": .string(s.cls.rawValue),
                    "red": .double(Double(s.red)), "green": .double(Double(s.green)),
                ]
            }
            json["spots"] = .array(spots)
        }
        return .object(json)
    }

    /// The small `analysis` part of `get_state` (the series on screen), or nil without an analysis or run.
    @MainActor static func analysisStateJSON(_ doc: OpenDocument) -> JSONValue? {
        let index = doc.selectedSeries
        let running = doc.analysesRunning.contains(index)
        guard let a = doc.analysis(for: index) else {
            return running ? ["running": .bool(true)] : nil
        }
        let c = a.counts()
        return [
            "slice": .int(a.z),
            "cells": .int(a.cells.count),
            "yellow": .int(c.yellow),
            "red": .int(c.red),
            "black": .int(c.black),
            "yellow_red_ratio": optionalNumber(ResultsTable.ratio(yellow: c.yellow, red: c.red)),
            "stale": .bool(doc.isAnalysisStale(index)),
            "running": .bool(running),
        ]
    }
}
