import Foundation
import CoreGraphics
import ImageIO
import LIFKit
import LIFRender
import LIFMCP

// MARK: - Injected capabilities

/// What only the UI can do, implemented in OdakUI (`AppUIBridge`) and injected into `ViewerMCPHost`.
/// Without a bridge (tests, headless), `get_snapshot` renders the whole plane and `open_file` only opens the
/// document.
public protocol ViewerUIBridge: AnyObject, Sendable {
    /// The document's viewport as the user sees it (zoom, pan, overlays), longer side at most `maxPixels`;
    /// nil when no window shows the document.
    @MainActor func viewportSnapshot(document: DocumentID, maxPixels: Int) async -> CGImage?
    /// The window's zoom (points per image pixel), or nil when no window shows the document.
    @MainActor func viewportZoom(document: DocumentID) -> Double?
    /// Brings the window that shows the document to the front.
    @MainActor func bringToFront(document: DocumentID)
    /// Shows a document opened by an agent in a window (an empty window adopts it, otherwise a new one opens).
    @MainActor func openWindow(for document: OpenDocument)
}

/// The export settings an MCP export shares with the UI (OdakUI's `ExportSettingsStore` conforms).
public protocol ExportSettingsProviding: Sendable {
    /// The file-name template for exports into a folder (Settings ▸ Export).
    var exportNamingTemplate: NamingTemplate { get }
    /// The default export folder (it takes no slot among the recent folders).
    var defaultFolder: URL { get }
    /// Records the folder an export wrote to among the recent folders, as a UI export does. Main actor, like
    /// the UI's own update of the recents, so the two never race.
    @MainActor @discardableResult func noteExportFolder(_ paths: ResolvedFolders) -> Bool
}

// MARK: - Tool table

/// One extra tool: its spec and its handler, registered as an MCP-only command (tests, later tasks). The
/// viewer's own tools are commands in `CommandRegistry` (`ViewerMCPHost.standardCommands`).
public struct ViewerTool: Sendable {
    public typealias Handler = @Sendable (ViewerMCPHost, ToolArguments) async throws -> ToolResult

    public let spec: ToolSpec
    let handler: Handler

    public init(_ spec: ToolSpec, handler: @escaping Handler) {
        self.spec = spec
        self.handler = handler
    }

    var command: Command {
        Command(tool: spec, title: spec.name, summary: spec.description, handler: handler)
    }
}

// MARK: - Host

/// The viewer's MCP surface: every tool acts on `ViewerState` (the same documents the windows show), so the
/// UI follows each change at once.
///
/// The tools are the registry's `.mcp` commands (`CommandRegistry`): `tools/list` is derived from it, so the
/// palette, the menus and agents share one list of names and schemas. The host takes a snapshot of them when
/// it is created.
///
/// Errors: malformed arguments throw `MCPError.invalidParams` (-32602); every operational failure is a
/// `ToolResult` with `isError: true` and an English sentence (`ToolErrorText`). Rendering, histograms, PNG
/// encoding and file IO run off the main actor through the existing paths (`RenderService`, detached tasks);
/// cancellation of the calling task (client disconnect) is honoured.
public final class ViewerMCPHost: LIFMCPHost {
    public let viewer: ViewerState
    public let bridge: (any ViewerUIBridge)?
    public let exportSettings: (any ExportSettingsProviding)?
    /// The experiment presets `analyze_puncta` and `list_presets` use.
    public let analysisPresets: AnalysisPresetStore
    public let tools: [ToolSpec]
    private let registry: [String: Command]

    /// The tools are `registry`'s `.mcp` commands, then `extraTools` (a tool of the same name replaces the
    /// registry's one).
    public init(viewer: ViewerState, bridge: (any ViewerUIBridge)? = nil,
                exportSettings: (any ExportSettingsProviding)? = nil, registry: CommandRegistry = .shared,
                extraTools: [ViewerTool] = [], analysisPresets: AnalysisPresetStore = .shared) {
        self.viewer = viewer
        self.bridge = bridge
        self.exportSettings = exportSettings
        self.analysisPresets = analysisPresets
        var ordered: [Command] = []
        for command in registry.mcpCommands + extraTools.map(\.command) {
            if let i = ordered.firstIndex(where: { $0.id == command.id }) {
                ordered[i] = command
            } else {
                ordered.append(command)
            }
        }
        self.tools = ordered.compactMap(\.tool)
        self.registry = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
    }

    // MARK: LIFMCPHost

    public func call(tool: String, arguments: JSONValue) async throws -> ToolResult {
        guard let command = registry[tool] else { throw MCPError.unknownTool(tool) }
        if tool == ToolCatalog.analyzeBatch.name { try Self.rejectCrossDocumentBatch(arguments) }
        let args = try ToolArguments(tool: tool, arguments: arguments, allowed: command.argumentNames)
        do {
            try Task.checkCancellation()
            return try await command.run(CommandContext(host: self), args)
        } catch let error as MCPError {
            throw error
        } catch {
            return .failure(ToolErrorText.sentence(for: error))
        }
    }

