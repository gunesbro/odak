import Foundation
import Combine
import CoreGraphics
import LIFKit
import LIFAnalysis
import OdakCore

/// The Analyze tab's four parameters, with plain-language labels in the UI; the auto-QC counter's names appear only
/// in the ⓘ help.
enum AnalysisParameterField: String, CaseIterable, Sendable {
    case spotSize, sensitivity, dimCutoff, ratio

    /// The auto-QC counter's name.
    var technicalName: String {
        switch self {
        case .spotSize: return "spotSize"
        case .sensitivity: return "peakNstd"
        case .dimCutoff: return "redMinimumSD"
        case .ratio: return "rThresh"
        }
    }

    func value(in p: PunctaParameters) -> Double {
        switch self {
        case .spotSize: return p.spotSizeMicrons
        case .sensitivity: return p.peakNstd
        case .dimCutoff: return p.redMinimumSD
        case .ratio: return p.rThresh
        }
    }

    func set(_ v: Double, in p: inout PunctaParameters) {
        switch self {
        case .spotSize: p.spotSizeMicrons = v
        case .sensitivity: p.peakNstd = v
        case .dimCutoff: p.redMinimumSD = v
        case .ratio: p.rThresh = v
        }
    }

    /// The field's text for `v`: two decimals for spot size and ratio, one for the SD values, more when the value
    /// has them (never rounded away). Always with a decimal point; `parse` also takes a comma.
    func text(_ v: Double) -> String {
        let minimum = self == .spotSize || self == .ratio ? 2 : 1
        for digits in minimum...6 {
            let s = String(format: "%.\(digits)f", v)
            if Double(s) == v { return s }
        }
        return String(format: "%.6f", v)
    }

    /// A typed number ("0.1", "0,1", " 2 "), or nil.
    static func parse(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !trimmed.isEmpty, let v = Double(trimmed), v.isFinite else { return nil }
        return v
    }
}

/// Why Analyze is disabled (the tab words each case).
enum AnalyzeBlocker: Equatable, Sendable {
    case noDocument, multiSelect, unreadable, maxProjection
    /// The channel roles don't work (missing, duplicate, out of range; no nuclear channel for automatic cells).
    case roles(AnalysisError)
    case parameter(AnalysisParameterField)
    /// "Click or draw" without any cell marked yet.
    case noCells
}

/// Where the overlay of the series on screen stands (AnalysisOverlay board).
enum OverlayPlacement: Equatable, Sendable {
    /// No analysis of this series (or one that no longer fits the file).
    case none
    /// The analysed slice is on screen.
    case shown
    /// Another slice is on screen; the analysis is on slice `z` (0-based).
    case otherSlice(Int)
    /// The max projection is on screen (analyses are of single slices).
    case maxProjection
}

/// The legend's per-class visibility.
struct OverlayClasses: OptionSet, Sendable {
    let rawValue: Int
    static let yellow = OverlayClasses(rawValue: 1)
    static let red = OverlayClasses(rawValue: 2)
    static let black = OverlayClasses(rawValue: 4)
    static let cells = OverlayClasses(rawValue: 8)
    static let all: OverlayClasses = [.yellow, .red, .black, .cells]
}

/// The overlay's visibility (`A`, the toolbar toggle, the legend's class toggles) and its prepared data. Observed by
/// the overlay and the toolbar only, so runs and parameter edits never redraw the canvas overlay.
@MainActor
final class AnalysisOverlayState: ObservableObject {
    @Published var visible = true
    @Published var classes: OverlayClasses = .all
    @Published var data: AnalysisOverlayData?
    @Published var placement: OverlayPlacement = .none
    /// The series on screen.
    @Published var series: Int?
    /// Cell editing is on (the tooltip drops its click hint).
    @Published var editing = false

    /// Whether markers and outlines are drawn now.
    var isShown: Bool {
        guard visible, placement == .shown, let data, data.series == series else { return false }
        return true
    }

    /// The overlay can show for the series on screen (toolbar toggle and `A` are enabled): its analysed slice is on
    /// screen, or another slice (the hint chip leads back to it). Not in Max projection.
    var isAvailable: Bool {
        switch placement {
        case .shown, .otherSlice: return true
        case .none, .maxProjection: return false
        }
    }

    func toggle(_ kind: OverlayClasses) {
        if classes.contains(kind) { classes.remove(kind) } else { classes.insert(kind) }
    }
}

