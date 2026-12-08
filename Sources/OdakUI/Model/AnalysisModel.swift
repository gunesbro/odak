import Foundation
import Combine
import CoreGraphics
import LIFKit
import LIFAnalysis
import OdakCore

/// The Analyze tab's four parameters, with plain-language labels in the UI; the auto-QC counter's names appear only
/// in the ⓘ help.
public enum AnalysisParameterField: String, CaseIterable, Sendable {
    case spotSize, sensitivity, dimCutoff, ratio

    /// The auto-QC counter's name.
    public var technicalName: String {
        switch self {
        case .spotSize: return "spotSize"
        case .sensitivity: return "peakNstd"
        case .dimCutoff: return "redMinimumSD"
        case .ratio: return "rThresh"
        }
    }

    public func value(in p: PunctaParameters) -> Double {
        switch self {
        case .spotSize: return p.spotSizeMicrons
        case .sensitivity: return p.peakNstd
        case .dimCutoff: return p.redMinimumSD
        case .ratio: return p.rThresh
        }
    }

    public func set(_ v: Double, in p: inout PunctaParameters) {
        switch self {
        case .spotSize: p.spotSizeMicrons = v
        case .sensitivity: p.peakNstd = v
        case .dimCutoff: p.redMinimumSD = v
        case .ratio: p.rThresh = v
        }
    }

    /// The field's text for `v`: two decimals for spot size and ratio, one for the SD values, more when the value
    /// has them (never rounded away). Always with a decimal point; `parse` also takes a comma.
    public func text(_ v: Double) -> String {
        let minimum = self == .spotSize || self == .ratio ? 2 : 1
        for digits in minimum...6 {
            let s = String(format: "%.\(digits)f", v)
            if Double(s) == v { return s }
        }
        return String(format: "%.6f", v)
    }

    /// A typed number ("0.1", "0,1", " 2 "), or nil.
    public static func parse(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !trimmed.isEmpty, let v = Double(trimmed), v.isFinite else { return nil }
        return v
    }
}

/// Why Analyze is disabled (the tab words each case).
public enum AnalyzeBlocker: Equatable, Sendable {
    case noDocument, multiSelect, unreadable, maxProjection
    /// The channel roles don't work (missing, duplicate, out of range; no nuclear channel for automatic cells).
    case roles(AnalysisError)
    case parameter(AnalysisParameterField)
    /// "Click or draw" without any cell marked yet.
    case noCells
}

/// Where the overlay of the series on screen stands (AnalysisOverlay board).
public enum OverlayPlacement: Equatable, Sendable {
    /// No analysis of this series (or one that no longer fits the file).
    case none
    /// The analysed slice is on screen.
    case shown
    /// Another slice is on screen; the analysis is on slice `z` (0-based).
    case otherSlice(Int)
    /// The max projection is on screen (analyses are of single slices).
    case maxProjection
}

/// The overlay's visibility (`A`, the toolbar toggle, the legend's class toggles) and its prepared data. Observed by
/// the overlay and the toolbar only, so runs and parameter edits never redraw the canvas overlay.
@MainActor
public final class AnalysisOverlayState: ObservableObject {
    @Published public var visible = true
    @Published public var showYellow = true
    @Published public var showRed = true
    @Published public var showBlack = true
    @Published public var showCells = true
    @Published var data: AnalysisOverlayData?
    @Published public internal(set) var placement: OverlayPlacement = .none
    /// The series on screen.
    @Published public internal(set) var series: Int?

    public init() {}

    /// Whether markers and outlines are drawn now.
    public var isShown: Bool {
        guard visible, placement == .shown, let data, data.series == series else { return false }
        return true
    }

    /// The overlay is ready for the series on screen (toolbar toggle and `A` are enabled).
    public var isAvailable: Bool { placement != .none }
}

/// The cell under the pointer (only changes when another cell is entered), observed by the overlay for the hovered
/// outline; `pointer` (observed by the tooltip alone) follows every move.
@MainActor
public final class AnalysisHover: ObservableObject {
    @Published public private(set) var cell: Int?
    public let pointer = AnalysisHoverPoint()

