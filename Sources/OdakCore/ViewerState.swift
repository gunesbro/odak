import Foundation
import Combine
import CoreGraphics
import LIFKit
import LIFRender
import LIFMCP
import LIFAnalysis

public enum ProjectionMode: String, Codable, Sendable, CaseIterable {
    case none, max
}

/// How the canvas shows the channels: one composite, or one tile per visible channel plus the merge (split view).
/// Per-document UI state: not saved in the sidecar and not undoable (like zoom).
public enum ViewMode: String, Codable, Sendable, CaseIterable {
    case composite, split
}

/// Identifies an open document; monotonically increasing per `ViewerState`.
public struct DocumentID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: Int

    public init(raw: Int) {
        self.raw = raw
    }

    public var description: String { String(raw) }
}

/// MCP-facing summary of a document's view state (returned after every state change).
public struct DocumentState: Codable, Equatable, Sendable {
    public var series: Int
    public var seriesName: String
    public var z: Int
    public var depth: Int
    public var frames: Int
    public var projection: ProjectionMode
    public var channels: [ChannelSettings]
    public var zoom: Double
    /// X pixel size in µm.
    public var pixelSizeMicrons: Double
    /// Absolute Z step in µm (some files store it negative); nil for single-plane series.
    public var zStepMicrons: Double?

    public init(series: Int, seriesName: String, z: Int, depth: Int, frames: Int, projection: ProjectionMode,
                channels: [ChannelSettings], zoom: Double, pixelSizeMicrons: Double, zStepMicrons: Double?) {
        self.series = series
        self.seriesName = seriesName
        self.z = z
        self.depth = depth
        self.frames = frames
        self.projection = projection
        self.channels = channels
        self.zoom = zoom
        self.pixelSizeMicrons = pixelSizeMicrons
        self.zStepMicrons = zStepMicrons
    }
}

public enum ViewerError: Error, Equatable {
    /// No document id was given and no document is frontmost.
    case noDocument
    case unknownDocument(DocumentID)
}

/// One undo step's state: the display settings and solo state of one series. Small value data (a few channels).
struct SettingsSnapshot: Equatable {
    let series: Int
    let settings: [ChannelSettings]
    let isolation: ChannelIsolation?
}

/// What one undo step restores: display settings, or the analysis of a series (cell edits, threshold changes;
/// compact value data, no images).
enum UndoSnapshot: Equatable {
    case settings(SettingsSnapshot)
    case analysis(series: Int, state: SeriesAnalysis?)

    var series: Int {
        switch self {
        case .settings(let s): return s.series
        case .analysis(let series, _): return series
        }
    }
}

/// The selection part of a document's state, mutated only through `OpenDocument.mutateView(_:)`.
struct ViewSelection: Equatable {
    var series: Int
    var z: Int
    var t: Int
    var projection: ProjectionMode
}

/// A frozen copy of a document's view for one export.
///
/// `@unchecked Sendable`: wraps a `RenderRequest` (immutable file plus value data).
public struct ExportSnapshot: @unchecked Sendable {
    let request: RenderRequest

    public var series: Int { request.series }
    public var seriesName: String { request.info.name }
    public var depth: Int { request.info.depth }
    public var z: Int { request.z }
    public var projection: ProjectionMode { request.projection }
    public var settings: [ChannelSettings] { request.settings }
    /// Indices of the visible channels, in the order exported files are returned.
    public var visibleChannels: [Int] { request.settings.indices.filter { request.settings[$0].visible } }
}

/// `@unchecked Sendable`: `CGImage` is immutable once created.
struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
}

/// Percentile limits computed off the main actor.
private struct AutoLimit: Sendable {
    let channel: Int
    let min: Int
    let max: Int
}

/// A file opened and parsed off the main actor, with its sidecar.
///
/// `@unchecked Sendable`: `file` is immutable (see `SendableLIFFile`) and `sidecar` is plain value data.
private struct LoadedFile: @unchecked Sendable {
    let file: LIFFile
    let sidecar: Sidecar.Contents?
}

// MARK: - OpenDocument

/// One open .lif file and its view state. State only: file IO, histograms, GPU work and export run
/// off the main actor (`RenderService`, detached tasks), so no method here blocks the UI.
@MainActor
public final class OpenDocument: ObservableObject, Identifiable {
    public nonisolated let id: DocumentID
    /// Set when `ViewerState.close` removes the document.
    public internal(set) var isClosed = false
    public let file: LIFFile

