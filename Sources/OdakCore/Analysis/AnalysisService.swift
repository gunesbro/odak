import Foundation
import LIFKit
import LIFAnalysis

/// A file handed to the analysis service. `@unchecked Sendable`: `LIFFile` is immutable after parsing (see
/// `SendableLIFFile`).
public struct AnalysisFile: @unchecked Sendable {
    public let file: LIFFile

    public init(_ file: LIFFile) {
        self.file = file
    }
}

/// Where an analysis takes its cells from.
public enum AnalysisCells: Sendable, Equatable {
    /// Segment nuclei and grow cells from them.
    case nuclei
    /// Count again in the cells of this analysis (after edits, or cells marked by hand). Its cell origin and edit
    /// counts carry over.
    case existing(SeriesAnalysis)
}

/// Everything one analysis run needs (value data, taken on the main actor).
public struct AnalysisJob: Sendable {
    public var source: AnalysisFile
    public var series: Int
    /// The slice, 0-based.
    public var z: Int
    public var presetName: String
    public var parameters: PunctaParameters
    public var segmentation: SegmentationParameters
    public var roles: ChannelRoles
    public var cells: AnalysisCells
    /// Also score every slice of the stack (for "x % of the stack's best" and the best-focus slice). One plane read
    /// per slice.
    public var stackFocus: Bool

    public init(file: LIFFile, series: Int, z: Int, preset: AnalysisPreset, parameters: PunctaParameters? = nil,
                roles: ChannelRoles? = nil, cells: AnalysisCells = .nuclei, stackFocus: Bool = true) {
        source = AnalysisFile(file)
        self.series = series
        self.z = z
        presetName = preset.name
        self.parameters = parameters ?? preset.puncta
        segmentation = preset.segmentation
        let channels = file.series.indices.contains(series) ? file.series[series].channels : []
        self.roles = roles ?? preset.resolvedRoles(for: channels)
        self.cells = cells
        self.stackFocus = stackFocus
    }
}

/// Identifies whose analysis a run is, for latest-wins: a new run with the same key cancels the previous one.
public struct AnalysisKey: Hashable, Sendable {
    public let scope: String
    public let series: Int

    public init(scope: String, series: Int) {
        self.scope = scope
        self.series = series
    }

    public init(document: DocumentID, series: Int) {
        self.init(scope: "document \(document.raw)", series: series)
    }
}

/// Where a run is, for a progress display.
public struct AnalysisProgress: Sendable, Equatable {
    public enum Stage: String, Sendable, CaseIterable {
        case readingPlanes, findingNuclei, growingCells, detectingPuncta, measuring
    }

    public let stage: Stage
    /// 0…1 over the whole run.
    public let fraction: Double

    public init(stage: Stage, fraction: Double) {
        self.stage = stage
        self.fraction = fraction
    }
}

