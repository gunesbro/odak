import Foundation
import LIFKit
import LIFAnalysis

/// Puncta analysis of a document's series: runs (latest wins per series), re-classification and cell edits (named
/// undo steps shared with the display settings' Edit ▸ Undo), condition labels, and saving in the sidecar.
/// Analyses read raw pixels only: display changes never invalidate them.
@MainActor
extension OpenDocument {
    // MARK: Reading

    /// The analysis of `series`, or nil.
    public func analysis(for series: Int) -> SeriesAnalysis? { analyses[series] }

    /// The analysis of the series on screen, or nil.
    public var currentAnalysis: SeriesAnalysis? { analyses[selectedSeries] }

    /// True when the analysis of `series` no longer fits the file (its slice or image size does not exist).
    public func isAnalysisStale(_ series: Int) -> Bool {
        guard let a = analyses[series] else { return false }
        guard file.series.indices.contains(series) else { return true }
        let info = file.series[series]
        return a.z >= info.depth || a.width != info.width || a.height != info.height
    }

    /// The latest-wins key of `series`' analysis runs.
    public func analysisKey(_ series: Int) -> AnalysisKey { AnalysisKey(document: id, series: series) }

    /// The condition label of `series`: the user's, else the series name without a trailing copy index.
    public func conditionLabel(for series: Int) -> String {
        if let label = conditionLabels[series] { return label }
        guard file.series.indices.contains(series) else { return "" }
        return ConditionLabel.defaultLabel(seriesName: file.series[series].name)
    }

    /// Sets the condition label of `series` (nil or blank: back to the default). Saved in the sidecar; not an undo
    /// step.
    public func setConditionLabel(_ label: String?, for series: Int) {
        guard file.series.indices.contains(series) else { return }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let value: String? = trimmed.isEmpty ? nil : trimmed
        guard conditionLabels[series] != value else { return }
        conditionLabels[series] = value
        analysisRevision &+= 1
        scheduleSidecarSave()
    }

    /// The analysed series with their file name and condition, in series order (for the results table and CSV).
    public func analysedSeries() -> [AnalysedSeries] {
        analyses.keys.sorted().compactMap { index in
            analyses[index].map {
                AnalysedSeries(file: file.url.lastPathComponent, condition: conditionLabel(for: index), analysis: $0)
            }
        }
    }

    /// The roles `preset` gives `series` (fixed by the preset, else guessed from the channels).
    public func resolvedRoles(series: Int, preset: AnalysisPreset) -> ChannelRoles {
        guard file.series.indices.contains(series) else { return preset.roles }
        return preset.resolvedRoles(for: file.series[series].channels)
    }

    // MARK: Running