    @Published public private(set) var selectedSeries: Int
    @Published public private(set) var z: Int
    @Published public private(set) var t: Int
    @Published public private(set) var projection: ProjectionMode
    /// Display settings per series index (filled on first selection, or from the sidecar).
    @Published public private(set) var channelSettings: [Int: [ChannelSettings]]
    @Published public var zoom: CGFloat = 1
    @Published public var pan: CGPoint = .zero
    /// Description of the last failed sidecar write (nil after a successful one). Settings stay in memory.
    @Published public private(set) var lastSidecarError: String? = nil
    /// Series whose auto-contrast was applied when the file was opened (persisted in the sidecar as
    /// `autoApplied`, so it is applied once per file, not on every open).
    public private(set) var autoApplied: Set<Int>
    /// Clipping overlay: pixels below min blue, at or above max red (painted by the GPU compositor). Display
    /// only: not saved, not undoable, never exported. Changing it re-renders.
    @Published public var clippingOverlay = false {
        didSet { if oldValue != clippingOverlay { revision &+= 1 } }
    }
    /// Composite or split-channel view (toolbar, View ▸ Split Channels ⌥⌘G, MCP `set_view_mode`). Display only:
    /// not saved, not undoable. Changing it re-renders.
    @Published public var viewMode: ViewMode = .composite {
        didSet { if oldValue != viewMode { revision &+= 1 } }
    }
    /// Split view: single-channel tiles in grey (the merge tile stays in colour).
    @Published public var splitGrayscale = false {
        didSet { if oldValue != splitGrayscale, viewMode == .split { revision &+= 1 } }
    }
    /// Split view: the merge tile after the channel tiles (on by default).
    @Published public var splitShowsMerge = true {
        didSet { if oldValue != splitShowsMerge, viewMode == .split { revision &+= 1 } }
    }
    /// Split view: channel names on the tiles (drawn by the view, so no re-render).
    @Published public var splitShowsLabels = true
    /// Solo / composite-off state per series. An entry is dropped as soon as the visibility no longer shows its
    /// channel alone (a checkbox ticked by hand, `set_channel`), so it never describes something else.
    @Published public private(set) var isolation: [Int: ChannelIsolation] = [:]
    /// The step Edit ▸ Undo would revert (nil: nothing to undo).
    @Published public private(set) var undoAction: UndoAction? = nil
    /// The step Edit ▸ Redo would apply again (nil: nothing to redo).
    @Published public private(set) var redoAction: UndoAction? = nil
    /// Bumped by every view or settings change. A `RenderResult` carries the revision it was rendered at.
    public private(set) var revision: UInt64 = 0
    /// Puncta analyses per series index (from the sidecar or this session). Raw-pixel results: display changes
    /// never touch them. Changed only through the analysis methods (`DocumentAnalysis.swift`).
    @Published public internal(set) var analyses: [Int: SeriesAnalysis] = [:]
    /// Condition labels the user set, per series index (other series use `ConditionLabel.defaultLabel`).
    @Published public internal(set) var conditionLabels: [Int: String] = [:]
    /// Series whose analysis is running.
    @Published public internal(set) var analysesRunning: Set<Int> = []
    /// Bumped by every analysis change (run, edit, threshold, undo/redo of those, condition label). The analysis
    /// overlay and results follow it; it never triggers a re-render.
    public internal(set) var analysisRevision: UInt64 = 0
    /// Per series: the slice it was last shown on in this session (batch analysis' "Current" slice policy).
    var viewedSlices: [Int: Int] = [:]
    /// Unknown top-level keys of the sidecar (written by a newer Odak), written back unchanged.
    var sidecarExtra: [String: JSONValue] = [:]
    /// Sidecar analysis entries this build can't use, written back unchanged.
    var sidecarRawAnalyses: [String: JSONValue] = [:]
    /// Per series: changes whenever its analysis changes (the sidecar writer re-encodes only then).
    var analysisGenerations: [Int: UInt64] = [:]
    /// Per series: the running `analyze` call's task (cancelled synchronously by `cancelAnalysis`).
    var analysisRunTasks: [Int: Task<SeriesAnalysis, Error>] = [:]
    /// Per series: the tail of the queue of cell edits (they apply one after another).
    var analysisEditTail: [Int: Task<Void, Never>] = [:]
    /// Per series: the red/green threshold and dim-spot cutoff asked for while a run was in flight; the run's
    /// result is classified with them before it is shown (latest wins).
    var pendingClassification: [Int: PunctaParameters] = [:]
    /// Per series: the token of the newest `analyze` call (an older call's result is dropped).
    var analysisCallTokens: [Int: UInt64] = [:]
    var nextAnalysisToken: UInt64 = 0
    /// Where this document's analyses run (tests inject their own).
    public var analysisService = AnalysisService.shared
    /// Description of the last genuine `requestRender` failure; nil after a successful render. A request that
    /// is superseded or cancelled is not a failure and leaves this unchanged.
    @Published public private(set) var lastRenderError: String? = nil
    /// The error behind `lastRenderError`, for callers that word it for people (the UI). Set and cleared with it.
    public private(set) var lastRenderFailure: (any Error)? = nil

    let renderService: RenderService
    let sidecarWriter: SidecarWriter
    /// True when the sidecar on disk has a newer schema: it is neither applied nor overwritten.
    private let sidecarLocked: Bool
    /// Series the sidecar had settings for when the document opened.
    private let sidecarSeries: Set<Int>
    /// Undo history of display settings and analysis edits (per document, bounded to 200 steps).
    var undoStack = UndoStack<UndoSnapshot>()
    /// The in-flight `requestRender` task (latest wins).
    private var renderTask: Task<RenderResult, Error>?
    private var lastDeliveredRevision: UInt64?
    /// When false, display settings are kept in memory only: no sidecar is read or written (Settings ▸
    /// General ▸ "Remember display settings next to each .lif"). Fixed when the document opens, from
    /// `ViewerState.sidecarEnabled`.
    public internal(set) var sidecarEnabled = true
    /// Test hook: awaited in the export's writing phase (outside the render actor), before any file is written.
    var exportWriteHook: (@Sendable () async -> Void)?