/// The cell under the pointer (only changes when another cell is entered), observed by the overlay for the hovered
/// outline and by the pixel readout; `pointer` (observed by the tooltip alone) follows every move.
@MainActor
final class AnalysisHover: ObservableObject {
    struct Cell: Equatable {
        /// Index into the overlay's cells.
        let index: Int
        /// The cell's number.
        let id: Int
    }

    @Published private(set) var hovered: Cell?
    let pointer = AnalysisHoverPoint()

    var cell: Int? { hovered?.index }

    func set(_ hovered: Cell?, point: CGPoint?, tile: Int?) {
        if self.hovered != hovered { self.hovered = hovered }
        let p = hovered == nil ? nil : point
        if pointer.point != p || pointer.tile != tile {
            pointer.point = p
            pointer.tile = tile
        }
    }
}

@MainActor
final class AnalysisHoverPoint: ObservableObject {
    /// Image point under the pointer while it is over a cell.
    @Published var point: CGPoint?
    /// The split view's tile under the pointer (nil: the composite).
    var tile: Int?
}

/// The Analyze menu's enabled states and checkmark.
@MainActor
final class AnalysisMenuModel: ObservableObject {
    @Published var state = AnalysisModel.MenuState()
}

/// Cells per analysed series, for the sidebar's "analysed" badges (changes only when an analysis does).
@MainActor
final class AnalysisBadges: ObservableObject {
    @Published var cells: [Int: Int] = [:]
}

/// The Analyze tab's state for one window (AnalyzeTab and AnalysisStates boards): the preset and the typed
/// parameters, channel roles (guessed per series, editable), how cells are found, live preview, each series' run
/// (progress, errors), and the on-image overlay's state. The analysis itself is the document's
/// (`OpenDocument.analyze`): it runs off the main actor, latest wins per series, and the results are saved in the
/// sidecar.
@MainActor
final class AnalysisModel: ObservableObject {
    enum LiveAction: Equatable, Sendable { case reclassify, redetect }

    /// One run this model started: its job (so live preview can restart it with new parameters) and progress.
    struct RunState: Equatable {
        let token: Int
        var z: Int
        var parameters: PunctaParameters
        var roles: ChannelRoles
        var cells: AnalysisCellSource
        var explicit: Bool
        var fraction: Double = 0
        var stage: AnalysisProgress.Stage = .readingPlanes
    }

    /// Why the last run of a series failed.
    struct RunFailure: Equatable {
        var error: AnalysisError?
        /// Any other failure (a read error), as text.
        var text: String?
    }

    /// Roles and cell mode chosen by hand for one series (nil: the preset's / the guess).
    struct SeriesChoice: Equatable {
        var roles: ChannelRoles?
        var cellMode: AnalysisCellSource?
    }

    /// What the Analyze menu needs (observed by the menu instead of the document).
    struct MenuState: Equatable {
        var single = false
        var editable = false
        var overlayAvailable = false
        var overlayVisible = true
    }

    @Published private(set) var presetName = AnalysisPreset.defaultName
    @Published private(set) var presets: [AnalysisPreset] = []
    @Published private(set) var fields: [AnalysisParameterField: String] = [:]
    @Published private(set) var choices: [Int: SeriesChoice] = [:]
    @Published var livePreview = true {
        didSet { if livePreview, !oldValue { fieldsChanged() } }
    }
    /// The runs this model started that are still going, by series.
    @Published private(set) var runs: [Int: RunState] = [:]
    @Published private(set) var failures: [Int: RunFailure] = [:]
    /// Banners the user put aside ("Keep This Result"), by series and analysis date. Only the banner hides: the
    /// warning stays on the result (LAST RUN glyph, canvas chip, results window, CSV, methods; owner ruling R2).
    @Published private(set) var dismissedWarnings: Set<String> = []

    let overlay = AnalysisOverlayState()
    let hover = AnalysisHover()
    let badges = AnalysisBadges()
    /// What the Analyze menu shows (its own object, so runs and edits never re-evaluate the menu bar).
    let menu = AnalysisMenuModel()
    /// Cell editing and selection on the image (D2).
    let editing = CellEditModel()
    /// The red/green threshold helper (D2).
    let ratioHelper = RatioHelperModel()