/// Runs puncta analyses off the main actor.
///
/// - `analyze` reads the raw planes (never display settings), finds cells (from nuclei, or reuses existing ones),
///   detects and classifies puncta, and returns a compact `SeriesAnalysis`. Cancellable (cancel the calling task,
///   or `cancel(_:)`); with a key, latest wins: a new run for the same key cancels the older one, which throws
///   `CancellationError`. Image-sized intermediates (planes, label images, DoG) live only inside the run.
/// - `reclassify` is step 6 only (no pixels): instant, and equal to a full run with the new rThresh/redMinimumSD.
/// - `applyEdit` changes the cells and recounts the affected cells only (the others keep their spots).
public actor AnalysisService {
    public static let shared = AnalysisService()

    private var running: [AnalysisKey: (token: UInt64, task: Task<SeriesAnalysis, Error>)] = [:]
    private var nextToken: UInt64 = 0

    public init() {}

    /// Analyses `job`. `progress` is called from the worker thread. Throws `AnalysisError` for refused input,
    /// `CancellationError` when cancelled or superseded (same key), and plane-reading errors (`LIFError`).
    public func analyze(_ job: AnalysisJob, key: AnalysisKey? = nil,
                        progress: @escaping @Sendable (AnalysisProgress) -> Void = { _ in }) async throws -> SeriesAnalysis {
        nextToken &+= 1
        let token = nextToken
        let task = Task.detached(priority: .userInitiated) { () throws -> SeriesAnalysis in
            // A cancelled or superseded run stops reporting progress at once.
            try Self.run(job, progress: { if !Task.isCancelled { progress($0) } }, isCancelled: { Task.isCancelled })
        }
        if let key {
            running[key]?.task.cancel()
            running[key] = (token, task)
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        if let key {
            guard running[key]?.token == token else { throw CancellationError() }   // superseded or cancelled
            running[key] = nil
        }
        try Task.checkCancellation()
        return try result.get()
    }

    /// Cancels the run for `key` (it throws `CancellationError`).
    public func cancel(_ key: AnalysisKey) {
        running[key]?.task.cancel()
        running[key] = nil
    }

    /// Cancels every run whose key has this scope (a closed document).
    public func cancelAll(scope: String) {
        for (key, entry) in running where key.scope == scope {
            entry.task.cancel()
            running[key] = nil
        }
    }

    public func isRunning(_ key: AnalysisKey) -> Bool { running[key] != nil }

    /// Re-classification with new rThresh / redMinimumSD (see `SeriesAnalysis.reclassified(with:)`).
    public nonisolated func reclassify(_ analysis: SeriesAnalysis, parameters: PunctaParameters) throws -> SeriesAnalysis {
        try analysis.reclassified(with: parameters)
    }

    /// Applies one cell edit to `analysis` and recounts the cells it changed, reading the analysed slice of
    /// `source`. The result equals a full run with `.existing` cells. An edit that changes nothing returns
    /// `analysis` unchanged. Cancellable.
    public func applyEdit(_ op: CellEditOp, to analysis: SeriesAnalysis, in source: AnalysisFile) async throws -> SeriesAnalysis {
        let task = Task.detached(priority: .userInitiated) { () throws -> SeriesAnalysis in
            try Self.edit(op, base: analysis, file: source.file, isCancelled: { Task.isCancelled })
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// An analysis with no cells yet, for cells marked by hand (click or draw) on a series without a nuclear
    /// channel: the slice, parameters, roles, saturation and focus are set; nothing is counted.
    public func emptyAnalysis(_ job: AnalysisJob) async throws -> SeriesAnalysis {
        let task = Task.detached(priority: .userInitiated) { () throws -> SeriesAnalysis in
            try Self.prepare(job, empty: true, isCancelled: { Task.isCancelled }).analysis
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - The pipeline (blocking; runs in detached tasks)

    /// A validated job with its planes read.
    private struct Prepared {
        var analysis: SeriesAnalysis
        let red: Image2D<Float>
        let green: Image2D<Float>
        /// CellProfiler's loading scale of the red and green channels (cytoplasm image).
        let redScale: IntensityScale
        let greenScale: IntensityScale
        let pixelSize: Double
        let parameters: PunctaParameters
    }

    /// CellProfiler's loading scale for a channel, from its sample size (`IntensityScale.bioFormats`).
    static func intensityScale(_ info: LIFSeries, channel: Int) -> IntensityScale {
        .bioFormats(bytesPerSample: info.channels[channel].bytesPerSample)
    }

    /// Square pixel size of a series. Leica stores X and Y lengths separately; values that agree to 0.1 % are the
    /// same pixel size written twice (rounding of the stored lengths), so X is used for both.
    static func squarePixelSize(_ info: LIFSeries) throws -> Double {
        let x = info.pixelSizeMicrons.x, y = info.pixelSizeMicrons.y
        guard x.isFinite, x > 0 else { throw AnalysisError.invalidPixelSize(x) }
        guard y.isFinite, y > 0 else { throw AnalysisError.invalidPixelSize(y) }
        guard abs(x - y) <= 1e-3 * max(x, y) else { throw AnalysisError.nonSquarePixels(x: x, y: y) }
        return x
    }

    static func image(_ file: LIFFile, series: Int, channel: Int, z: Int) throws -> Image2D<Float> {
        let plane = try file.plane(series: series, channel: channel, z: z)
        return AnalysisPlanes.image(plane)
    }

    /// Validation, plane reads, saturation and focus: the analysis without cells or spots.
    private static func prepare(_ job: AnalysisJob, empty: Bool = false, isCancelled: () -> Bool,
                                progress: (AnalysisProgress) -> Void = { _ in }) throws -> Prepared {
        HeavyWorkProbe.note("analyze puncta")
        let file = job.source.file
        guard file.series.indices.contains(job.series) else {
            throw AnalysisError.seriesOutOfRange(series: job.series, count: file.series.count)
        }
        let info = file.series[job.series]
        guard file.unreadable[info.id] == nil else { throw AnalysisError.unreadableSeries(series: job.series) }
        guard job.z >= 0, job.z < info.depth else { throw AnalysisError.sliceOutOfRange(z: job.z, depth: info.depth) }
        let pixel = try squarePixelSize(info)
        let parameters: PunctaParameters
        do {
            parameters = try job.parameters.validated()
        } catch let error as PunctaError {
            throw AnalysisError(error)
        }
        var needsNuclei = false
        if case .nuclei = job.cells, !empty { needsNuclei = true }
        if let problem = job.roles.problem(channelCount: info.channels.count, needsNuclei: needsNuclei) { throw problem }
        guard let redChannel = job.roles.red, let greenChannel = job.roles.green else {
            throw AnalysisError.missingRole(.red)
        }
        progress(AnalysisProgress(stage: .readingPlanes, fraction: 0))
        let red = try image(file, series: job.series, channel: redChannel, z: job.z)
        let green = try image(file, series: job.series, channel: greenChannel, z: job.z)
        if isCancelled() { throw CancellationError() }

        var saturation: [Int: Double] = [
            redChannel: AnalysisPlanes.saturationPercent(red, bitDepth: info.channels[redChannel].bitDepth),
            greenChannel: AnalysisPlanes.saturationPercent(green, bitDepth: info.channels[greenChannel].bitDepth),
        ]
        if needsNuclei, let n = job.roles.nuclei {
            // Read again by the nuclei step; this read is small next to segmentation.
            let nuclei = try image(file, series: job.series, channel: n, z: job.z)
            saturation[n] = AnalysisPlanes.saturationPercent(nuclei, bitDepth: info.channels[n].bitDepth)
        }

        let score = SlicePolicy.focusScore(red)
        var focus = FocusInfo(score: score, bestZ: job.z, bestScore: score)
        if job.stackFocus, info.depth > 1 {
            guard let scores = try SlicePolicy.focusScores(file, series: job.series, channel: redChannel,
                                                           isCancelled: isCancelled) else {
                throw CancellationError()
            }
            let best = SlicePolicy.best(scores)
            focus = FocusInfo(score: scores[job.z], bestZ: best, bestScore: scores[best])
        }

        var cellOrigin = CellOrigin.manual
        var edits = EditSummary()
        switch job.cells {
        case .nuclei:
            cellOrigin = empty ? .manual : .nuclei
        case .existing(let base):
            cellOrigin = empty ? .manual : base.cellOrigin
            edits = empty ? EditSummary() : base.edits
        }
        let analysis = SeriesAnalysis(
            series: job.series, seriesName: info.name, z: job.z, depth: info.depth, width: info.width,
            height: info.height, pixelSizeMicrons: pixel, presetName: job.presetName, parameters: parameters,
            segmentation: job.segmentation, roles: job.roles, cellOrigin: cellOrigin, cells: [], spots: [],
            dogStandardDeviation: 0, prominence: 0, edits: edits, saturation: saturation, focus: focus)
        return Prepared(analysis: analysis, red: red, green: green,
                        redScale: intensityScale(info, channel: redChannel),
                        greenScale: intensityScale(info, channel: greenChannel), pixelSize: pixel,
                        parameters: parameters)
    }

    /// The whole analysis of one series (blocking).
    static func run(_ job: AnalysisJob, progress: (AnalysisProgress) -> Void,
                    isCancelled: () -> Bool) throws -> SeriesAnalysis {
        let prepared = try prepare(job, isCancelled: isCancelled, progress: progress)
        var analysis = prepared.analysis
        let file = job.source.file

        // Cells.
        let masks: [CellMask]
        switch job.cells {
        case .existing(let base):
            guard base.width == analysis.width, base.height == analysis.height else {
                throw AnalysisError.staleAnalysis(series: job.series)
            }
            masks = base.cellMasks().filter { $0.area > 0 }
            guard !masks.isEmpty else { throw AnalysisError.noCells }
        case .nuclei:
            progress(AnalysisProgress(stage: .findingNuclei, fraction: 0.1))
            guard let n = job.roles.nuclei else { throw AnalysisError.noNuclearChannel }
            do {
                // The nuclei result holds image-sized label arrays: it lives only in this scope.
                let nucleiImage = try image(file, series: job.series, channel: n, z: job.z)
                let nuclei = Segmentation.nuclei(nucleiImage, pixelSizeMicrons: prepared.pixelSize, job.segmentation,
                                                 scale: intensityScale(file.series[job.series], channel: n),
                                                 isCancelled: isCancelled)
                if nuclei.wasCancelled { throw CancellationError() }
                progress(AnalysisProgress(stage: .growingCells, fraction: 0.35))
                let cytoplasm = Segmentation.cytoplasmImage(red: prepared.red, redScale: prepared.redScale,
                                                            green: prepared.green, greenScale: prepared.greenScale)
                let grown = Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, job.segmentation,
                                               isCancelled: isCancelled)
                if grown.wasCancelled { throw CancellationError() }
                masks = grown.cells.filter { $0.area > 0 }
            }
        }
        if isCancelled() { throw CancellationError() }

        // Puncta.
        progress(AnalysisProgress(stage: .detectingPuncta, fraction: 0.6))
        let detected = try detect(prepared.red, prepared.green, cells: masks, pixelSize: prepared.pixelSize,
                                  z: job.z, parameters: prepared.parameters, isCancelled: isCancelled)
        progress(AnalysisProgress(stage: .measuring, fraction: 0.95))
        analysis.cells = masks.map { CellRecord($0, redStatistics: detected.redStatisticsByCell[$0.id] ?? zeroStats) }
        // Counting again in the same cells keeps their numbering's high-water mark (owner ruling M12).
        if case .existing(let base) = job.cells { analysis.highestCellID = base.highestCellID }
        analysis.spots = detected.spots
        analysis.dogStandardDeviation = detected.dogStandardDeviation
        analysis.prominence = detected.prominence
        return analysis
    }

    static let zeroStats = IJStatistics(pixelCount: 0, mean: 0, standardDeviation: 0)

    private static func detect(_ red: Image2D<Float>, _ green: Image2D<Float>, cells: [CellMask], pixelSize: Double,
                               z: Int, parameters: PunctaParameters, isCancelled: () -> Bool) throws -> DetectedSpots {
        let detected: DetectedSpots
        do {
            detected = try Puncta.detect(red: red, green: green, cells: cells, pixelWidthMicrons: pixelSize,
                                         pixelHeightMicrons: pixelSize, z: z, parameters: parameters,
                                         isCancelled: isCancelled)
        } catch let error as PunctaError {
            throw AnalysisError(error)
        }
        if detected.wasCancelled { throw CancellationError() }
        return detected
    }

    /// One cell edit and the recount of the cells it changed (blocking).
    static func edit(_ op: CellEditOp, base: SeriesAnalysis, file: LIFFile,
                     isCancelled: () -> Bool) throws -> SeriesAnalysis {
        HeavyWorkProbe.note("edit cells")
        guard file.series.indices.contains(base.series) else {
            throw AnalysisError.seriesOutOfRange(series: base.series, count: file.series.count)
        }
        let info = file.series[base.series]
        guard base.z < info.depth, base.width == info.width, base.height == info.height else {
            throw AnalysisError.staleAnalysis(series: base.series)
        }
        guard let redChannel = base.roles.red, let greenChannel = base.roles.green,
              info.channels.indices.contains(redChannel), info.channels.indices.contains(greenChannel) else {
            throw AnalysisError.missingRole(base.roles.red == nil ? .red : .green)
        }
        let pixel = try squarePixelSize(info)
        var masks = base.cellMasks()
        let ids = Set(masks.map(\.id))
        var edits = base.edits
        var affected: Set<Int> = []
        var planes: (red: Image2D<Float>, green: Image2D<Float>)?
        func readPlanes() throws -> (red: Image2D<Float>, green: Image2D<Float>) {
            if let planes { return planes }
            let red = try image(file, series: base.series, channel: redChannel, z: base.z)
            let green = try image(file, series: base.series, channel: greenChannel, z: base.z)
            let p = (red: red, green: green)
            planes = p
            return p
        }
        func line(_ points: [CellPoint]) -> [(x: Double, y: Double)] { points.map { (x: $0.x, y: $0.y) } }

        switch op {
        case .delete(let requested):
            if let unknown = requested.subtracting(ids).min() { throw AnalysisError.unknownCell(unknown) }
            guard !requested.isEmpty else { return base }
            masks = CellEdit.delete(requested, from: masks)
            edits.deleted += requested.count
        case .merge(let requested):
            if let unknown = requested.subtracting(ids).min() { throw AnalysisError.unknownCell(unknown) }
            let merged = CellEdit.merge(requested, in: masks)
            guard merged != masks, let keep = requested.min() else { return base }
            masks = merged
            affected = [keep]
            edits.merged += 1
        case let .split(id, points):
            guard ids.contains(id) else { throw AnalysisError.unknownCell(id) }
            let cut = CellEdit.split(id, byLine: line(points), in: masks, highestId: base.highestCellID)
            guard cut != masks else { return base }
            affected = Set(cut.map(\.id)).subtracting(ids).union([id])
            masks = cut
            edits.split += 1
        case let .addByClick(x, y):
            let p = try readPlanes()
            let cytoplasm = Segmentation.cytoplasmImage(red: p.red, redScale: intensityScale(info, channel: redChannel),
                                                        green: p.green,
                                                        greenScale: intensityScale(info, channel: greenChannel))
            let grown = Segmentation.cellFromClick(x: x, y: y, cytoplasm: cytoplasm, pixelSizeMicrons: pixel,
                                                   existing: masks, base.segmentation, isCancelled: isCancelled)
            if grown.wasCancelled { throw CancellationError() }
            guard let cell = grown.cells.first else { throw AnalysisError.noCellAtPoint(x: x, y: y) }
            let added = CellEdit.add(cell, to: masks, highestId: base.highestCellID)
            guard added.count > masks.count, let new = added.last else { throw AnalysisError.noCellAtPoint(x: x, y: y) }
            masks = added
            affected = [new.id]
            edits.addedByClick += 1
        case .addOutline(let points):
            let drawn = Segmentation.cellFromPolygon(line(points), width: base.width, height: base.height,
                                                     id: CellEdit.nextId(masks))
            let added = CellEdit.add(drawn, to: masks, highestId: base.highestCellID)
            guard added.count > masks.count, let new = added.last else { throw AnalysisError.emptyOutline }
            masks = added
            affected = [new.id]
            edits.addedByDrawing += 1
        case let .redraw(id, points):
            guard let index = masks.firstIndex(where: { $0.id == id }) else { throw AnalysisError.unknownCell(id) }
            var others = masks
            others.remove(at: index)
            let drawn = Segmentation.cellFromPolygon(line(points), width: base.width, height: base.height,
                                                     id: CellEdit.nextId(others))
            let clipped = CellEdit.add(drawn, to: others)
            guard clipped.count > others.count, let new = clipped.last else { throw AnalysisError.emptyOutline }
            masks[index] = CellMask(id: id, width: base.width, height: base.height, bounds: new.bounds,
                                    localBits: new.localBits)
            affected = [id]
            edits.outlinesEdited += 1
        case let .reshape(id, from, to):
            guard ids.contains(id) else { throw AnalysisError.unknownCell(id) }
            let old = Segmentation.cellFromPolygon(line(from), width: base.width, height: base.height, id: 0)
            let new = Segmentation.cellFromPolygon(line(to), width: base.width, height: base.height, id: 0)
            let reshaped = CellEdit.reshape(id, from: old, to: new, in: masks)
            guard reshaped != masks else { return base }
            masks = reshaped
            affected = [id]
            edits.outlinesEdited += 1
        }
        if isCancelled() { throw CancellationError() }

        var out = base
        out.edits = edits
        var newSpots: [Int: [Spot]] = [:]
        var newStats: [Int: IJStatistics] = [:]
        let changed = masks.filter { affected.contains($0.id) }
        if !changed.isEmpty {
            let p = try readPlanes()
            let detected = try detect(p.red, p.green, cells: changed, pixelSize: pixel, z: base.z,
                                      parameters: base.parameters, isCancelled: isCancelled)
            for spot in detected.spots { newSpots[spot.cell, default: []].append(spot) }
            newStats = detected.redStatisticsByCell
            out.dogStandardDeviation = detected.dogStandardDeviation
            out.prominence = detected.prominence
        }
        var oldRecords: [Int: CellRecord] = [:]
        for record in base.cells { oldRecords[record.id] = record }
        var oldSpots: [Int: [Spot]] = [:]
        for spot in base.spots { oldSpots[spot.cell, default: []].append(spot) }
        out.cells = masks.compactMap { mask -> CellRecord? in
            if affected.contains(mask.id) { return CellRecord(mask, redStatistics: newStats[mask.id] ?? zeroStats) }
            return oldRecords[mask.id]
        }
        out.spots = masks.flatMap { mask -> [Spot] in
            affected.contains(mask.id) ? newSpots[mask.id] ?? [] : oldSpots[mask.id] ?? []
        }
        // Numbers of deleted (or merged away) cells stay used (owner ruling M12).
        out.highestCellID = base.highestCellID
        out.date = SeriesAnalysis.now()
        return out
    }
}