    init(id: DocumentID, file: LIFFile, sidecar: Sidecar.Contents?, renderService: RenderService,
         sidecarWriter: SidecarWriter = SidecarWriter()) {
        self.id = id
        self.file = file
        self.renderService = renderService
        self.sidecarWriter = sidecarWriter
        self.channelSettings = sidecar?.series.filter { file.series.indices.contains($0.key) } ?? [:]
        self.autoApplied = Set(sidecar?.autoApplied ?? [])
        self.sidecarLocked = sidecar?.unsupportedVersion != nil
        self.sidecarSeries = Set(sidecar?.series.keys.map { $0 } ?? [])
        let loaded = (sidecar?.analyses ?? [:]).filter { file.series.indices.contains($0.key) }
        self.analyses = loaded
        self.analysisGenerations = loaded.mapValues { _ in 0 }
        self.conditionLabels = (sidecar?.conditions ?? [:]).filter { file.series.indices.contains($0.key) }
        self.sidecarExtra = sidecar?.extra ?? [:]
        self.sidecarRawAnalyses = sidecar?.rawAnalyses ?? [:]
        let first = file.series.indices.first { file.unreadable[file.series[$0].id] == nil } ?? 0
        self.selectedSeries = first
        self.z = file.series.isEmpty ? 0 : file.series[first].depth / 2
        self.t = 0
        self.projection = .none
        ensureSettings(for: first)
        if let version = sidecar?.unsupportedVersion {
            self.lastSidecarError = "\(Sidecar.url(for: file.url).lastPathComponent) has unsupported version \(version); "
                + "it is ignored and will not be overwritten"
        }
    }

    /// The selected series.
    public var seriesInfo: LIFSeries { file.series[selectedSeries] }

    /// The split view's tiles for the current settings: the visible channels in order, then the merge tile (when
    /// on and more than one channel is visible). Empty when every channel is hidden.
    public var splitTiles: [SplitTile] {
        let settings = currentSettings
        return SplitGrid.tiles(visible: settings.indices.filter { settings[$0].visible }, merge: splitShowsMerge)
    }

    /// The panel look of "Panel (as shown)" exports: the split view's Grayscale, Merge and Labels. `channelLabels`
    /// and `mergeLabel` are the UI's words (English by default, as agents get them).
    public func panelStyle(channelLabels: [String]? = nil, mergeLabel: String = "Merge") -> PanelStyle {
        PanelStyle(grayscale: splitGrayscale, merge: splitShowsMerge, labels: splitShowsLabels,
                   channelLabels: channelLabels ?? seriesInfo.channels.indices.map { "Ch\($0 + 1)" },
                   mergeLabel: mergeLabel)
    }

    /// Settings of the selected series, one per channel. Setting goes through `mutateSettings`.
    public var currentSettings: [ChannelSettings] {
        get { channelSettings[selectedSeries] ?? Self.defaultSettings(for: seriesInfo) }
        set { mutateSettings { $0 = newValue } }
    }

    // MARK: Choke points

    /// The single entry point for every settings change (undo and sidecar saving hook in here).
    /// Applies `body` to the settings of `series` (default: the selected series), clamps the result to
    /// the channels' bit depths and, when anything changed, records an undo step (named `action`, or after what
    /// changed), drops a solo state the new visibility no longer matches and schedules a debounced sidecar save.
    /// Changes with the same `coalescing` key in a row are one undo step. Raw data is never touched.
    func mutateSettings(series: Int? = nil, action: UndoAction? = nil, coalescing: String? = nil,
                        recordUndo: Bool = true, _ body: (inout [ChannelSettings]) -> Void) {
        let index = series ?? selectedSeries
        guard file.series.indices.contains(index) else { return }
        let info = file.series[index]
        let before = channelSettings[index] ?? Self.defaultSettings(for: info)
        var settings = before
        body(&settings)
        settings = Self.conform(settings, to: info)
        guard settings != before else {
            if channelSettings[index] == nil { channelSettings[index] = settings }
            return
        }
        if recordUndo {
            undoStack.record(.settings(SettingsSnapshot(series: index, settings: before, isolation: isolation[index])),
                             action: action ?? UndoAction.inferred(from: before, to: settings), coalescing: coalescing)
            publishUndoState()
        }
        channelSettings[index] = settings
        if let current = isolation[index], !current.describes(settings.map(\.visible)) { isolation[index] = nil }
        revision &+= 1
        scheduleSidecarSave()
    }

    /// The single entry point for selection, Z, T and projection changes. Callers validate first.
    func mutateView(_ body: (inout ViewSelection) -> Void) {
        let before = ViewSelection(series: selectedSeries, z: z, t: t, projection: projection)
        var view = before
        body(&view)
        guard view != before else { return }
        if view.series != selectedSeries { selectedSeries = view.series }
        if view.z != z { z = view.z }
        if view.t != t { t = view.t }
        if view.projection != projection { projection = view.projection }
        viewedSlices[view.series] = view.z
        ensureSettings(for: view.series)
        revision &+= 1
    }

    // MARK: Selection

    /// Selects a series, resetting Z to `depth / 2`, T to 0 and projection to `.none`.
    /// Throws `LIFError.outOfRange` for a bad index, or the series' error if it is unreadable
    /// (the selection is then unchanged).
    public func selectSeries(_ i: Int) throws {
        guard file.series.indices.contains(i) else {
            throw LIFError.outOfRange("series \(i) not in 0..<\(file.series.count)")
        }
        if let error = file.unreadable[file.series[i].id] { throw error }
        let depth = file.series[i].depth
        mutateView { $0 = ViewSelection(series: i, z: depth / 2, t: 0, projection: .none) }
    }