    /// Where presets are read and saved (tests use their own).
    var presetStore: AnalysisPresetStore = .shared
    /// The pause after the last edit before live preview counts again.
    var liveDelay: Duration = .milliseconds(300)
    /// What the last live-preview update did (tests).
    private(set) var lastLiveAction: LiveAction?
    /// The fields' decimal separator (the UI language's).
    private(set) var decimalSeparator = "."
    /// Runs before each overlay build off the main actor (tests: makes an older build finish last).
    var overlayBuildDelay: (@Sendable (UInt64) async -> Void)?
    /// Overlay builds started (tests).
    private(set) var overlayBuildCount = 0

    private(set) weak var document: OpenDocument?
    weak var window: WindowModel?
    private var subscriptions: Set<AnyCancellable> = []
    private var liveTask: Task<Void, Never>?
    private var nextToken = 0
    private var buildJob: Task<AnalysisOverlayData?, Never>?
    private var buildToken = 0
    /// The analysis the overlay was (or is being) built from, and the document revision and series then.
    private var builtAnalysis: SeriesAnalysis?
    private var builtRevision: UInt64?
    private var builtSeries: Int?
    private var offeredRatioHelper: Set<String> = []
    /// A cell to select and centre once the overlay of its series is built (Results ▸ Reveal in Viewer).
    private(set) var pendingReveal: (series: Int, cell: Int)?
    /// The working parameters were set once (owner ruling R4: they then belong to the window, not to a series).
    private var fieldsLoaded = false
    /// The split tile under the pointer (set by the canvas just before each pointer move).
    var pointerTile: Int?

    // MARK: Document

    func attach(_ doc: OpenDocument, window: WindowModel) {
        detach()
        document = doc
        self.window = window
        reloadPresets()
        // Owner ruling R4: the window's working parameters are set once; another file or series keeps them.
        if !fieldsLoaded {
            fieldsLoaded = true
            if let current = doc.currentAnalysis {
                if presets.contains(where: { $0.name == current.presetName }) { presetName = current.presetName }
                load(current.parameters)
            } else {
                load(preset.puncta)
            }
        }
        doc.$analyses.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        doc.$selectedSeries.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        doc.$z.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        doc.$projection.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        window.$selection.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        overlay.$visible.sink { [weak self] _ in self?.scheduleSync() }.store(in: &subscriptions)
        editing.attach(self, document: doc)
        ratioHelper.analysis = self
        sync()
    }

    /// The publishers fire before the value is stored: read the state on the next main-actor turn.
    nonisolated private func scheduleSync() {
        Task { @MainActor [weak self] in self?.sync() }
    }

    func detach() {
        editing.detach()
        // Closing or reloading the window cancels the helper while its document is still known (UI I3).
        ratioHelper.close()
        pendingReveal = nil
        subscriptions.removeAll()
        liveTask?.cancel()
        buildJob?.cancel()
        buildToken &+= 1
        nextToken &+= 1
        runs = [:]
        failures = [:]
        builtAnalysis = nil
        builtRevision = nil
        builtSeries = nil
        overlay.data = nil
        overlay.placement = .none
        overlay.series = nil
        hover.set(nil, point: nil, tile: nil)
        badges.cells = [:]
        choices = [:]
        menu.state = MenuState()
        document = nil
        window = nil
    }