    /// Analyses `series` (default: the one on screen) on slice `z` (0-based; default: the slice shown, or the
    /// middle slice for a series not shown) with `preset` (and `parameters` / `roles` instead of the preset's).
    /// `cells: .existing` counts again in the current cells. The run is off the main actor and cancellable; a newer
    /// call for the same series cancels this one (it throws `CancellationError`). A threshold change made with
    /// `reclassify` while it runs is applied to its result. Refused while the series is shown as a max projection.
    /// Replacing an existing analysis is always an undo step, and the series' earlier steps stay: named
    /// `undoAction` (batch analysis); with `undoable` (live preview) "Change Spot Detection", runs in a row merging
    /// into one; otherwise "Analyze Puncta" (an explicit Analyze, from the UI or MCP; owner ruling M13). A run of
    /// `.existing` cells whose cells changed while it ran (an undo) is dropped: it throws `CancellationError`.
    @discardableResult
    public func analyze(series: Int? = nil, z: Int? = nil, preset: AnalysisPreset, parameters: PunctaParameters? = nil,
                        roles: ChannelRoles? = nil, cells: AnalysisCellSource = .nuclei, stackFocus: Bool = true,
                        undoAction: UndoAction? = nil, undoable: Bool = false,
                        progress: @escaping @Sendable (AnalysisProgress) -> Void = { _ in }) async throws -> SeriesAnalysis {
        // A closed document starts no run (its planes would stay mapped for nothing).
        guard !isClosed else { throw CancellationError() }
        let index = series ?? selectedSeries
        guard file.series.indices.contains(index) else {
            throw AnalysisError.seriesOutOfRange(series: index, count: file.series.count)
        }
        let info = file.series[index]
        guard file.unreadable[info.id] == nil else { throw AnalysisError.unreadableSeries(series: index) }
        if index == selectedSeries, projection == .max, info.depth > 1 { throw AnalysisError.maxProjection }
        let slice = z ?? (index == selectedSeries ? self.z : SlicePolicy.middleSlice(depth: info.depth))
        guard slice >= 0, slice < info.depth else { throw AnalysisError.sliceOutOfRange(z: slice, depth: info.depth) }
        let source: AnalysisCells
        var chosen = parameters
        switch cells {
        case .nuclei:
            source = .nuclei
        case .existing:
            guard let base = analyses[index], !base.cells.isEmpty else { throw AnalysisError.noCells }
            source = .existing(base)
            // Counting again keeps the analysis' own parameters (a tuned threshold) unless others are given.
            if chosen == nil { chosen = base.parameters }
        }
        let job = AnalysisJob(file: file, series: index, z: slice, preset: preset, parameters: chosen,
                              roles: roles ?? resolvedRoles(series: index, preset: preset), cells: source,
                              stackFocus: stackFocus)
        nextAnalysisToken &+= 1
        let token = nextAnalysisToken
        analysisCallTokens[index] = token
        pendingClassification[index] = nil
        analysesRunning.insert(index)
        func isLatest() -> Bool { analysisCallTokens[index] == token }
        let service = analysisService, key = analysisKey(index)
        let run = Task { try await service.analyze(job, key: key, progress: progress) }
        analysisRunTasks[index] = run
        var result: SeriesAnalysis
        do {
            result = try await withTaskCancellationHandler {
                try await run.value
            } onCancel: {
                run.cancel()
            }
        } catch {
            if isLatest() {
                analysisCallTokens[index] = nil
                analysisRunTasks[index] = nil
                analysesRunning.remove(index)
                pendingClassification[index] = nil
            }
            throw error
        }
        guard isLatest(), !isClosed else { throw CancellationError() }
        analysisCallTokens[index] = nil
        analysisRunTasks[index] = nil
        analysesRunning.remove(index)
        // Counting again in cells that an undo replaced while the run went on would redo the change in effect.
        if case .existing(let base) = source, analyses[index]?.cells != base.cells {
            pendingClassification[index] = nil
            throw CancellationError()
        }
        if let pending = pendingClassification.removeValue(forKey: index) {
            var p = result.parameters
            p.rThresh = pending.rThresh
            p.redMinimumSD = pending.redMinimumSD
            result = try result.reclassified(with: p)
        }
        if let previous = analyses[index] {
            // Analysis steps never join a display-settings batch (a channel slider dragged while a run finishes).
            if let undoAction {
                // Batch analysis: the replaced analysis (hand edits included) comes back with Undo.
                undoStack.record(.analysis(series: index, state: previous), action: undoAction, joinsBatch: false)
            } else if undoable {
                // Live preview: spots counted again; runs in a row merge into one step, and the edits before it
                // still apply.
                if previous != result {
                    undoStack.record(.analysis(series: index, state: previous), action: .changeSpotDetection,
                                     coalescing: "detect-\(index)", joinsBatch: false)
                }
            } else {
                // An explicit Analyze (owner ruling M13): the replaced analysis, hand edits included, comes back
                // with Undo, and its earlier steps stay.
                undoStack.record(.analysis(series: index, state: previous), action: .analyzePuncta, joinsBatch: false)
            }
        } else {
            // A first analysis: steps left from an analysis that no longer exists don't apply.
            undoStack.removeAll { if case .analysis(let s, _) = $0 { return s == index }; return false }
        }
        publishUndoState()
        setAnalysis(result, series: index)
        scheduleSidecarSave()
        return result
    }

    /// Stops the run of `series` now (its `analyze` call throws `CancellationError`). Only that run is cancelled:
    /// an `analyze` started right after it is unaffected.
    public func cancelAnalysis(series: Int? = nil) {
        let index = series ?? selectedSeries
        analysisRunTasks.removeValue(forKey: index)?.cancel()
        analysisCallTokens[index] = nil
        analysesRunning.remove(index)
        pendingClassification[index] = nil
    }

    /// Stops every run of this document (it is closing).
    func cancelAnalyses() {
        for task in analysisRunTasks.values { task.cancel() }
        analysisRunTasks = [:]
        analysisCallTokens = [:]
        analysesRunning = []
        pendingClassification = [:]
    }

    // MARK: Threshold