    public init() {}

    func set(cell: Int?, point: CGPoint?, tile: Int?) {
        if self.cell != cell { self.cell = cell }
        let p = cell == nil ? nil : point
        if pointer.point != p || pointer.tile != tile {
            pointer.point = p
            pointer.tile = tile
        }
    }
}

@MainActor
public final class AnalysisHoverPoint: ObservableObject {
    /// Image point under the pointer while it is over a cell.
    @Published public internal(set) var point: CGPoint?
    /// The split view's tile under the pointer (nil: the composite).
    public internal(set) var tile: Int?
}

/// Cells per analysed series, for the sidebar's "analysed" badges (changes only when an analysis does).
@MainActor
public final class AnalysisBadges: ObservableObject {
    @Published public internal(set) var cells: [Int: Int] = [:]
    public init() {}
}

/// The Analyze tab's state for one window (AnalyzeTab and AnalysisStates boards): the preset and the typed
/// parameters, channel roles (guessed per series, editable), how cells are found, live preview, the run's progress
/// and errors, and the on-image overlay's state. The analysis itself is the document's (`OpenDocument.analyze`):
/// it runs off the main actor, latest wins per series, and the results are saved in the sidecar.
@MainActor
public final class AnalysisModel: ObservableObject {
    public enum LiveAction: Equatable, Sendable { case reclassify, redetect }

    @Published public private(set) var presetName = AnalysisPreset.defaultName
    @Published public private(set) var presets: [AnalysisPreset] = []
    @Published public private(set) var fields: [AnalysisParameterField: String] = [:]
    /// Roles the user chose, per series (otherwise the preset's or the guess).
    @Published public private(set) var roleOverrides: [Int: ChannelRoles] = [:]
    @Published public private(set) var cellModeOverrides: [Int: AnalysisCellSource] = [:]
    @Published public var livePreview = true {
        didSet { if livePreview, !oldValue { fieldsChanged() } }
    }
    /// The running run's progress (0…1) and stage; nil when idle or run by someone else (MCP).
    @Published public private(set) var runFraction: Double?
    @Published public private(set) var runStage: AnalysisProgress.Stage?
    /// The slice the current run analyses (0-based).
    @Published public private(set) var runningSlice: Int?
    @Published public private(set) var runError: AnalysisError?
    /// Any other failure of the last run (a read error), as text.
    @Published public private(set) var runFailure: String?
    /// Warnings the user put aside ("Analyze Anyway"), by series and analysis date.
    @Published public private(set) var dismissedWarnings: Set<String> = []

    public let overlay = AnalysisOverlayState()
    public let hover = AnalysisHover()
    public let badges = AnalysisBadges()

    /// Where presets are read and saved (tests use their own).
    public var presetStore: AnalysisPresetStore = .shared
    /// The pause after the last edit before live preview counts again.
    public var liveDelay: Duration = .milliseconds(300)
    /// What the last live-preview update did (tests).
    public private(set) var lastLiveAction: LiveAction?

    public private(set) weak var document: OpenDocument?
    weak var window: WindowModel?
    private var subscriptions: Set<AnyCancellable> = []
    private var liveTask: Task<Void, Never>?
    private var runToken = 0
    /// Parameters of the run this model started that is still running.
    private var inFlight: PunctaParameters?
    private var buildJob: Task<AnalysisOverlayData?, Never>?
    private var buildToken = 0
    /// The analysis the overlay was (or is being) built from, and the document revision then.
    private var builtAnalysis: SeriesAnalysis?
    private var builtRevision: UInt64?
    private var builtSeries: Int?
    private var offeredRatioHelper: Set<String> = []

    public init() {}

    // MARK: Document

    func attach(_ doc: OpenDocument, window: WindowModel) {
        detach()
        document = doc
        self.window = window
        reloadPresets()
        if let current = doc.currentAnalysis {
            if presets.contains(where: { $0.name == current.presetName }) { presetName = current.presetName }
            load(current.parameters)
        } else {
            load(preset.puncta)
        }
        doc.$analyses.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        doc.$selectedSeries.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        doc.$z.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        doc.$projection.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        sync()
    }