    /// Throws `LIFError.outOfRange` when `z` is outside `0..<depth`.
    public func setZ(_ z: Int) throws {
        let depth = seriesInfo.depth
        guard z >= 0, z < depth else { throw LIFError.outOfRange("z \(z) not in 0..<\(depth)") }
        mutateView { $0.z = z }
    }

    /// Throws `LIFError.outOfRange` when `t` is outside `0..<frames`.
    public func setT(_ t: Int) throws {
        let frames = seriesInfo.frames
        guard t >= 0, t < frames else { throw LIFError.outOfRange("t \(t) not in 0..<\(frames)") }
        mutateView { $0.t = t }
    }

    public func setProjection(_ mode: ProjectionMode) {
        mutateView { $0.projection = mode }
    }

    // MARK: Channel settings

    /// Changes the given fields of channel `c` of the selected series; nil leaves a field unchanged.
    /// Setting `lut` without `customColor` clears any custom colour. Values are clamped:
    /// `0 ≤ min < max ≤ 2^bits − 1` (min yields when they collide) and gamma to `0.1…5`.
    /// `action` names the undo step (default: after what changed); edits with the same `coalescing` key in a
    /// row undo as one step (a colour panel being dragged).
    public func setChannel(_ c: Int, visible: Bool? = nil, lut: LUTPreset? = nil, customColor: SIMD3<Float>? = nil,
                           min: Int? = nil, max: Int? = nil, gamma: Float? = nil, action: UndoAction? = nil,
                           coalescing: String? = nil) throws {
        let count = seriesInfo.channels.count
        guard c >= 0, c < count else { throw LIFError.outOfRange("channel \(c) not in 0..<\(count)") }
        mutateSettings(action: action, coalescing: coalescing) { s in
            if let visible { s[c].visible = visible }
            if let lut {
                s[c].lut = lut
                if customColor == nil { s[c].customColor = nil }
            }
            if let customColor { s[c].customColor = customColor }
            if let min { s[c].min = min }
            if let max { s[c].max = max }
            if let gamma { s[c].gamma = gamma }
        }
    }

    /// Percentile stretch of one channel (nil: every channel) of what is shown: the current Z plane, or the max
    /// projection's histogram (`Histograms.maxProjection`, as the channel cards and `get_histogram` show) in
    /// max-projection mode. Histograms are computed off the main actor; the result is applied to the series that was selected when the call started.
    public func autoContrast(channel: Int? = nil, low: Double = 0.1, high: Double = 99.9) async throws {
        try await autoContrast(channel: channel, low: low, high: high, recordUndo: true)
    }

    private func autoContrast(channel: Int?, low: Double, high: Double, recordUndo: Bool) async throws {
        let info = seriesInfo
        if let channel, !info.channels.indices.contains(channel) {
            throw LIFError.outOfRange("channel \(channel) not in 0..<\(info.channels.count)")
        }
        guard low.isFinite, high.isFinite, low >= 0, high <= 100, low < high else {
            throw LIFError.outOfRange("percentiles \(low)…\(high)")
        }
        let channels = channel.map { [$0] } ?? Array(info.channels.indices)
        let ref = SendableLIFFile(file: file)
        let series = selectedSeries
        let z = self.z, t = self.t
        let projected = projection == .max && info.depth > 1
        let limits = try await Task.detached(priority: .userInitiated) { () throws -> [AutoLimit] in
            try Self.autoLimits(ref.file, series: series, info: info, channels: channels, projected: projected,
                                z: z, t: t, low: low, high: high)
        }.value
        mutateSettings(series: series, action: .autoContrast, recordUndo: recordUndo) { s in
            for limit in limits {
                s[limit.channel].min = limit.min
                s[limit.channel].max = limit.max
            }
        }
    }

    /// The percentile limits of `channels`: of the max projection's histogram when `projected`, else of plane `z`.
    /// Shared by auto contrast on open and by batch export. Blocking: call off the main actor.
    nonisolated fileprivate static func autoLimits(_ file: LIFFile, series: Int, info: LIFSeries, channels: [Int],
                                                   projected: Bool, z: Int, t: Int, low: Double,
                                                   high: Double) throws -> [AutoLimit] {
        try channels.map { c in
            let r: (min: Int, max: Int)
            if projected {
                let bins = try Histograms.maxProjection(file, series: series, channel: c, t: t)
                r = LIFFile.autoContrastLimits(bins: bins, bitDepth: info.channels[c].bitDepth,
                                               lowPercentile: low, highPercentile: high)
            } else {
                r = try file.autoContrast(series: series, channel: c, z: z, lowPercentile: low, highPercentile: high)
            }
            return AutoLimit(channel: c, min: r.min, max: r.max)
        }
    }

    /// `defaults` with the one-time 0.1–99.9 % auto contrast applied (batch export of series without saved
    /// settings): from the max projection's histogram when `projected` (and the series has depth), else plane `z`.
    /// Blocking: call off the actor. Nothing is saved.
    nonisolated static func autoContrasted(_ defaults: [ChannelSettings], file: LIFFile, series: Int,
                                           projected: Bool, z: Int) throws -> [ChannelSettings] {
        let info = file.series[series]
        let limits = try autoLimits(file, series: series, info: info, channels: Array(info.channels.indices),
                                    projected: projected && info.depth > 1, z: z, t: 0, low: 0.1, high: 99.9)
        var s = defaults
        for limit in limits where s.indices.contains(limit.channel) {
            s[limit.channel].min = limit.min
            s[limit.channel].max = limit.max
        }
        return s
    }