    /// Classifies the spots of `series` again with `parameters`' red/green threshold and dim-spot cutoff (instant,
    /// equal to a full run). One undo step "Change Threshold"; changes in a row (a dragged threshold) merge into
    /// one. While a run is in flight its result gets these values too. Returns the new analysis, or nil when only
    /// a running analysis will get them. Throws `AnalysisError.needsRedetection` when spot size or spot sensitivity
    /// differ (call `analyze` instead), `.noAnalysis` without an analysis or run.
    @discardableResult
    public func reclassify(series: Int? = nil, parameters: PunctaParameters) throws -> SeriesAnalysis? {
        let index = series ?? selectedSeries
        let validated: PunctaParameters
        do {
            validated = try parameters.validated()
        } catch let error as PunctaError {
            throw AnalysisError(error)
        }
        if analysesRunning.contains(index) { pendingClassification[index] = validated }
        guard let current = analyses[index] else {
            if analysesRunning.contains(index) { return nil }
            throw AnalysisError.noAnalysis(series: index)
        }
        let updated = try current.reclassified(with: validated)
        guard updated != current else { return current }
        undoStack.record(.analysis(series: index, state: current), action: .changeThreshold,
                         coalescing: "threshold-\(index)", joinsBatch: false)
        publishUndoState()
        setAnalysis(updated, series: index)
        scheduleSidecarSave()
        return updated
    }

    // MARK: Cell edits

    /// Applies a cell edit to `series` and recounts the cells it changed. Edits apply one after another. Adding a
    /// cell to a series without an analysis starts one with no cells (cells marked by hand) on the slice shown,
    /// with `preset` (default: the built-in one). One named undo step ("Delete Cell", …); an edit that changes
    /// nothing is not a step. A running analysis of the series is cancelled (the cells it would replace changed).
    @discardableResult
    public func editCells(_ op: CellEditOp, series: Int? = nil,
                          preset: AnalysisPreset? = nil) async throws -> SeriesAnalysis {
        let index = series ?? selectedSeries
        let previous = analysisEditTail[index]
        let edit = Task<SeriesAnalysis, Error> { @MainActor [weak self] in
            _ = await previous?.result
            guard let self else { throw CancellationError() }
            return try await self.performEdit(op, series: index, preset: preset)
        }
        analysisEditTail[index] = Task { _ = await edit.result }
        return try await withTaskCancellationHandler {
            try await edit.value
        } onCancel: {
            edit.cancel()
        }
    }

    private func performEdit(_ op: CellEditOp, series index: Int, preset: AnalysisPreset?) async throws -> SeriesAnalysis {
        guard file.series.indices.contains(index) else {
            throw AnalysisError.seriesOutOfRange(series: index, count: file.series.count)
        }
        if isAnalysisStale(index) { throw AnalysisError.staleAnalysis(series: index) }
        if analysesRunning.contains(index) { cancelAnalysis(series: index) }
        let stored = analyses[index]
        let base: SeriesAnalysis
        if let stored {
            base = stored
        } else {
            switch op {
            case .addByClick, .addOutline:
                let info = file.series[index]
                if index == selectedSeries, projection == .max, info.depth > 1 { throw AnalysisError.maxProjection }
                let chosen = preset ?? AnalysisPresetStore.shared.defaultPreset
                let slice = index == selectedSeries ? z : SlicePolicy.middleSlice(depth: info.depth)
                let job = AnalysisJob(file: file, series: index, z: slice, preset: chosen,
                                      roles: resolvedRoles(series: index, preset: chosen))
                base = try await analysisService.emptyAnalysis(job)
            default:
                throw AnalysisError.noAnalysis(series: index)
            }
        }
        let result = try await analysisService.applyEdit(op, to: base, in: AnalysisFile(file))
        // Latest wins: a run, an undo or another change while this edit ran replaced what it was based on.
        guard analyses[index] == stored, !isClosed else { throw CancellationError() }
        if stored != nil, result == base { return base }
        undoStack.record(.analysis(series: index, state: stored), action: op.undoAction, joinsBatch: false)
        publishUndoState()
        setAnalysis(result, series: index)
        scheduleSidecarSave()
        return result
    }

    // MARK: Removing

    /// Forgets the analysis of `series` (not an undo step; its analysis undo steps are dropped).
    public func removeAnalysis(series: Int) {
        guard analyses[series] != nil else { return }
        undoStack.removeAll { if case .analysis(let s, _) = $0 { return s == series }; return false }
        publishUndoState()
        setAnalysis(nil, series: series)
        scheduleSidecarSave()
    }

    /// The one place analyses change (bumps `analysisRevision`).
    func setAnalysis(_ analysis: SeriesAnalysis?, series: Int) {
        analyses[series] = analysis
        analysisRevision &+= 1
        analysisGenerations[series] = analysisRevision
    }
}