    /// The publishers fire before the value is stored: read the document on the next main-actor turn.
    nonisolated private func scheduleSync() {
        Task { @MainActor [weak self] in self?.sync() }
    }

    func detach() {
        subscriptions.removeAll()
        liveTask?.cancel()
        buildJob?.cancel()
        buildToken &+= 1
        runToken &+= 1
        finishRun()
        builtAnalysis = nil
        builtRevision = nil
        builtSeries = nil
        overlay.data = nil
        overlay.placement = .none
        overlay.series = nil
        hover.set(cell: nil, point: nil, tile: nil)
        badges.cells = [:]
        runError = nil
        runFailure = nil
        roleOverrides = [:]
        cellModeOverrides = [:]
        document = nil
        window = nil
    }

    /// Brings badges, overlay data and placement in line with the document.
    func sync() {
        guard let doc = document else { return }
        let cells = doc.analyses.mapValues(\.cells.count)
        if badges.cells != cells { badges.cells = cells }
        let series = doc.selectedSeries
        if overlay.series != series { overlay.series = series }
        if let analysis = doc.analyses[series], !doc.isAnalysisStale(series) {
            let revision = doc.analysisRevision
            if builtRevision != revision || builtSeries != series {
                builtRevision = revision
                builtSeries = series
                if builtAnalysis != analysis { rebuild(analysis, revision: revision) }
            }
        } else if builtAnalysis != nil || overlay.data != nil {
            buildJob?.cancel()
            buildToken &+= 1
            builtAnalysis = nil
            builtRevision = nil
            builtSeries = nil
            overlay.data = nil
        }
        let placement = Self.placement(doc)
        if overlay.placement != placement {
            overlay.placement = placement
            hover.set(cell: nil, point: nil, tile: nil)
        }
    }

    static func placement(_ doc: OpenDocument) -> OverlayPlacement {
        let series = doc.selectedSeries
        guard let analysis = doc.analyses[series], !doc.isAnalysisStale(series) else { return .none }
        if doc.projection == .max, doc.seriesInfo.depth > 1 { return .maxProjection }
        return doc.z == analysis.z ? .shown : .otherSlice(analysis.z)
    }

    /// Prepares the overlay paths off the main actor; the newest analysis wins.
    private func rebuild(_ analysis: SeriesAnalysis, revision: UInt64) {
        buildJob?.cancel()
        buildToken &+= 1
        let token = buildToken
        builtAnalysis = analysis
        let job = Task.detached(priority: .userInitiated) { () -> AnalysisOverlayData? in
            AnalysisOverlayData.build(analysis, revision: revision, isCancelled: { Task.isCancelled })
        }
        buildJob = job
        Task { @MainActor [weak self] in
            let data = await job.value
            guard let self, self.buildToken == token, let data else { return }
            self.overlay.data = data
            self.hover.set(cell: nil, point: nil, tile: nil)
        }
    }

    /// The split tile under the pointer (set by the canvas just before each pointer move).
    var pointerTile: Int?

    /// The pointer moved over image point `q` (nil: it left the image) in split tile `tile`.
    func pointerMoved(_ q: CGPoint?, tile: Int? = nil) {
        guard let q, overlay.isShown, let data = overlay.data else {
            if hover.cell != nil || hover.pointer.point != nil { hover.set(cell: nil, point: nil, tile: nil) }
            return
        }
        hover.set(cell: data.cellIndex(at: q), point: q, tile: tile)
    }

    // MARK: Presets

    public var preset: AnalysisPreset {
        presets.first { $0.name == presetName } ?? presetStore.defaultPreset
    }

    public func reloadPresets() {
        presets = presetStore.presets
        if !presets.contains(where: { $0.name == presetName }) { presetName = presetStore.defaultPreset.name }
    }

    /// The preset store's warning (an unreadable presets file was moved aside), or nil.
    public var presetWarning: String? { presetStore.warning }