    /// Zero-friction open: a per-channel 0.1–99.9 % auto-contrast of the shown series, once per file. Skipped when
    /// the sidecar already had settings for the series, when it was applied before (`autoApplied`, saved in the
    /// sidecar) or when the sidecar is from a newer version. Not an undo step: it is the starting point.
    func applyAutoContrastOnOpen() async {
        let series = selectedSeries
        guard !sidecarLocked, !sidecarSeries.contains(series), !autoApplied.contains(series),
              file.series.indices.contains(series), file.unreadable[file.series[series].id] == nil else { return }
        do {
            try await autoContrast(channel: nil, low: 0.1, high: 99.9, recordUndo: false)
        } catch {
            return   // the defaults stay; nothing to report on open
        }
        autoApplied.insert(series)
        scheduleSidecarSave()
    }

    // MARK: Solo and palettes

    /// The channel shown alone in the selected series (solo or composite off), or nil.
    public var soloedChannel: Int? { isolation[selectedSeries]?.channel }

    /// Solo `c`: show it alone; when it already is the solo channel, restore the visibility from before the solo.
    /// One undo step. An index outside the series' channels is ignored (callers validate).
    public func soloChannel(_ c: Int) {
        guard seriesInfo.channels.indices.contains(c) else { return }
        let series = selectedSeries
        applyIsolation(ChannelIsolation.solo(c, current: currentSettings.map(\.visible), state: isolation[series]),
                       series: series, action: .solo)
    }

    /// Leaves solo (or composite off), restoring the visibility from before it. Nothing happens without one.
    public func exitSolo() {
        guard let current = isolation[selectedSeries] else { return }
        soloChannel(current.channel)
    }

    /// Composite on: restore the visibility from before composite off. Off: the first visible channel alone.
    public func setComposite(_ on: Bool) {
        let series = selectedSeries
        applyIsolation(ChannelIsolation.setComposite(on, current: currentSettings.map(\.visible),
                                                     state: isolation[series]),
                       series: series, action: .visibility)
    }

    /// Hides every channel but `c` (not remembered: there is nothing to restore).
    public func hideOthers(_ c: Int) {
        guard seriesInfo.channels.indices.contains(c) else { return }
        let visibility = ChannelIsolation.hideOthers(c, current: currentSettings.map(\.visible))
        mutateSettings(action: .visibility) { s in
            for (i, v) in visibility.enumerated() where s.indices.contains(i) { s[i].visible = v }
        }
        isolation[selectedSeries] = nil
    }

    private func applyIsolation(_ result: (visibility: [Bool], state: ChannelIsolation?), series: Int,
                                action: UndoAction) {
        mutateSettings(series: series, action: action) { s in
            for (i, v) in result.visibility.enumerated() where s.indices.contains(i) { s[i].visible = v }
        }
        if isolation[series] != result.state { isolation[series] = result.state }
    }

    /// Recolours the visible channels of the selected series with `palette`, in channel order (all channels
    /// when none is visible); hidden channels keep their colour. Custom colours are replaced. One undo step.
    public func applyPalette(_ palette: Palette) {
        let settings = currentSettings
        var targets = settings.indices.filter { settings[$0].visible }
        if targets.isEmpty { targets = Array(settings.indices) }
        let luts = palette.luts(count: targets.count)
        mutateSettings(action: .palette) { s in
            for (k, c) in targets.enumerated() where s.indices.contains(c) {
                s[c].lut = luts[k]
                s[c].customColor = nil
            }
        }
    }

    // MARK: Undo

    public var canUndo: Bool { undoStack.canUndo }
    public var canRedo: Bool { undoStack.canRedo }

    /// Groups the settings changes until `endBatch()` into one undo step (a slider or handle drag).
    public func beginBatch() {
        undoStack.beginBatch()
    }

    public func endBatch() {
        undoStack.endBatch()
    }

    /// Reverts the last step (display settings or an analysis edit, of any series of this document; its series is
    /// shown again) and returns what it was, or nil when there is nothing to undo.
    @discardableResult
    public func undo() -> UndoAction? {
        guard let top = undoStack.undoEntries.last else { return nil }
        guard let entry = undoStack.undo(current: currentSnapshot(like: top.state)) else { return nil }
        restore(entry.state)
        publishUndoState()
        return entry.action
    }

    /// Re-applies the last undone step and returns what it was, or nil when there is nothing to redo.
    @discardableResult
    public func redo() -> UndoAction? {
        guard let top = undoStack.redoEntries.last else { return nil }
        guard let entry = undoStack.redo(current: currentSnapshot(like: top.state)) else { return nil }
        restore(entry.state)
        publishUndoState()
        return entry.action
    }

    /// The current state of the same kind and series as `snapshot`.
    private func currentSnapshot(like snapshot: UndoSnapshot) -> UndoSnapshot {
        let series = snapshot.series
        switch snapshot {
        case .settings:
            let settings = channelSettings[series]
                ?? (file.series.indices.contains(series) ? Self.defaultSettings(for: file.series[series]) : [])
            return .settings(SettingsSnapshot(series: series, settings: settings, isolation: isolation[series]))
        case .analysis:
            return .analysis(series: series, state: analyses[series])
        }
    }