    public func listResources() async -> [(uri: String, name: String, mimeType: String)] {
        let entries = await MainActor.run { () -> [ResourceEntry] in
            viewer.documents.flatMap { doc in
                doc.file.series.indices.map { i in
                    ResourceEntry(uri: Self.metadataURI(doc.id, series: i),
                                  name: "\(doc.file.url.lastPathComponent) · \(doc.file.series[i].name) (series \(i)) metadata")
                }
            }
        }
        return entries.map { (uri: $0.uri, name: $0.name, mimeType: "application/json") }
    }

    public func readResource(uri: String) async throws -> String {
        guard let parsed = Self.parseMetadataURI(uri) else { throw MCPError.resourceNotFound(uri) }
        let (id, series) = parsed
        let json = await MainActor.run { () -> JSONValue? in
            guard let doc = viewer.documents.first(where: { $0.id == id }),
                  doc.file.series.indices.contains(series) else { return nil }
            return Self.metadataJSON(doc, series: series)
        }
        guard let json else { throw MCPError.resourceNotFound(uri) }
        return Self.text(json)
    }

    static func metadataURI(_ id: DocumentID, series: Int) -> String { "lif://\(id.raw)/\(series)/metadata" }

    static func parseMetadataURI(_ uri: String) -> (DocumentID, Int)? {
        guard uri.hasPrefix("lif://") else { return nil }
        let parts = uri.dropFirst("lif://".count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "metadata", let doc = Int(parts[0]), let series = Int(parts[1]),
              doc > 0, series >= 0 else { return nil }
        return (DocumentID(raw: doc), series)
    }

    // MARK: - Tools

    func listDocuments(_ args: ToolArguments) async throws -> ToolResult {
        let json = await MainActor.run { () -> JSONValue in
            let frontmost = viewer.frontmost
            let docs: [JSONValue] = viewer.documents.map { doc in
                [
                    "id": .int(doc.id.raw),
                    "path": .string(doc.file.url.path),
                    "name": .string(doc.file.url.lastPathComponent),
                    "series_count": .int(doc.file.series.count),
                    "selected_series": .int(doc.selectedSeries),
                    "frontmost": .bool(doc.id == frontmost),
                ]
            }
            return ["documents": .array(docs)]
        }
        return .json(json)
    }

    func openFile(_ args: ToolArguments) async throws -> ToolResult {
        let raw = try args.requiredString("path")
        let path = (raw as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw ToolFailure("open_file needs an absolute path, and \"\(raw)\" is relative. Give the full path, "
                + "e.g. /Users/name/Data/sample.lif.")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // File checks here, off the main actor.
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ToolFailure("No file exists at \(url.path). Check the path.")
        }
        guard !isDirectory.boolValue else {
            throw ToolFailure("The path \(url.path) is a folder, not a .lif file. Give the path of a .lif file inside it.")
        }
        guard url.pathExtension.lowercased() == "lif" else {
            throw ToolFailure("The file \(url.lastPathComponent) is not a .lif file. Odak opens Leica .lif files only.")
        }
        guard fm.isReadableFile(atPath: url.path) else {
            throw ToolFailure("Odak doesn't have permission to read \(url.path).")
        }
        try Task.checkCancellation()

        let existing = await MainActor.run { () -> OpenDocument? in
            guard let doc = viewer.documents.first(where: { $0.file.url.standardizedFileURL == url }) else { return nil }
            viewer.frontmost = doc.id
            bridge?.bringToFront(document: doc.id)
            return doc
        }
        let doc: OpenDocument
        if let existing {
            doc = existing
        } else {
            do {
                doc = try await viewer.open(url: url)   // parses off the main actor
            } catch {
                throw ToolFailure(Self.openFailure(error, url: url))
            }
            await MainActor.run { bridge?.openWindow(for: doc) }
        }
        let (info, state) = await MainActor.run { () -> (JSONValue, JSONValue) in
            let series = doc.file.series.indices.map { Self.seriesJSON(doc.file, index: $0) }
            let info: JSONValue = [
                "document": .int(doc.id.raw),
                "path": .string(doc.file.url.path),
                "already_open": .bool(existing != nil),
                "series": .array(series),
            ]
            return (info, self.state(doc))
        }
        return ToolResult(content: [.text(Self.text(info)), .text(Self.text(state))])
    }

    func listSeries(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let json = try await MainActor.run { () throws -> JSONValue in
            let doc = try resolve(id)
            return [
                "document": .int(doc.id.raw),
                "selected_series": .int(doc.selectedSeries),
                "series": .array(doc.file.series.indices.map { Self.seriesJSON(doc.file, index: $0) }),
            ]
        }
        return .json(json)
    }

    func selectSeries(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let index = try args.requiredInt("series", in: 0...Int.max)
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            let count = doc.file.series.count
            guard index < count else {
                throw ToolFailure("Series \(index) doesn't exist: this file has \(count) series "
                    + "(indices 0–\(count - 1)). Call list_series to see them.")
            }
            let series = doc.file.series[index]
            if let error = doc.file.unreadable[series.id] {
                throw ToolFailure("Series \(index) (\"\(series.name)\") can't be read: \(ToolErrorText.lif(error)) "
                    + "Choose another series.")
            }
            surface(doc)
            guard index != doc.selectedSeries else {
                return ("Series \(index) (\"\(series.name)\") is already shown.", self.state(doc))
            }
            try doc.selectSeries(index)
            return ("Showing series \(index) (\"\(series.name)\").", self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func getState(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let state = try await MainActor.run { () throws -> JSONValue in self.state(try resolve(id)) }
        return .json(state)
    }

    func setChannel(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let c = try args.requiredInt("channel", in: 0...Int.max)
        let visible = try args.bool("visible")
        let color = try args.string("color").map { try ChannelColor(parsing: $0, tool: args.tool) }
        let minimum = try args.int("min", in: 0...Int.max)
        let maximum = try args.int("max", in: 1...Int.max)
        let gamma = try args.double("gamma", in: 0.1...5)
        guard visible != nil || color != nil || minimum != nil || maximum != nil || gamma != nil else {
            throw MCPError.invalidParams("set_channel: give at least one of visible, color, min, max or gamma.")
        }
        if let minimum, let maximum, minimum >= maximum {
            throw MCPError.invalidParams("set_channel: \"min\" (\(minimum)) must be below \"max\" (\(maximum)).")
        }
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            try Self.checkChannel(c, in: doc)
            surface(doc)
            try doc.setChannel(c, visible: visible, lut: color?.preset, customColor: color?.custom,
                               min: minimum, max: maximum, gamma: gamma.map { Float($0) })
            let result = doc.currentSettings[c]
            var notes: [String] = []
            if let minimum, result.min != minimum { notes.append("min was clamped to \(result.min)") }
            if let maximum, result.max != maximum {
                notes.append("max was clamped to \(result.max), the \(doc.seriesInfo.channels[c].bitDepth)-bit maximum")
            }
            var summary = "Channel \(c) updated."
            if !notes.isEmpty { summary += " Note: " + notes.joined(separator: "; ") + "." }
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func autoContrast(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let channel: Int?
        switch args.values["channel"] {
        case nil, .string("all")?: channel = nil
        case let value?:
            guard let c = value.intValue, c >= 0 else {
                throw MCPError.invalidParams("auto_contrast: \"channel\" must be a channel index (0 or more) or \"all\".")
            }
            channel = c
        }
        let low = try args.double("low_pct", in: 0...100) ?? 0.1
        let high = try args.double("high_pct", in: 0...100) ?? 99.9
        guard low < high else {
            throw MCPError.invalidParams("auto_contrast: \"low_pct\" (\(low)) must be below \"high_pct\" (\(high)).")
        }
        let doc = try await MainActor.run { () throws -> OpenDocument in
            let doc = try resolve(id)
            if let channel { try Self.checkChannel(channel, in: doc) }
            surface(doc)
            return doc
        }
        try await doc.autoContrast(channel: channel, low: low, high: high)   // histograms off the main actor
        let (state, projected) = await MainActor.run {
            (self.state(doc), doc.projection == .max && doc.seriesInfo.depth > 1)
        }
        let which = channel.map { "channel \($0)" } ?? "every channel"
        return .changed("Contrast of \(which) stretched to the \(Self.number(low))–\(Self.number(high)) percentiles "
                        + (projected ? "of the max projection." : "of the current Z plane."), state: state)
    }

    func setZ(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let z = try args.requiredInt("z", in: 0...Int.max)
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            let depth = doc.seriesInfo.depth
            guard z < depth else {
                let allowed = depth == 1 ? "z must be 0" : "z must be between 0 and \(depth - 1)"
                throw ToolFailure("z \(z) is out of range: series \(doc.selectedSeries) has depth \(depth), so "
                    + "\(allowed) (z is 0-based).")
            }
            surface(doc)
            try doc.setZ(z)
            var summary = "Showing Z plane \(z) (slice \(z + 1) of \(depth))."
            if doc.projection == .max {
                summary += " The view still shows the max projection; call set_projection with mode \"none\" to "
                    + "see this plane."
            }
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func setProjection(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let mode = try args.requiredChoice("mode", ["none": ProjectionMode.none, "max": ProjectionMode.max])
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            if mode == .max, doc.seriesInfo.depth < 2 {
                throw ToolFailure("Series \(doc.selectedSeries) has a single Z plane (depth 1), so there is nothing "
                    + "to project.")
            }
            surface(doc)
            doc.setProjection(mode)
            let summary = mode == .max ? "Showing the max projection over \(doc.seriesInfo.depth) Z planes."
                                       : "Showing Z plane \(doc.z)."
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func getHistogram(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let c = try args.requiredInt("channel", in: 0...Int.max)
        let job = try await MainActor.run { () throws -> HistogramJob in
            let doc = try resolve(id)
            try Self.checkChannel(c, in: doc)
            let info = doc.seriesInfo
            return HistogramJob(ref: SendableLIFFile(file: doc.file), document: doc.id, series: doc.selectedSeries,
                                channel: c, z: doc.z, t: doc.t, projected: doc.projection == .max && info.depth > 1,
                                bitDepth: info.channels[c].bitDepth)
        }
        let bins = try await Self.offMain { () throws -> [Int] in
            if job.projected {
                return try Histograms.maxProjection(job.ref.file, series: job.series, channel: job.channel, t: job.t)
            }
            return try job.ref.file.histogram(series: job.series, channel: job.channel, z: job.z, t: job.t)
        }
        return .json([
            "document": .int(job.document.raw),
            "series": .int(job.series),
            "channel": .int(job.channel),
            "projection": .string(job.projected ? "max" : "none"),
            "z": job.projected ? .null : .int(job.z),
            "bit_depth": .int(job.bitDepth),
            "bin_width": .int(1 << max(job.bitDepth - 8, 0)),
            "bins": .array(bins.map(JSONValue.int)),
        ])
    }

    func getSnapshot(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let maxPixels = try args.int("max_px", in: 64...4096) ?? 1024
        let (doc, caption) = try await MainActor.run { () throws -> (OpenDocument, String) in
            let doc = try resolve(id)
            let info = doc.seriesInfo
            let limit = RenderService.maxPlaneSide
            if info.width > limit || info.height > limit {
                throw ToolFailure("This image is too large to show (\(info.width) × \(info.height); the limit is "
                    + "\(limit) px per side).")
            }
            let view = doc.projection == .max ? "max projection" : "Z plane \(doc.z) of \(doc.seriesInfo.depth)"
            return (doc, "document \(doc.id), series \(doc.selectedSeries) (\"\(doc.seriesInfo.name)\"), \(view)")
        }
        let source: String
        let image: SendableImage
        if let viewport = await viewportImage(doc.id, maxPixels: maxPixels) {
            image = viewport
            source = "Viewport as shown in the window"
        } else {
            // Composited at the snapshot's size: no full-resolution image for a small preview.
            image = SendableImage(image: try await doc.renderPreview(maxPixels: maxPixels).image)
            source = "Whole plane (no window shows this document)"
        }
        let encoded = try await Self.offMain { () throws -> (Data, Int, Int) in
            let scaled = SnapshotImage.downscaled(image.image, maxPixels: maxPixels)
            return (try SnapshotImage.png(scaled), scaled.width, scaled.height)
        }
        return ToolResult(content: [.image(pngData: encoded.0),
                                    .text("\(source): \(caption), \(encoded.1) × \(encoded.2) px.")])
    }

    func exportImage(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let rawPath = try args.requiredString("path")
        let formatName = try args.string("format") ?? "jpeg"
        let (parsed, policy) = try Self.exportOptions(args)
        var options = parsed
        let format = options.format
        let separate = options.channels == .separate
        let raw = format == .tiffRaw

        // Where the files go (file system checks here, off the main actor).
        let target = try Self.exportTarget(rawPath, format: format, formatName: formatName)
        try Task.checkCancellation()

        // The view is frozen here; names come from this snapshot, as in the export sheet.
        let (doc, snapshot) = try await MainActor.run { () throws -> (OpenDocument, ExportSnapshot) in
            let doc = try resolve(id)
            let snapshot = doc.exportSnapshot()
            if snapshot.visibleChannels.isEmpty {
                throw ToolFailure("Every channel is hidden, so there is nothing to export. Show at least one channel "
                    + "with set_channel (visible: true) first.")
            }
            if raw, snapshot.projection == .max {
                throw ToolFailure("Raw data (tiff_raw) is exported per Z plane, not as a projection. Call "
                    + "set_projection with mode \"none\" first, or choose a rendered format.")
            }
            return (doc, snapshot)
        }
        if options.channels == .panel {
            options.panel = await MainActor.run { doc.panelStyle() }
        }
        let panel = options.channels == .panel
        let names: [String]
        if let stem = target.fileStem {
            names = Self.fileNames(stem: stem, suffixes: separate
                                    ? snapshot.visibleChannels.map { "_" + ExportPlacement.fileChannelName($0) }
                                    : [""],
                                   fileExtension: target.fileExtension)
        } else {
            names = ExportPlacement.names(for: snapshot, template: exportSettings?.exportNamingTemplate ?? NamingTemplate(),
                                          separate: separate, panel: panel, date: Date(),
                                          fileExtension: target.fileExtension)
        }
        let plan = ExportPlan(folder: target.folder, names: names, fileExtension: target.fileExtension, policy: policy,
                              options: options, createFolderIfMissing: false,
                              defaultFolder: exportSettings?.defaultFolder)
        let result: ExportRunResult
        do {
            result = try await ExportRunner.run(doc, snapshot: snapshot, plan: plan)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw ToolFailure(ToolErrorText.export(error, folder: target.folder))
        }
        if let exportSettings {
            await MainActor.run { _ = exportSettings.noteExportFolder(result.paths) }
        }

        let written = result.outcome.written
        let bytes = written.reduce(0) { sum, url in
            sum + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        let skipped = result.outcome.skipped
        var summary: String
        if written.isEmpty {
            summary = "Nothing was written: \(skipped == 1 ? "the file" : "all \(skipped) files") already existed "
                + "(if_exists \"skip\")."
        } else {
            summary = written.count == 1 ? "Exported 1 file" : "Exported \(written.count) files"
            if skipped > 0 { summary += "; skipped \(skipped) that already existed (if_exists \"skip\")" }
            summary += "."
        }
        let json: JSONValue = [
            "files": .array(written.map { .string($0.path) }),
            "bytes": .int(bytes),
            "skipped": .int(result.outcome.skipped),
        ]
        return ToolResult(content: [.text(summary), .text(Self.text(json))])
    }

    /// The export options shared by `export_image` and `export_batch` (format, quality, scale bar, channels,
    /// tint, scale, metadata) and the `if_exists` policy.
    static func exportOptions(_ args: ToolArguments) throws -> (ExportOptions, ConflictPolicy) {
        let format = try args.choice("format", ["jpeg": ExportFormat.jpeg, "png": .png, "tiff": .tiff8,
                                                "tiff_raw": .tiffRaw]) ?? .jpeg
        let quality = try args.int("quality", in: 1...100) ?? 90
        let scaleBar = try args.bool("scale_bar") ?? true
        let channels = try args.choice("channels", ["composite": ExportChannels.composite, "separate": .separate,
                                                     "panel": .panel]) ?? .composite
        let tint = try args.bool("tint_separate") ?? false
        let scale = try args.int("scale", in: 1...2) ?? 1
        let embed = try args.bool("embed_metadata") ?? true
        let policy = try args.choice("if_exists", ["add_number": ConflictPolicy.addNumber, "replace": .replace,
                                                   "skip": .skip]) ?? .addNumber
        let raw = format == .tiffRaw
        let options = ExportOptions(format: format, jpegQuality: Double(quality) / 100, scaleBar: !raw && scaleBar,
                                    scale: raw ? 1 : scale, channels: raw && channels == .panel ? .composite : channels,
                                    tintSeparateChannels: tint, embedMetadata: embed)
        return (options, policy)
    }

    func getMetadata(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let series = try args.int("series", in: 0...Int.max)
        let json = try await MainActor.run { () throws -> JSONValue in
            let doc = try resolve(id)
            let index = series ?? doc.selectedSeries
            let count = doc.file.series.count
            guard index < count else {
                throw ToolFailure("Series \(index) doesn't exist: this file has \(count) series "
                    + "(indices 0–\(count - 1)). Call list_series to see them.")
            }
            return Self.metadataJSON(doc, series: index)
        }
        return .json(json)
    }

    // MARK: - Power UX (Task 14)

    func soloChannel(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let c = try args.requiredInt("channel", in: 0...Int.max)
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            try Self.checkChannel(c, in: doc)
            surface(doc)
            doc.soloChannel(c)
            let summary = doc.soloedChannel == c
                ? "Channel \(c) is shown alone (solo). Call solo_channel with channel \(c) again to restore the "
                    + "previous visibility."
                : "Solo ended: the visibility from before the solo is restored."
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func setOverlay(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        guard let clipping = try args.bool("clipping") else {
            throw MCPError.invalidParams("set_overlay: \"clipping\" is required and must be true or false.")
        }
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            surface(doc)
            doc.clippingOverlay = clipping
            let summary = clipping
                ? "Clipping overlay on: blue marks pixels below min, red marks pixels at or above max."
                : "Clipping overlay off."
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func applyPalette(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let palette = try args.requiredChoice("palette", ["rgb": Palette.rgb, "publication_safe": Palette.publicationSafe,
                                                          "grey": Palette.grey])
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            surface(doc)
            doc.applyPalette(palette)
            let colours = doc.currentSettings.enumerated().filter { $0.element.visible }
                .map { "channel \($0.offset) \($0.element.lut.rawValue)" }
            let summary = "Applied the \(palette.mcpName) palette"
                + (colours.isEmpty ? "." : ": " + colours.joined(separator: ", ") + ".")
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func undo(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            surface(doc)
            guard let action = doc.undo() else {
                throw ToolFailure("There is nothing to undo in document \(doc.id): no display settings or analysis "
                    + "has changed since it was opened (or everything is already undone).")
            }
            return ("Undid \(action.rawValue).", self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func redo(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            surface(doc)
            guard let action = doc.redo() else {
                throw ToolFailure("There is nothing to redo in document \(doc.id): redo is only available right "
                    + "after undo.")
            }
            return ("Redid \(action.rawValue).", self.state(doc))
        }
        return .changed(summary, state: state)
    }

    func setViewMode(_ args: ToolArguments) async throws -> ToolResult {
        let id = try args.document()
        let mode = try args.requiredChoice("mode", ["composite": ViewMode.composite, "split": ViewMode.split])
        let grayscale = try args.bool("grayscale")
        let merge = try args.bool("merge")
        let (summary, state) = try await MainActor.run { () throws -> (String, JSONValue) in
            let doc = try resolve(id)
            surface(doc)
            if let grayscale { doc.splitGrayscale = grayscale }
            if let merge { doc.splitShowsMerge = merge }
            doc.viewMode = mode
            let summary: String
            switch mode {
            case .composite:
                summary = "Showing the composite."
            case .split:
                let tiles = doc.splitTiles
                if tiles.isEmpty {
                    summary = "Split view on, but every channel is hidden, so the grid is empty. Show a channel with "
                        + "set_channel (visible: true)."
                } else {
                    let (columns, rows) = SplitGrid.dimensions(count: tiles.count)
                    let names = tiles.map { $0.channel.map { "channel \($0)" } ?? "merge" }
                    summary = "Split view: \(tiles.count) tile\(tiles.count == 1 ? "" : "s") in \(rows) × \(columns) ("
                        + names.joined(separator: ", ") + ")"
                        + (doc.splitGrayscale ? ", single channels in grey." : ".")
                }
            }
            return (summary, self.state(doc))
        }
        return .changed(summary, state: state)
    }

    // MARK: - Helpers (main actor)

    /// The document with `id`, or the frontmost one.
    @MainActor func resolve(_ id: DocumentID?) throws -> OpenDocument {
        do {
            return try viewer.document(id)
        } catch let error as ViewerError {
            throw ToolFailure(ToolErrorText.sentence(for: error))
        }
    }

    /// A change to a document that is not frontmost brings its window forward, so the user sees it happen.
    @MainActor func surface(_ doc: OpenDocument) {
        guard viewer.frontmost != doc.id else { return }
        bridge?.bringToFront(document: doc.id)
    }

    @MainActor static func checkChannel(_ c: Int, in doc: OpenDocument) throws {
        let count = doc.seriesInfo.channels.count
        guard c < count else {
            throw ToolFailure("Channel \(c) doesn't exist: series \(doc.selectedSeries) has \(count) channel"
                + (count == 1 ? " (index 0)." : "s (indices 0–\(count - 1))."))
        }
    }

    @MainActor private func viewportImage(_ id: DocumentID, maxPixels: Int) async -> SendableImage? {
        guard let bridge, let image = await bridge.viewportSnapshot(document: id, maxPixels: maxPixels) else {
            return nil
        }
        return SendableImage(image: image)
    }

    /// The document's state JSON, with the zoom of the window that shows it (null without one).
    @MainActor func state(_ doc: OpenDocument) -> JSONValue {
        Self.stateJSON(doc, zoom: bridge?.viewportZoom(document: doc.id))
    }

    /// The document's view state as agents see it (snake_case; z is 0-based). `zoom` is the window's zoom, or
    /// nil (JSON null) when no window shows the document: it is never guessed.
    @MainActor public static func stateJSON(_ doc: OpenDocument, zoom: Double?) -> JSONValue {
        let s = doc.stateSnapshot()
        let info = doc.seriesInfo
        let channels: [JSONValue] = s.channels.enumerated().map { i, c in
            let bitDepth = info.channels.indices.contains(i) ? info.channels[i].bitDepth : 8
            return [
                "index": .int(i),
                "visible": .bool(c.visible),
                "color": .string(ChannelColor.name(of: c)),
                "min": .int(c.min),
                "max": .int(c.max),
                "gamma": .double(Self.rounded(Double(c.gamma))),
                "bit_depth": .int(bitDepth),
                "max_value": .int(OpenDocument.maxValue(bitDepth: bitDepth)),
            ]
        }
        let base: JSONValue = [
            "document": .int(doc.id.raw),
            "file": .string(doc.file.url.path),
            "series": .int(s.series),
            "series_name": .string(s.seriesName),
            "z": .int(s.z),
            "depth": .int(s.depth),
            "t": .int(doc.t),
            "frames": .int(s.frames),
            "projection": .string(s.projection.rawValue),
            "zoom": zoom.map { JSONValue.double(Self.rounded($0)) } ?? .null,
            "pixel_size_um": .double(s.pixelSizeMicrons),
            "z_step_um": s.zStepMicrons.map(JSONValue.double) ?? .null,
            "clipping_overlay": .bool(doc.clippingOverlay),
            "view_mode": .string(doc.viewMode.rawValue),
            "split_grayscale": .bool(doc.splitGrayscale),
            "split_merge": .bool(doc.splitShowsMerge),
            "split_tiles": .array(doc.splitTiles.map { tile -> JSONValue in
                tile.channel.map(JSONValue.int) ?? .string("merge")
            }),
            "solo_channel": doc.soloedChannel.map(JSONValue.int) ?? .null,
            "can_undo": .bool(doc.canUndo),
            "can_redo": .bool(doc.canRedo),
            "channels": .array(channels),
        ]
        guard let analysis = analysisStateJSON(doc), var object = base.objectValue else { return base }
        object["analysis"] = analysis
        return .object(object)
    }

    static func seriesJSON(_ file: LIFFile, index: Int) -> JSONValue {
        let s = file.series[index]
        return [
            "index": .int(index),
            "name": .string(s.name),
            "path": .string(s.path.joined(separator: "/")),
            "width": .int(s.width),
            "height": .int(s.height),
            "depth": .int(s.depth),
            "frames": .int(s.frames),
            "channels": .array(s.channels.map { c -> JSONValue in
                [
                    "index": .int(c.index),
                    "name": .string(RenderService.channelName(c)),
                    "lut": .string(c.defaultLUT.rawValue),
                    "bit_depth": .int(c.bitDepth),
                ]
            }),
            "pixel_size_um": ["x": .double(s.pixelSizeMicrons.x), "y": .double(s.pixelSizeMicrons.y)],
            "z_step_um": s.zStepMicrons.map { JSONValue.double(abs($0)) } ?? .null,
            "readable": .bool(file.unreadable[s.id] == nil),
        ]
    }

    @MainActor static func metadataJSON(_ doc: OpenDocument, series index: Int) -> JSONValue {
        let s = doc.file.series[index]
        let m = s.metadata
        func optional(_ v: Double?) -> JSONValue { v.map(JSONValue.double) ?? .null }
        func optional(_ v: String?) -> JSONValue { v.map(JSONValue.string) ?? .null }
        let date = m.acquisitionDate.map { ISO8601DateFormatter().string(from: $0) }
        return [
            "document": .int(doc.id.raw),
            "series": .int(index),
            "name": .string(s.name),
            "path": .string(s.path.joined(separator: "/")),
            "objective": optional(m.objective),
            "magnification": optional(m.magnification),
            "numerical_aperture": optional(m.numericalAperture),
            "zoom": optional(m.zoom),
            "pinhole_airy": optional(m.pinholeAiry),
            "immersion": optional(m.immersion),
            "lasers": .array(m.lasers.map(JSONValue.string)),
            "system_type": optional(m.systemType),
            "microscope_model": optional(m.microscopeModel),
            "acquisition_date": optional(date),
            "width": .int(s.width),
            "height": .int(s.height),
            "depth": .int(s.depth),
            "frames": .int(s.frames),
            "pixel_size_um": ["x": .double(s.pixelSizeMicrons.x), "y": .double(s.pixelSizeMicrons.y)],
            "z_step_um": s.zStepMicrons.map { JSONValue.double(abs($0)) } ?? .null,
            "channels": Self.seriesJSON(doc.file, index: index)["channels"] ?? [],
            "readable": .bool(doc.file.unreadable[s.id] == nil),
        ]
    }

    // MARK: - Helpers (any context)

    /// Where `export_image` writes: an existing folder (names from the template), or a file in an existing
    /// folder whose extension matches the format.
    struct ExportTarget: Equatable {
        var folder: URL
        /// The file name without extension when `path` names a file.
        var fileStem: String?
        var fileExtension: String
    }

    /// File-mode names: `stem` (sanitised) plus each suffix, the stem shortened so that every name with "." and
    /// the extension fits in 255 UTF-8 bytes (as `ExportPlacement.names` does for the series part).
    static func fileNames(stem: String, suffixes: [String], fileExtension ext: String) -> [String] {
        let limit = ExportPlacement.maxNameBytes - 1 - ext.utf8.count
        let base = NamingTemplate.sanitize(stem)
        return suffixes.map { suffix in
            var s = base
            while (s + suffix).utf8.count > limit, !s.isEmpty { s.removeLast() }
            var name = s + suffix
            while name.utf8.count > limit { name.removeLast() }
            return name.isEmpty ? "export" : name
        }
    }

    static func extensions(for format: ExportFormat) -> [String] {
        switch format {
        case .jpeg: return ["jpg", "jpeg"]
        case .png: return ["png"]
        case .tiff8, .tiffRaw: return ["tif", "tiff"]
        }
    }

    static func exportTarget(_ rawPath: String, format: ExportFormat, formatName: String,
                             fileManager fm: FileManager = .default) throws -> ExportTarget {
        let path = (rawPath as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw ToolFailure("export_image needs an absolute path, and \"\(rawPath)\" is relative.")
        }
        let allowed = extensions(for: format)
        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if exists, isDirectory.boolValue {
            try checkWritable(url, fm)
            return ExportTarget(folder: url, fileStem: nil, fileExtension: allowed[0])
        }
        if exists, url.pathExtension.isEmpty {
            throw ToolFailure("\(url.path) is an existing file without an extension, not a folder. Give a folder, or "
                + "a file path ending in .\(allowed[0]).")
        }
        if path.hasSuffix("/") || url.pathExtension.isEmpty {
            throw ToolFailure("The folder \(url.path) doesn't exist. Give an existing folder, or a file path ending "
                + "in .\(allowed[0]).")
        }
        let ext = url.pathExtension
        guard allowed.contains(ext.lowercased()) else {
            throw ToolFailure("The file name ends in .\(ext), which doesn't match format \"\(formatName)\". Use "
                + allowed.map { "." + $0 }.joined(separator: " or ") + ", or set format to match the extension.")
        }
        let folder = url.deletingLastPathComponent()
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ToolFailure("The folder \(folder.path) doesn't exist, so \(url.lastPathComponent) can't be "
                + "written there. Give a path in an existing folder.")
        }
        try checkWritable(folder, fm)
        return ExportTarget(folder: folder, fileStem: url.deletingPathExtension().lastPathComponent, fileExtension: ext)
    }

    private static func checkWritable(_ folder: URL, _ fm: FileManager) throws {
        guard fm.isWritableFile(atPath: folder.path) else {
            throw ToolFailure("Odak can't write to the folder \(folder.path) (permission denied). Choose another "
                + "folder.")
        }
    }

    static func openFailure(_ error: any Error, url: URL) -> String {
        let name = url.lastPathComponent
        switch error {
        case LIFError.notALIF: return "The file \(name) isn't a Leica LIF file (its contents are not in the LIF format)."
        case LIFError.outOfRange: return "The file \(name) contains no image series."
        case let error as LIFError: return "The file \(name) can't be opened. " + ToolErrorText.lif(error)
        default: return "The file \(name) can't be opened. " + ToolErrorText.sentence(for: error)
        }
    }

    /// Runs `body` in a detached task, forwarding cancellation of the calling task to it.
    static func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func text(_ value: JSONValue) -> String { String(decoding: value.serialized(), as: UTF8.self) }

    static func rounded(_ d: Double) -> Double { d.isFinite ? (d * 10_000).rounded() / 10_000 : 0 }

    static func number(_ d: Double) -> String { ToolArguments.format(d) }
}

// MARK: - Supporting types

private struct ResourceEntry: Sendable {
    let uri: String
    let name: String
}

/// What `get_histogram` computes, captured on the main actor.
struct HistogramJob: Sendable {
    let ref: SendableLIFFile
    let document: DocumentID
    let series: Int
    let channel: Int
    let z: Int
    let t: Int
    let projected: Bool
    let bitDepth: Int
}

/// `@unchecked Sendable`: `CGImage` is immutable once created.
struct SendableImage: @unchecked Sendable {
    let image: CGImage
}

/// `set_channel`'s `color`: a LUT preset name or "#rrggbb".
struct ChannelColor: Equatable {
    var preset: LUTPreset?
    var custom: SIMD3<Float>?

    init(parsing text: String, tool: String) throws {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let preset = LUTPreset(rawValue: s == "gray" ? "grey" : s) {
            self.preset = preset
            return
        }
        let hex = s.hasPrefix("#") ? String(s.dropFirst()) : ""
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else {
            throw MCPError.invalidParams("\(tool): \"color\" must be a preset name (red, green, blue, cyan, magenta, "
                + "yellow, grey) or a hex colour \"#rrggbb\"; got \"\(text)\".")
        }
        custom = SIMD3(Float((value >> 16) & 0xff) / 255, Float((value >> 8) & 0xff) / 255, Float(value & 0xff) / 255)
    }

    /// The preset name, or "#rrggbb" for a custom colour.
    static func name(of settings: ChannelSettings) -> String {
        guard let c = settings.customColor else { return settings.lut.rawValue }
        func byte(_ f: Float) -> Int { Int((min(max(f, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(c.x), byte(c.y), byte(c.z))
    }
}

/// Downscaling and PNG encoding for `get_snapshot` (off the main actor).
public enum SnapshotImage {
    /// `image` scaled so that its longer side is at most `maxPixels` (unchanged when it already fits).
    public static func downscaled(_ image: CGImage, maxPixels: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxPixels, maxPixels > 0 else { return image }
        let factor = Double(maxPixels) / Double(longest)
        let width = max(1, Int((Double(image.width) * factor).rounded()))
        let height = max(1, Int((Double(image.height) * factor).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return image
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    public static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil)
        else { throw ToolFailure("The snapshot couldn't be encoded as PNG.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ToolFailure("The snapshot couldn't be encoded as PNG.")
        }
        return data as Data
    }
}

extension ToolResult {
    static func json(_ value: JSONValue) -> ToolResult {
        ToolResult(content: [.text(ViewerMCPHost.text(value))])
    }

    /// A state-changing tool's result: a sentence, then the document's state JSON.
    static func changed(_ summary: String, state: JSONValue) -> ToolResult {
        ToolResult(content: [.text(summary), .text(ViewerMCPHost.text(state))])
    }

    static func failure(_ message: String) -> ToolResult {
        ToolResult(content: [.text(message)], isError: true)
    }
}