    /// Chooses a preset: its parameters fill the fields and its roles replace the ones chosen by hand.
    public func selectPreset(_ name: String) {
        guard let chosen = presets.first(where: { $0.name == name }) else { return }
        presetName = chosen.name
        roleOverrides = [:]
        load(chosen.puncta)
        fieldsChanged()
    }

    /// True when the fields or the hand-chosen roles differ from the preset.
    public var presetIsEdited: Bool {
        guard let draft = draftParameters else { return true }
        if draft != preset.puncta { return true }
        guard let doc = document, let override = roleOverrides[doc.selectedSeries] else { return false }
        return override != preset.resolvedRoles(for: doc.seriesInfo.channels)
    }

    /// Saves the fields (and roles chosen by hand) into the current preset. A changed red/green threshold needs
    /// confirming again with the ratio helper.
    public func savePreset() {
        guard let draft = draftParameters else { return }
        var updated = preset
        if draft.rThresh != updated.puncta.rThresh { updated.rThreshConfirmed = false }
        updated.puncta = draft
        if let doc = document, let override = roleOverrides[doc.selectedSeries] { updated.roles = override }
        presetStore.save(updated)
        reloadPresets()
        presetName = updated.name
        if let doc = document { roleOverrides[doc.selectedSeries] = nil }
    }