    private func restore(_ snapshot: UndoSnapshot) {
        let index = snapshot.series
        guard file.series.indices.contains(index) else { return }
        if index != selectedSeries, file.unreadable[file.series[index].id] == nil {
            let depth = file.series[index].depth
            // An analysis step shows its analysed slice (the overlay belongs to it).
            var z = depth / 2
            if case .analysis(_, let state?) = snapshot, state.z < depth { z = state.z }
            mutateView { $0 = ViewSelection(series: index, z: z, t: 0, projection: .none) }
        }
        switch snapshot {
        case .settings(let s):
            channelSettings[index] = Self.conform(s.settings, to: file.series[index])
            if isolation[index] != s.isolation { isolation[index] = s.isolation }
            revision &+= 1
        case .analysis(_, let state):
            setAnalysis(state, series: index)
        }
        scheduleSidecarSave()
    }

    func publishUndoState() {
        if undoAction != undoStack.undoAction { undoAction = undoStack.undoAction }
        if redoAction != undoStack.redoAction { redoAction = undoStack.redoAction }
    }

    // MARK: Rendering and export

    /// The full plane (or max projection) of the selected series, composited at `scale` (1 or 2), tagged
    /// with the `revision` it shows. GPU work runs in the `RenderService` actor. Throws `CancellationError`
    /// when the calling task is cancelled.
    public func renderCurrent(scale: Int = 1) async throws -> RenderResult {
        let request = makeRequest()
        let revision = self.revision
        let rendered = try await renderService.render(request, scale: scale)
        return RenderResult(image: rendered.image, revision: revision, clipping: rendered.clipping,
                            tiles: rendered.tiles)
    }

    /// The full plane (or max projection) composited at a reduced size, longer side at most `maxPixels`
    /// (MCP `get_snapshot` without a window). Throws `CancellationError` when the calling task is cancelled.
    public func renderPreview(maxPixels: Int) async throws -> RenderResult {
        let request = makeRequest()
        let revision = self.revision
        if let split = request.split {
            // The split view as a panel (labels, scale bar on the last tile), each tile composited small enough that
            // the montage's longer side stays near `maxPixels` (never full resolution); the caller downscales it.
            let grid = SplitGrid.dimensions(count: split.tiles.count)
            let across = max(grid.columns, grid.rows, 1)
            let tileSide = max(16, (maxPixels - 2 * (across - 1)) / across)
            let tileImages = try await renderService.renderTilesPreview(request, tiles: split.tiles,
                                                                        grayscale: split.grayscale,
                                                                        maxTileSide: tileSide)
            guard let lastTile = tileImages.last else { throw LIFRenderError.textureFailed }
            let rendered = RenderedImage(image: lastTile.image, clipping: ClippingStats.combined(tileImages),
                                         tiles: tileImages)
            let style = panelStyle()
            let settings = request.settings
            let visible = settings.indices.filter { settings[$0].visible }
            let tiles = rendered.tiles.map { tile in
                PanelTile(image: tile.image, label: style.label(tile.tile),
                          swatches: tile.tile.channel.map { [settings[$0].color] } ?? visible.map { settings[$0].color })
            }
            // µm per tile pixel (the tiles are smaller than the plane).
            let pixel = request.info.pixelSizeMicrons.x * Double(request.info.width)
                / Double(max(lastTile.image.width, 1))
            let image = try await Self.detached { () throws -> SendableCGImage in
                guard let montage = PanelComposer.compose(tiles, gutter: 2, labels: style.labels,
                                                          scaleBarPixelSize: pixel > 0 ? pixel : nil,
                                                          background: CGColor(red: 0.227, green: 0.227, blue: 0.235,
                                                                              alpha: 1)) else {
                    throw LIFRenderError.encodeFailed
                }
                return SendableCGImage(image: montage)
            }
            return RenderResult(image: image.image, revision: revision, clipping: rendered.clipping,
                                tiles: rendered.tiles)
        }
        let rendered = try await renderService.renderPreview(request, maxPixels: maxPixels)
        return RenderResult(image: rendered.image, revision: revision, clipping: rendered.clipping)
    }

    /// Latest-wins render for the UI: cancels this document's previous in-flight `requestRender` and
    /// returns nil when this one is superseded (a newer request replaced it), cancelled or fails, or when
    /// a newer revision has already been delivered. Results are therefore delivered in increasing revision
    /// order. A genuine failure (not a supersede or cancellation) is recorded in `lastRenderError`.
    public func requestRender(scale: Int = 1) async -> RenderResult? {
        renderTask?.cancel()
        let request = makeRequest()
        let revision = self.revision
        let service = renderService
        let task = Task<RenderResult, Error> {
            let rendered = try await service.render(request, scale: scale)
            return RenderResult(image: rendered.image, revision: revision, clipping: rendered.clipping,
                                tiles: rendered.tiles)
        }
        renderTask = task
        let outcome = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        // Superseded is decided by identity: a newer request replaced `renderTask`. (The cancel flag alone
        // cannot tell a superseded render from one whose caller went away.)
        let wasLatest = renderTask == task
        if wasLatest { renderTask = nil }
        guard wasLatest, !Task.isCancelled else { return nil }
        switch outcome {
        case .success(let result):
            if let last = lastDeliveredRevision, result.revision < last { return nil }
            lastDeliveredRevision = result.revision
            lastRenderFailure = nil
            if lastRenderError != nil { lastRenderError = nil }
            return result
        case .failure(let error):
            if !(error is CancellationError) {
                lastRenderFailure = error
                lastRenderError = String(describing: error)
            }
            return nil
        }
    }