    /// Brings badges, overlay data and placement, and the menu state in line with the document.
    func sync() {
        guard let doc = document else { return }
        let cells = doc.analyses.mapValues(\.cells.count)
        if badges.cells != cells { badges.cells = cells }
        let series = doc.selectedSeries
        if overlay.series != series {
            let switched = overlay.series != nil
            overlay.series = series
            if switched { seriesChanged(to: series) }
        }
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
            hover.set(nil, point: nil, tile: nil)
        }
        // Hiding the overlay ends editing and drops the selection: cells that can't be seen are never edited.
        if !overlay.visible, editing.isActive || !editing.selection.isEmpty {
            editing.end()
            editing.setSelection([])
        }
        applyPendingReveal()
        let single = !(window?.isMultiSelect ?? false)
        let state = MenuState(single: single, editable: single && placement != .maxProjection
                                && !(doc.projection == .max && doc.seriesInfo.depth > 1),
                              overlayAvailable: single && overlay.isAvailable, overlayVisible: overlay.visible)
        if menu.state != state { menu.state = state }
    }

    /// Another series is on screen: the working parameters stay (owner ruling R4: never silently overwritten; the
    /// tab tags a series analysed with others). Live preview acts on the series it was edited on only.
    private func seriesChanged(to series: Int) {
        liveTask?.cancel()
        liveTask = nil
    }

    static func placement(_ doc: OpenDocument) -> OverlayPlacement {
        let series = doc.selectedSeries
        guard let analysis = doc.analyses[series], !doc.isAnalysisStale(series) else { return .none }
        if doc.projection == .max, doc.seriesInfo.depth > 1 { return .maxProjection }
        return doc.z == analysis.z ? .shown : .otherSlice(analysis.z)
    }

    /// Prepares the overlay off the main actor (reusing the cells' geometry when only spots changed); the newest
    /// analysis wins.
    private func rebuild(_ analysis: SeriesAnalysis, revision: UInt64) {
        buildJob?.cancel()
        buildToken &+= 1
        let token = buildToken
        builtAnalysis = analysis
        let reuse = overlay.data?.geometry
        overlayBuildCount += 1
        let delay = overlayBuildDelay
        let job = Task.detached(priority: .userInitiated) { () -> AnalysisOverlayData? in
            if let delay { await delay(revision) }
            return AnalysisOverlayData.build(analysis, revision: revision, reuse: reuse, isCancelled: { Task.isCancelled })
        }
        buildJob = job
        Task { @MainActor [weak self] in
            let data = await job.value
            guard let self, self.buildToken == token, let data else { return }
            self.overlay.data = data
            self.hover.set(nil, point: nil, tile: nil)
            self.applyPendingReveal()
        }
    }

    // MARK: Reveal

    /// Results ▸ Reveal in Viewer: selects `cell` and centres the view on it as soon as the overlay of `series`
    /// is built (UI I2). The window has already switched to the series and its analysed slice.
    func reveal(cell: Int, series: Int) {
        pendingReveal = (series, cell)
        applyPendingReveal()
    }

    /// Applies the pending reveal once its series' overlay is on screen. Called after an overlay build and on every
    /// sync, so it lands after `CellEditModel.refresh` cleared the selection for the series switch.
    func applyPendingReveal() {
        guard let reveal = pendingReveal, let doc = document else { return }
        guard doc.selectedSeries == reveal.series, let data = overlay.data, data.series == reveal.series,
              Self.placement(doc) == .shown, editing.series == reveal.series else { return }
        pendingReveal = nil
        guard let cell = data.cells.first(where: { $0.id == reveal.cell }) else { return }
        overlay.visible = true
        overlay.classes.insert(.cells)
        editing.setSelection([reveal.cell])
        window?.viewport.centre(on: CGPoint(x: cell.bounds.midX, y: cell.bounds.midY))
    }

    /// The pointer moved over image point `q` (nil: it left the image) in split tile `tile`.
    func pointerMoved(_ q: CGPoint?, tile: Int? = nil) {
        guard let q, overlay.isShown, let data = overlay.data else {
            if hover.hovered != nil || hover.pointer.point != nil { hover.set(nil, point: nil, tile: nil) }
            return
        }
        let index = data.cellIndex(at: q)
        hover.set(index.map { AnalysisHover.Cell(index: $0, id: data.cells[$0].id) }, point: q, tile: tile)
    }

    // MARK: Presets

    var preset: AnalysisPreset {
        presets.first { $0.name == presetName } ?? presetStore.defaultPreset
    }

    func reloadPresets() {
        presets = presetStore.presets
        if !presets.contains(where: { $0.name == presetName }) { presetName = presetStore.defaultPreset.name }
    }

    /// The preset store's warning (an unreadable presets file was moved aside), or nil.
    var presetWarning: String? { presetStore.warning }

    /// Chooses a preset: its parameters fill the fields and its roles replace the ones chosen by hand.
    func selectPreset(_ name: String) {
        guard let chosen = presets.first(where: { $0.name == name }) else { return }
        presetName = chosen.name
        for key in choices.keys { choices[key]?.roles = nil }
        load(chosen.puncta)
        fieldsChanged()
    }

    /// True when the fields or the hand-chosen roles differ from the preset.
    var presetIsEdited: Bool {
        guard let draft = draftParameters else { return true }
        if draft != preset.puncta { return true }
        guard let doc = document, let override = choices[doc.selectedSeries]?.roles else { return false }
        return override != preset.resolvedRoles(for: doc.seriesInfo.channels)
    }

    /// Saves the fields (and roles chosen by hand) into the current preset. A changed red/green threshold needs
    /// confirming again with the ratio helper.
    func savePreset() {
        guard let draft = draftParameters else { return }
        var updated = preset
        if draft.rThresh != updated.puncta.rThresh { updated.rThreshConfirmed = false }
        updated.puncta = draft
        if let doc = document, let override = choices[doc.selectedSeries]?.roles { updated.roles = override }
        presetStore.save(updated)
        reloadPresets()
        presetName = updated.name
        if let doc = document { choices[doc.selectedSeries]?.roles = nil }
    }

    /// Why `name` can't be used for a new preset (empty, taken) as a UI string key, or nil.
    func duplicateProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a name for the preset." }
        if presets.contains(where: { $0.name == trimmed }) { return "A preset with this name already exists." }
        return nil
    }

    /// Saves the fields as a new preset named `name` and chooses it. Its red/green threshold starts unconfirmed
    /// (a copy is usually for other acquisition settings).
    @discardableResult
    func duplicatePreset(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard duplicateProblem(trimmed) == nil, let draft = draftParameters else { return false }
        var roles = preset.roles
        if let doc = document, let override = choices[doc.selectedSeries]?.roles { roles = override }
        presetStore.save(AnalysisPreset(name: trimmed, roles: roles, puncta: draft, segmentation: preset.segmentation,
                                        rThreshConfirmed: false))
        reloadPresets()
        presetName = trimmed
        if let doc = document { choices[doc.selectedSeries]?.roles = nil }
        return true
    }

    // MARK: Parameters

    private func load(_ p: PunctaParameters) {
        var out: [AnalysisParameterField: String] = [:]
        for field in AnalysisParameterField.allCases {
            out[field] = field.text(field.value(in: p)).replacingOccurrences(of: ".", with: decimalSeparator)
        }
        fields = out
    }

    /// The UI language's decimal separator for the fields ("," in Turkish); typed text keeps its numbers.
    func setDecimalSeparator(_ separator: String) {
        guard separator != decimalSeparator, separator.count == 1 else { return }
        let old = decimalSeparator
        decimalSeparator = separator
        fields = fields.mapValues { $0.replacingOccurrences(of: old, with: separator) }
    }

    func text(_ field: AnalysisParameterField) -> String { fields[field] ?? "" }

    func setText(_ text: String, for field: AnalysisParameterField) {
        guard fields[field] != text else { return }
        fields[field] = text
        fieldsChanged()
    }

    /// Sets a parameter's value (the ratio helper, tests). `live: false` changes only the field: live preview does
    /// not act on it (the ratio helper's value for a series no longer on screen).
    func setValue(_ value: Double, for field: AnalysisParameterField, live: Bool = true) {
        let text = field.text(value).replacingOccurrences(of: ".", with: decimalSeparator)
        if live {
            setText(text, for: field)
        } else if fields[field] != text {
            fields[field] = text
        }
    }

    /// The typed parameters if every field holds a usable number, else nil.
    var draftParameters: PunctaParameters? {
        var p = PunctaParameters()
        for field in AnalysisParameterField.allCases {
            guard let v = AnalysisParameterField.parse(text(field)) else { return nil }
            field.set(v, in: &p)
        }
        return try? p.validated()
    }

    /// The first field whose value is not a number or out of range, or nil.
    var parameterProblem: AnalysisParameterField? {
        AnalysisParameterField.allCases.first { isInvalid($0) }
    }

    func isInvalid(_ field: AnalysisParameterField) -> Bool {
        guard let v = AnalysisParameterField.parse(text(field)) else { return true }
        var p = PunctaParameters()
        field.set(v, in: &p)
        return (try? p.validated()) == nil
    }

    // MARK: Roles and cells

    /// The roles for `series`: chosen by hand, else the preset's, else guessed from names and colours.
    func roles(for series: Int) -> ChannelRoles {
        if let override = choices[series]?.roles { return override }
        guard let doc = document else { return preset.roles }
        return doc.resolvedRoles(series: series, preset: preset)
    }

    /// True when no role was chosen by hand or fixed by the preset (the tab says "Guessed from names and colours").
    func rolesAreGuessed(_ series: Int) -> Bool { choices[series]?.roles == nil && preset.roles.isEmpty }

    func setRole(_ role: ChannelRoles.Role, channel: Int?, series: Int) {
        var roles = roles(for: series)
        guard roles[role] != channel else { return }
        roles[role] = channel
        var choice = choices[series] ?? SeriesChoice()
        choice.roles = roles
        if role == .nuclei { choice.cellMode = channel == nil ? .existing : nil }
        choices[series] = choice
    }

    /// How cells are found for `series`: chosen by hand, else from nuclei when there is a nuclear channel.
    func cellMode(for series: Int) -> AnalysisCellSource {
        if let chosen = choices[series]?.cellMode { return chosen }
        return roles(for: series).nuclei == nil ? .existing : .nuclei
    }

    func setCellMode(_ mode: AnalysisCellSource, series: Int) {
        var choice = choices[series] ?? SeriesChoice()
        choice.cellMode = mode
        choices[series] = choice
    }

    // MARK: State

    /// Why Analyze can't run now, or nil.
    var blocker: AnalyzeBlocker? {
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

    /// A run of `series` is in flight (this tab's, an agent's or live preview's).
    func isRunning(_ series: Int) -> Bool {
        runs[series] != nil || (document?.analysesRunning.contains(series) ?? false)
    }

    /// The run of the series on screen, if this model started it (its progress).
    var currentRun: RunState? { document.flatMap { runs[$0.selectedSeries] } }

    /// The last failure of the series on screen.
    var currentFailure: RunFailure? { document.flatMap { failures[$0.selectedSeries] } }

    /// True when the last run of the series no longer matches what Analyze would do now (other roles, or a slice
    /// the file no longer has). Other parameters are `parametersDiffer` (owner ruling R4).
    func isStale(_ series: Int) -> Bool {
        guard let doc = document, let analysis = doc.analyses[series] else { return false }
        if doc.isAnalysisStale(series) { return true }
        return roles(for: series) != analysis.roles
    }

    /// The series was analysed with other parameters than the window's working ones ("Analysed with different
    /// parameters"; owner ruling R4).
    func parametersDiffer(_ series: Int) -> Bool {
        guard let doc = document, let analysis = doc.analyses[series], !doc.isAnalysisStale(series),
              let draft = draftParameters else { return false }
        return draft != analysis.parameters
    }

    /// "Use This Series' Parameters": the series' analysis parameters (and its preset, if it still exists) become
    /// the working ones. Nothing is counted again: they are the analysis' own.
    func useSeriesParameters() {
        guard let doc = document, let analysis = doc.analyses[doc.selectedSeries] else { return }
        liveTask?.cancel()
        liveTask = nil
        if presets.contains(where: { $0.name == analysis.presetName }) { presetName = analysis.presetName }
        load(analysis.parameters)
    }

    /// The warnings of the analysis of `series` whose banner was not put aside (banners only; the result keeps
    /// every warning).
    func warnings(for series: Int) -> [AnalysisWarning] {
        guard let analysis = document?.analyses[series] else { return [] }
        let key = Self.warningKey(analysis)
        return analysis.warnings.filter { !dismissedWarnings.contains(key + Self.warningTag($0)) }
    }

    func dismissWarning(_ warning: AnalysisWarning, series: Int) {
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
    func analyze() -> Bool {
        guard let doc = document, blocker == nil, let parameters = draftParameters else { return false }
        let series = doc.selectedSeries
        liveTask?.cancel()
        liveTask = nil
        start(series: series, z: doc.z, parameters: parameters, roles: roles(for: series),
              cells: cellMode(for: series), explicit: true)
        return true
    }

    /// Stops the run of the series on screen now (only that series').
    func cancel() {
        guard let doc = document else { return }
        let series = doc.selectedSeries
        runs[series] = nil
        doc.cancelAnalysis(series: series)
    }

    private func start(series: Int, z: Int, parameters: PunctaParameters, roles: ChannelRoles,
                       cells: AnalysisCellSource, explicit: Bool) {
        guard let doc = document else { return }
        nextToken &+= 1
        let token = nextToken
        failures[series] = nil
        runs[series] = RunState(token: token, z: z, parameters: parameters, roles: roles, cells: cells,
                                explicit: explicit)
        let preset = self.preset
        // Progress comes from a worker thread: hop to the main actor, keep only this run's.
        let reportProgress: @Sendable (AnalysisProgress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.report(progress, series: series, token: token) }
        }
        Task { @MainActor [weak self] in
            // Cancelled (or superseded) before it started.
            guard let current = self, current.runs[series]?.token == token else { return }
            do {
                // Live preview's recount in the same cells is an undo step that keeps the cell edits' steps (M6).
                _ = try await doc.analyze(series: series, z: z, preset: preset, parameters: parameters, roles: roles,
                                          cells: cells, undoable: !explicit, progress: reportProgress)
                guard let self, self.runs[series]?.token == token else { return }
                self.runs[series] = nil
                if explicit { self.offerRatioHelper(preset, series: series) }
            } catch {
                guard let self, self.runs[series]?.token == token else { return }
                self.runs[series] = nil
                if error is CancellationError { return }
                if let analysisError = error as? AnalysisError {
                    self.failures[series] = RunFailure(error: analysisError)
                } else {
                    self.failures[series] = RunFailure(text: error.localizedDescription)
                }
            }
        }
    }

    private func report(_ progress: AnalysisProgress, series: Int, token: Int) {
        guard var run = runs[series], run.token == token else { return }
        run.fraction = progress.fraction
        run.stage = progress.stage
        runs[series] = run
    }

    /// Owner decision 2: the first analysis with a preset whose threshold is unconfirmed opens the ratio helper
    /// (once per preset and window; nothing is blocked).
    /// Only on the series that was analysed, still on screen alone (not another series or the batch panel).
    private func offerRatioHelper(_ preset: AnalysisPreset, series: Int) {
        guard !preset.rThreshConfirmed, !offeredRatioHelper.contains(preset.name),
              document?.selectedSeries == series, window?.isMultiSelect == false else { return }
        offeredRatioHelper.insert(preset.name)
        window?.showRatioHelper()
    }

    // MARK: Live preview

    /// Live preview is off with several series selected (the batch panel's preset is for the batch) and while a
    /// batch analysis runs on this document (it would knock the series out of the batch; UI I1).
    var liveSuspended: Bool {
        guard let doc = document else { return true }
        if window?.isMultiSelect == true { return true }
        return window?.jobs.runningAnalysis(of: doc.id) != nil
    }

    /// A field changed: with live preview on and an analysis of the series on screen, count again after
    /// `liveDelay` without further edits (latest wins), on that series only.
    func fieldsChanged() {
        liveTask?.cancel()
        liveTask = nil
        guard livePreview, !liveSuspended, let doc = document, doc.analyses[doc.selectedSeries] != nil else { return }
        let series = doc.selectedSeries
        let delay = liveDelay
        liveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.applyLive(series: series)
        }
    }

    /// Only the red/green threshold or the dim-spot cutoff changed: re-classify (instant). Spot size or sensitivity
    /// changed: detect again — the run in flight's job (an explicit Analyze keeps its roles, slice and cells) with the
    /// new parameters, else the analysis' own slice and cells.
    func applyLive(series: Int) {
        guard !liveSuspended, let doc = document, doc.selectedSeries == series, let draft = draftParameters else { return }
        guard let current = doc.analyses[series], !doc.isAnalysisStale(series),
              !(doc.projection == .max && doc.seriesInfo.depth > 1) else { return }
        let job = runs[series]
        let base = job?.parameters ?? current.parameters
        guard draft != base else { return }
        if draft.spotSizeMicrons == base.spotSizeMicrons, draft.peakNstd == base.peakNstd {
            lastLiveAction = .reclassify
            if job != nil { runs[series]?.parameters = draft }
            do {
                try doc.reclassify(series: series, parameters: draft)
                failures[series] = nil
            } catch AnalysisError.needsRedetection where doc.analysesRunning.contains(series) {
                // The running run takes the new threshold when it finishes.
            } catch let error as AnalysisError {
                failures[series] = RunFailure(error: error)
            } catch {
                failures[series] = RunFailure(text: error.localizedDescription)
            }
            return
        }
        if let job {
            lastLiveAction = .redetect
            start(series: series, z: job.z, parameters: draft, roles: job.roles, cells: job.cells, explicit: job.explicit)
            return
        }
        // Cells from nuclei need a nuclear channel; without cells and nuclei there is nothing to count again.
        if current.cells.isEmpty, current.roles.nuclei == nil { return }
        lastLiveAction = .redetect
        start(series: series, z: current.z, parameters: draft, roles: current.roles,
              cells: current.cells.isEmpty ? .nuclei : .existing, explicit: false)
    }
}