    /// Why `name` can't be used for a new preset (empty, taken), or nil.
    public func duplicateProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a name for the preset." }
        if presets.contains(where: { $0.name == trimmed }) { return "A preset with this name already exists." }
        return nil
    }

    /// Saves the fields as a new preset named `name` and chooses it. Its red/green threshold starts unconfirmed
    /// (a copy is usually for other acquisition settings).
    @discardableResult
    public func duplicatePreset(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard duplicateProblem(trimmed) == nil, let draft = draftParameters else { return false }
        var roles = preset.roles
        if let doc = document, let override = roleOverrides[doc.selectedSeries] { roles = override }
        presetStore.save(AnalysisPreset(name: trimmed, roles: roles, puncta: draft, segmentation: preset.segmentation,
                                        rThreshConfirmed: false))
        reloadPresets()
        presetName = trimmed
        if let doc = document { roleOverrides[doc.selectedSeries] = nil }
        return true
    }

    // MARK: Parameters

    private func load(_ p: PunctaParameters) {
        var out: [AnalysisParameterField: String] = [:]
        for field in AnalysisParameterField.allCases { out[field] = field.text(field.value(in: p)) }
        fields = out
    }

    public func text(_ field: AnalysisParameterField) -> String { fields[field] ?? "" }

    public func setText(_ text: String, for field: AnalysisParameterField) {
        guard fields[field] != text else { return }
        fields[field] = text
        fieldsChanged()
    }

    /// Sets a parameter's value (the ratio helper, tests).
    public func setValue(_ value: Double, for field: AnalysisParameterField) {
        setText(field.text(value), for: field)
    }

    /// The typed parameters if every field holds a usable number, else nil.
    public var draftParameters: PunctaParameters? {
        var p = PunctaParameters()
        for field in AnalysisParameterField.allCases {
            guard let v = AnalysisParameterField.parse(text(field)) else { return nil }
            field.set(v, in: &p)
        }
        return try? p.validated()
    }

    /// The first field whose value is not a number or out of range, or nil.
    public var parameterProblem: AnalysisParameterField? {
        var p = preset.puncta
        for field in AnalysisParameterField.allCases {
            guard let v = AnalysisParameterField.parse(text(field)) else { return field }
            field.set(v, in: &p)
        }
        do {
            _ = try p.validated()
            return nil
        } catch PunctaError.invalidParameter(let name, _) {
            return AnalysisParameterField.allCases.first { name.hasPrefix($0.technicalName) } ?? .spotSize
        } catch {
            return .spotSize
        }
    }

    public func isInvalid(_ field: AnalysisParameterField) -> Bool {
        guard let v = AnalysisParameterField.parse(text(field)) else { return true }
        var p = PunctaParameters()
        field.set(v, in: &p)
        return (try? p.validated()) == nil
    }

    // MARK: Roles and cells

    /// The roles for `series`: chosen by hand, else the preset's, else guessed from names and colours.
    public func roles(for series: Int) -> ChannelRoles {
        if let override = roleOverrides[series] { return override }
        guard let doc = document else { return preset.roles }
        return doc.resolvedRoles(series: series, preset: preset)
    }

    /// True when no role was chosen by hand or fixed by the preset (the tab says "Guessed from names and colours").
    public func rolesAreGuessed(_ series: Int) -> Bool { roleOverrides[series] == nil && preset.roles.isEmpty }

    public func setRole(_ role: ChannelRoles.Role, channel: Int?, series: Int) {
        var roles = roles(for: series)
        guard roles[role] != channel else { return }
        roles[role] = channel
        roleOverrides[series] = roles
        if role == .nuclei { cellModeOverrides[series] = channel == nil ? .existing : nil }
    }

    /// How cells are found for `series`: chosen by hand, else from nuclei when there is a nuclear channel.
    public func cellMode(for series: Int) -> AnalysisCellSource {
        if let chosen = cellModeOverrides[series] { return chosen }
        return roles(for: series).nuclei == nil ? .existing : .nuclei
    }

    public func setCellMode(_ mode: AnalysisCellSource, series: Int) {
        cellModeOverrides[series] = mode
    }

    // MARK: State

    /// Why Analyze can't run now, or nil.
    public var blocker: AnalyzeBlocker? {
        guard let doc = document else { return .noDocument }
        if window?.isMultiSelect == true { return .multiSelect }
        let series = doc.selectedSeries
        let info = doc.seriesInfo
        if doc.file.unreadable[info.id] != nil { return .unreadable }
        if doc.projection == .max, info.depth > 1 { return .maxProjection }
        let mode = cellMode(for: series)
        if let problem = roles(for: series).problem(channelCount: info.channels.count, needsNuclei: mode == .nuclei) {
            return .roles(problem)
        }
        if let field = parameterProblem { return .parameter(field) }
        if mode == .existing, doc.analyses[series]?.cells.isEmpty ?? true { return .noCells }
        return nil
    }

    /// A run of the series on screen is in flight (this tab's, an agent's or live preview's).
    public var isRunning: Bool {
        guard let doc = document else { return false }
        return doc.analysesRunning.contains(doc.selectedSeries) || runFraction != nil
    }

    /// True when the last run of the series no longer matches what Analyze would do now (other parameters or roles,
    /// or a slice the file no longer has).
    public func isStale(_ series: Int) -> Bool {
        guard let doc = document, let analysis = doc.analyses[series] else { return false }
        if doc.isAnalysisStale(series) { return true }
        if let draft = draftParameters, draft != analysis.parameters { return true }
        return roles(for: series) != analysis.roles
    }

    /// The warnings of the analysis of `series` not put aside.
    public func warnings(for series: Int) -> [AnalysisWarning] {
        guard let analysis = document?.analyses[series] else { return [] }
        let key = Self.warningKey(analysis)
        return analysis.warnings.filter { !dismissedWarnings.contains(key + Self.warningTag($0)) }
    }

    public func dismissWarning(_ warning: AnalysisWarning, series: Int) {
        guard let analysis = document?.analyses[series] else { return }
        dismissedWarnings.insert(Self.warningKey(analysis) + Self.warningTag(warning))
    }

    private static func warningKey(_ a: SeriesAnalysis) -> String {
        "\(a.series)-\(a.z)-\(a.date.timeIntervalSince1970)-"
    }

    private static func warningTag(_ w: AnalysisWarning) -> String {
        switch w {
        case .noCells: return "cells"
        case .noPuncta: return "puncta"
        case .saturated(let c, _): return "sat\(c)"
        case .outOfFocus: return "focus"
        }
    }

    // MARK: Running

    /// Analyze (⌥⌘A): counts the slice on screen with the fields, roles and cell mode. Returns false when blocked.
    /// The first run with a preset whose red/green threshold is not confirmed yet offers the ratio helper.
    @discardableResult
    public func analyze() -> Bool {
        guard let doc = document, blocker == nil, let parameters = draftParameters else { return false }
        let series = doc.selectedSeries
        start(series: series, z: doc.z, parameters: parameters, roles: roles(for: series),
              cells: cellMode(for: series), explicit: true)
        return true
    }

    /// Stops this series' run now.
    public func cancel() {
        guard let doc = document else { return }
        runToken &+= 1
        doc.cancelAnalysis(series: doc.selectedSeries)
        finishRun()
    }

    private func start(series: Int, z: Int, parameters: PunctaParameters, roles: ChannelRoles,
                       cells: AnalysisCellSource, explicit: Bool) {
        guard let doc = document else { return }
        runToken &+= 1
        let token = runToken
        runError = nil
        runFailure = nil
        runFraction = 0
        runStage = .readingPlanes
        runningSlice = z
        inFlight = parameters
        let preset = self.preset
        // Progress comes from a worker thread: hop to the main actor, keep only this run's.
        let reportProgress: @Sendable (AnalysisProgress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.report(progress, token: token) }
        }
        Task { @MainActor [weak self] in
            // Cancelled (or superseded) before it started.
            guard let current = self, current.runToken == token else { return }
            do {
                _ = try await doc.analyze(series: series, z: z, preset: preset, parameters: parameters, roles: roles,
                                          cells: cells, progress: reportProgress)
                guard let self, self.runToken == token else { return }
                self.finishRun()
                if explicit { self.offerRatioHelper(preset) }
            } catch {
                guard let self, self.runToken == token else { return }
                self.finishRun()
                if error is CancellationError { return }
                if let analysisError = error as? AnalysisError {
                    self.runError = analysisError
                } else {
                    self.runFailure = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                }
            }
        }
    }

    private func report(_ progress: AnalysisProgress, token: Int) {
        guard token == runToken, runFraction != nil else { return }
        runFraction = progress.fraction
        runStage = progress.stage
    }

    private func finishRun() {
        runFraction = nil
        runStage = nil
        runningSlice = nil
        inFlight = nil
    }

    /// Owner decision 2: the first analysis with a preset whose threshold is unconfirmed opens the ratio helper
    /// (once per preset and window; nothing is blocked).
    private func offerRatioHelper(_ preset: AnalysisPreset) {
        guard !preset.rThreshConfirmed, !offeredRatioHelper.contains(preset.name) else { return }
        offeredRatioHelper.insert(preset.name)
        window?.showRatioHelper()
    }

    // MARK: Live preview

    /// A field changed: with live preview on and an analysis of the series on screen, count again after
    /// `liveDelay` without further edits (latest wins).
    func fieldsChanged() {
        liveTask?.cancel()
        liveTask = nil
        guard livePreview, let doc = document, doc.analyses[doc.selectedSeries] != nil else { return }
        let delay = liveDelay
        liveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.applyLive()
        }
    }

    /// Only the red/green threshold or the dim-spot cutoff changed: re-classify (instant). Spot size or sensitivity
    /// changed: detect again on the analysed slice, in the analysis' cells.
    func applyLive() {
        guard let doc = document, let draft = draftParameters else { return }
        let series = doc.selectedSeries
        guard let current = doc.analyses[series], !doc.isAnalysisStale(series),
              !(doc.projection == .max && doc.seriesInfo.depth > 1) else { return }
        let base = inFlight ?? current.parameters
        guard draft != base else { return }
        if draft.spotSizeMicrons == base.spotSizeMicrons, draft.peakNstd == base.peakNstd {
            lastLiveAction = .reclassify
            if inFlight != nil { inFlight = draft }
            do {
                try doc.reclassify(series: series, parameters: draft)
                runError = nil
            } catch AnalysisError.needsRedetection where doc.analysesRunning.contains(series) {
                // The running run takes the new threshold when it finishes.
            } catch let error as AnalysisError {
                runError = error
            } catch {
                runFailure = String(describing: error)
            }
        } else {
            lastLiveAction = .redetect
            start(series: series, z: current.z, parameters: draft, roles: current.roles,
                  cells: current.cells.isEmpty ? .nuclei : .existing, explicit: false)
        }
    }
}