    /// Exports the current view as described by `options`; returns the written files.
    /// Only GPU compositing runs in the render actor; scale bars, encoding and file IO run in a detached
    /// task, so interactive renders are not held up. `.tiffRaw` writes the native planes of the visible
    /// channels at the current Z (not supported for projections). Cancelling the calling task stops the
    /// export between files.
    public func export(to url: URL, options: ExportOptions) async throws -> [URL] {
        try await export(exportSnapshot(), to: url, options: options)
    }

    /// The view an export will show, taken now (series, Z, T, projection and channel settings). Pass it to
    /// `export(_:to:options:)` so that file names derived from it match the content even when the view
    /// changes while the export is being prepared.
    public func exportSnapshot() -> ExportSnapshot {
        var request = makeRequest()
        request.options = RenderOptions()   // exports never show the clipping overlay
        request.split = nil                 // a panel export is described by `ExportOptions.panel`
        return ExportSnapshot(request: request)
    }

    /// Exports `snapshot` (see `export(to:options:)`).
    public func export(_ snapshot: ExportSnapshot, to url: URL, options: ExportOptions) async throws -> [URL] {
        try await Self.export(snapshot.request, service: renderService, to: url, options: options,
                              hook: exportWriteHook)
    }

    /// The export path without a document (batch export): GPU compositing in `service`, writing detached.
    nonisolated static func export(_ request: RenderRequest, service renderService: RenderService, to url: URL,
                                   options: ExportOptions,
                                   hook: (@Sendable () async -> Void)? = nil) async throws -> [URL] {
        if options.format == .tiffRaw {
            return try await Self.detached {
                await hook?()
                return try ExportWriter.writeRaw(request, to: url, options: options)
            }
        }
        let rendered = try await renderService.renderExport(request, to: url, options: options)
        return try await Self.detached {
            await hook?()
            return try ExportWriter.write(rendered, options: options)
        }
    }

    /// Runs `body` in a detached task, forwarding cancellation of the calling task to it.
    nonisolated private static func detached<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func stateSnapshot() -> DocumentState {
        let info = seriesInfo
        return DocumentState(series: selectedSeries, seriesName: info.name, z: z, depth: info.depth,
                             frames: info.frames, projection: projection, channels: currentSettings,
                             zoom: Double(zoom), pixelSizeMicrons: info.pixelSizeMicrons.x,
                             zStepMicrons: info.zStepMicrons.map(abs))
    }

    // MARK: Sidecar

    /// Writes a pending (debounced) sidecar save now and waits for it.
    public func flushSidecar() async {
        await sidecarWriter.flush()
    }

    /// Writes a pending sidecar save now, blocking until it is on disk. Only for application termination.
    public func flushSidecarNow() {
        sidecarWriter.flushNow()
    }

    /// Schedules a debounced sidecar write. Only cheap copies are taken here; encoding runs on the writer's
    /// queue, and an analysis is encoded again only when it changed (`analysisGenerations`).
    func scheduleSidecarSave() {
        guard !sidecarLocked, sidecarEnabled else { return }
        let snapshot = Sidecar.Snapshot(settings: channelSettings, autoApplied: Array(autoApplied), analyses: analyses,
                                        generations: analysisGenerations, rawAnalyses: sidecarRawAnalyses,
                                        conditions: conditionLabels, extra: sidecarExtra)
        sidecarWriter.schedule(snapshot, for: file.url) { error in
            Task { @MainActor in self.lastSidecarError = error }
        }
    }

    // MARK: Helpers

    private func makeRequest() -> RenderRequest {
        var request = RenderRequest(file: file, series: selectedSeries, z: z, t: t, projection: projection,
                                    settings: currentSettings, options: RenderOptions(clippingOverlay: clippingOverlay))
        if viewMode == .split {
            let tiles = splitTiles
            // No visible channel: the composite path renders black and the view says why.
            if !tiles.isEmpty { request.split = SplitRender(tiles: tiles, grayscale: splitGrayscale) }
        }
        return request
    }

    private func ensureSettings(for series: Int) {
        guard file.series.indices.contains(series), channelSettings[series] == nil else { return }
        channelSettings[series] = Self.defaultSettings(for: file.series[series])
    }

    /// Visible, LUT from the file's XML, full range of the channel's bit depth, gamma 1.
    nonisolated static func defaultSettings(for channel: LIFChannel) -> ChannelSettings {
        ChannelSettings(lut: channel.defaultLUT, max: maxValue(bitDepth: channel.bitDepth))
    }

    nonisolated static func defaultSettings(for series: LIFSeries) -> [ChannelSettings] {
        series.channels.map(defaultSettings(for:))
    }

    nonisolated static func maxValue(bitDepth: Int) -> Int {
        (1 << Swift.min(Swift.max(bitDepth, 1), 16)) - 1
    }

    /// Clamps to `0 ≤ min < max ≤ 2^bits − 1`, gamma `0.1…5` (non-finite → 1), colour components `0…1`.
    nonisolated static func normalized(_ settings: ChannelSettings, bitDepth: Int) -> ChannelSettings {
        var s = settings
        let top = maxValue(bitDepth: bitDepth)
        s.max = Swift.min(Swift.max(s.max, 1), top)
        s.min = Swift.min(Swift.max(s.min, 0), s.max - 1)
        s.gamma = s.gamma.isFinite ? Swift.min(Swift.max(s.gamma, 0.1), 5) : 1
        if let c = s.customColor {
            s.customColor = [c.x, c.y, c.z].allSatisfy(\.isFinite)
                ? SIMD3(Swift.min(Swift.max(c.x, 0), 1), Swift.min(Swift.max(c.y, 0), 1), Swift.min(Swift.max(c.z, 0), 1))
                : nil
        }
        return s
    }

    /// One normalised entry per channel of `series` (missing entries take defaults, extras are dropped).
    nonisolated static func conform(_ settings: [ChannelSettings], to series: LIFSeries) -> [ChannelSettings] {
        series.channels.map { channel in
            let s = settings.indices.contains(channel.index) ? settings[channel.index] : defaultSettings(for: channel)
            return normalized(s, bitDepth: channel.bitDepth)
        }
    }
}

// MARK: - ViewerState

/// All open documents. State only; opening parses the file off the main actor.
@MainActor
public final class ViewerState: ObservableObject {
    /// The app's documents. Auto contrast on open starts on (the Settings default); the app applies the stored
    /// setting in `OdakApp.init`, before any document can open, and keeps it in sync with Settings.
    public static let shared = ViewerState(autoContrastOnOpen: true)

    @Published public private(set) var documents: [OpenDocument] = []
    @Published public var frontmost: DocumentID?

    public let renderService: RenderService
    /// Batch exports started from any window or by agents (the toolbar's progress control and MCP `get_job`).
    public let jobs: BatchJobCenter
    private var nextID = 1
    private var closeHandlers: [@MainActor (OpenDocument) -> Void] = []

    /// Whether documents opened from now on read and write their `.odak.json` sidecar. A document keeps the
    /// value it was opened with for its whole lifetime: one opened while this was false never reads or writes
    /// its sidecar, so turning the switch back on cannot overwrite a sidecar it never read. Documents already
    /// open when the switch is turned off keep saving until they close.
    public var sidecarEnabled = true
    /// Zero-friction open: a file opened without saved settings for its first series gets a per-channel
    /// 0.1–99.9 % auto-contrast once (`OpenDocument.applyAutoContrastOnOpen`). On in the app (`shared`); off by
    /// default so other users of the core (tests, tools) see the file's defaults.
    public var autoContrastOnOpen: Bool

    public init(renderService: RenderService = RenderService(), autoContrastOnOpen: Bool = false) {
        self.renderService = renderService
        self.autoContrastOnOpen = autoContrastOnOpen
        self.jobs = BatchJobCenter()
    }

    /// Calls `handler` whenever a document is closed (after it left `documents`).
    public func onDocumentClosed(_ handler: @escaping @MainActor (OpenDocument) -> Void) {
        closeHandlers.append(handler)
    }

    /// Memory-maps and parses `url` off the main actor, loads its sidecar, and makes it frontmost.
    /// Throws `LIFError.notALIF` for a file that is not a LIF container.
    public func open(url: URL) async throws -> OpenDocument {
        let useSidecar = sidecarEnabled
        let loaded = try await Task.detached(priority: .userInitiated) { () throws -> LoadedFile in
            let file = try LIFFile(url: url)
            guard !file.series.isEmpty else {
                throw LIFError.outOfRange("no image series in \(url.lastPathComponent)")
            }
            return LoadedFile(file: file,
                              sidecar: useSidecar ? Sidecar.loadContents(for: url, series: file.series) : nil)
        }.value
        let id = DocumentID(raw: nextID)
        nextID += 1
        let document = OpenDocument(id: id, file: loaded.file, sidecar: loaded.sidecar, renderService: renderService)
        document.sidecarEnabled = sidecarEnabled
        // Before the document is listed, so the first frame already shows the stretched contrast.
        if autoContrastOnOpen { await document.applyAutoContrastOnOpen() }
        documents.append(document)
        frontmost = id
        return document
    }

    /// Closes a document: removes it at once and writes its pending sidecar save synchronously, then, when
    /// no other document shows the same file, drops its cached textures and projections.
    /// Unknown ids are ignored.
    public func close(_ id: DocumentID) async {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        let document = documents.remove(at: index)
        document.isClosed = true
        document.cancelAnalyses()
        // Its batch analysis stops at once; the series it finished are already stored and saved below.
        jobs.documentClosed(id)
        if frontmost == id { frontmost = documents.last?.id }
        for handler in closeHandlers { handler(document) }
        // Synchronous, before the first suspension: a pending save is on disk even if the app quits while
        // the rest of the close is still running.
        document.flushSidecarNow()
        if !documents.contains(where: { $0.file.url == document.file.url }) {
            await renderService.evict(SendableLIFFile(file: document.file))
        }
    }

    /// Writes every document's pending sidecar save and waits for them.
    public func flushAllSidecars() async {
        for document in documents { await document.flushSidecar() }
    }

    /// Writes every pending sidecar save synchronously (blocks until done; debounced saves are at most
    /// a few hundred bytes each). The app's `applicationShouldTerminate` MUST call this (wired in Task 9),
    /// otherwise changes made in the last 500 ms before quitting are lost.
    public func flushAllSidecarsNow() {
        for document in documents { document.flushSidecarNow() }
    }

    /// The document with `id`, or the frontmost one when `id` is nil.
    public func document(_ id: DocumentID? = nil) throws -> OpenDocument {
        guard let target = id ?? frontmost else { throw ViewerError.noDocument }
        guard let document = documents.first(where: { $0.id == target }) else {
            throw ViewerError.unknownDocument(target)
        }
        return document
    }
}
