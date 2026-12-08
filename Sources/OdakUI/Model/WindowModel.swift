import Foundation
import Combine
import CoreGraphics
import AppKit
import LIFKit
import LIFRender
import OdakCore
import os

/// Inspector tabs; Task 9b fills them (Analyze: v1.1 Task D1).
public enum InspectorTab: String, CaseIterable, Sendable {
    case channels, info, export, analyze
}

/// Why a file could not be opened (the view words it with `UserFacingError.message`).
public typealias OpenFailure = UserFacingError

/// Per-window view state: the window's document, sidebar selection and history. The rendered image lives in
/// `canvas` and the canvas focus in `canvasFocus`, so frames and focus changes never re-evaluate the views and
/// menus that observe this object. State only; opening, rendering, thumbnails and the pixel readout run off
/// the main actor.
@MainActor
public final class WindowModel: ObservableObject {
    public enum Phase: Equatable {
        case empty
        case opening(URL)
        case open
        case failed(URL, OpenFailure)
    }

    public let id = UUID()
    @Published public private(set) var phase: Phase = .empty
    @Published public private(set) var document: OpenDocument?
    @Published public private(set) var thumbnails: ThumbnailStore?
    /// Sidebar selection (⌘/⇧-click for several). One selected series is shown in the canvas.
    @Published public private(set) var selection: Set<Int> = []
    @Published public var searchText = ""
    @Published public var showInspector = false
    @Published public var inspectorTab: InspectorTab = .channels
    @Published public var showExportSheet = false
    /// The batch export sheet (several series, other .lif files).
    @Published public var showBatchExportSheet = false
    /// The batch progress popover under the toolbar's progress control.
    @Published public var showExportProgress = false
    /// The Z-stack choice the batch sheet opens with ("Export Max Projections…"); nil: the last one used.
    var batchSheetZMode: BatchZMode?
    /// The ⌘K command palette sheet.
    @Published public var showCommandPalette = false
    /// The command the palette chose, run once its sheet has closed (so a command that opens a sheet or a
    /// panel of its own finds the window free).
    var pendingPaletteRun: (@MainActor () async -> Void)?
    /// Set by ⌘E when the last used choices are blocked: the sheet then opens with them (not with the
    /// defaults), so it shows why. The sheet clears it.
    public var exportSheetStartsFromLastUsed = false
    @Published public private(set) var backStack: [Int] = []
    @Published public private(set) var forwardStack: [Int] = []
    @Published public private(set) var fileBytes: Int64?

    /// The image, slow-render pill and render failure (observed only by the viewport).
    public let canvas = CanvasModel()
    /// The clipping overlay's numbers for the canvas legend and the channel cards.
    public let clipping = ClippingReadout()
    /// Whether the canvas has keyboard focus in the key window (observed by the menu bar).
    public let canvasFocus = CanvasFocus()
    public let viewport = ViewportModel()
    public let probe = PixelProbe()
    public let viewer: ViewerState
    public let recents: RecentFiles
    /// Channel histograms of the plane on screen (observed only by the Channels tab).
    public let histograms = HistogramStore()
    /// The channel panel's solo / composite-off actions (the state is the document's).
    public let channelPanel = ChannelPanelModel()
    /// Runs exports and remembers the last choices (⌘E).
    public let exporter: ExportController
    /// Non-modal messages over the canvas ("Exported 3 files").
    public let toasts = ToastCenter()
    /// The Analyze tab and the on-image analysis overlay.
    let analysis = AnalysisModel()
    /// The Analyze tab in multi-select and the batch analysis popover (v1.1 Task D4).
    let batchAnalysis = BatchAnalysisModel()

    static let pillDelay: Duration = .milliseconds(150)
    static let historyLimit = 50

    private var observation: AnyCancellable?
    private var renderInFlight = false
    private var requestedRevision: UInt64?
    private var pillTask: Task<Void, Never>?

    /// MCP's view of the windows: snapshots, bringing forward, adopting documents agents open.
    let bridge: AppUIBridge

    public init(viewer: ViewerState = .shared, recents: RecentFiles = .shared,
                exportStore: ExportSettingsStore = .shared, bridge: AppUIBridge = .shared) {
        self.viewer = viewer
        self.recents = recents
        self.exporter = ExportController(store: exportStore)
        self.bridge = bridge
    }

    public var isMultiSelect: Bool { selection.count > 1 }
    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }

    // MARK: Opening and closing

    /// Opens `url` in this window (parsing runs off the main actor). The series list appears as soon as the
    /// header is parsed; thumbnails and the first render fill in afterwards.
    public func load(_ url: URL) async {
        if case .opening(let current) = phase, current == url { return }
        if document?.file.url.standardizedFileURL == url.standardizedFileURL { return }
        if document != nil { await close() }
        phase = .opening(url)
        do {
            // A document an agent opened (MCP `open_file`) is adopted, not opened a second time.
            let doc: OpenDocument
            if let adopted = bridge.claim(url, in: viewer) {
                doc = adopted
            } else {
                doc = try await viewer.open(url: url)
            }
            attach(doc)
            phase = .open
            let bytes = await Task.detached(priority: .utility) { () -> Int64? in
                (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            }.value
            fileBytes = bytes
            recents.note(RecentFile(path: url.path, seriesCount: doc.file.series.count, bytes: bytes ?? 0,
                                    opened: Date()))
        } catch {
            Logger.ui.error("Opening \(url.lastPathComponent, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            phase = .failed(url, UserFacingError(error))
        }
    }

    /// Closes the document and releases its image, thumbnails and caches. Awaits the core's close (the
    /// sidecar is flushed synchronously at its start).
    public func close() async {
        observation = nil
        pillTask?.cancel()
        renderInFlight = false
        requestedRevision = nil
        probe.stop()
        thumbnails?.removeAll()
        thumbnails = nil
        histograms.removeAll()
        toasts.dismiss()
        canvas.reset()
        clipping.update(nil)
        analysis.detach()
        selection = []
        backStack = []
        forwardStack = []
        fileBytes = nil
        let doc = document
        document = nil
        phase = .empty
        if let doc {
            bridge.unregister(document: doc.id)
            ColourPanelBridge.shared.release(document: doc)
            await viewer.close(doc.id)
        }
    }

    /// Clears a failed open so the empty state shows again.
    public func dismissFailure() {
        if case .failed = phase { phase = .empty }
    }

    private func attach(_ doc: OpenDocument) {
        document = doc
        bridge.register(self, document: doc.id)
        thumbnails = ThumbnailStore(file: doc.file)
        selection = [doc.selectedSeries]
        analysis.attach(doc, window: self)
        observation = doc.objectWillChange.sink { [weak self] _ in
            // objectWillChange fires before the change lands: react on the next main-actor turn.
            Task { @MainActor [weak self] in self?.documentChanged() }
        }
        scheduleRender()
    }

    // MARK: Render loop

    /// Re-renders when the document's revision moved; keeps the sidebar, thumbnails and readout in step.
    func documentChanged() {
        guard let doc = document else { return }
        if doc.revision != requestedRevision { scheduleRender() }
        if !isMultiSelect, selection != [doc.selectedSeries] { selection = [doc.selectedSeries] }
        thumbnails?.settingsChanged(series: doc.selectedSeries, settings: doc.currentSettings)
        probe.refresh(doc)
    }

    /// At most one render in flight per window: changes that arrive meanwhile are coalesced into one follow-up
    /// render of the newest revision, so scrubbing shows frames continuously instead of cancelling every one.
    private func scheduleRender() {
        guard let doc = document, !renderInFlight else { return }
        requestedRevision = doc.revision
        let info = doc.seriesInfo
        // No tiling yet: a plane larger than one GPU texture gets a clear message instead of a failed render.
        if CanvasModel.isTooLarge(width: info.width, height: info.height) {
            pillTask?.cancel()
            canvas.clearImage()
            if canvas.isRenderingSlowly { canvas.isRenderingSlowly = false }
            let failure = UserFacingError.planeTooLarge(width: info.width, height: info.height)
            if canvas.failure != failure { canvas.failure = failure }
            return
        }
        renderInFlight = true
        pillTask?.cancel()
        pillTask = Task { [weak self] in
            try? await Task.sleep(for: Self.pillDelay)
            guard !Task.isCancelled, let self, self.renderInFlight else { return }
            self.canvas.isRenderingSlowly = true
        }
        Task { [weak self] in
            let result = await doc.requestRender(scale: 1)
            guard let self, self.document === doc else { return }
            self.renderInFlight = false
            let canvas = self.canvas
            if let result {
                canvas.deliver(result.image, tiles: result.tiles, revision: result.revision)
                self.clipping.update(result.clipping)
                self.viewport.setImageSize(CGSize(width: result.image.width, height: result.image.height))
            }
            let failure = doc.lastRenderFailure.map { UserFacingError($0) }
            if let raw = doc.lastRenderError, failure != canvas.failure {
                Logger.ui.error("Render failed: \(raw, privacy: .public)")
            }
            if canvas.failure != failure { canvas.failure = failure }
            if doc.revision != self.requestedRevision {
                self.scheduleRender()
            } else {
                self.pillTask?.cancel()
                if canvas.isRenderingSlowly { canvas.isRenderingSlowly = false }
            }
        }
    }

    // MARK: Selection and history

    /// Sidebar selection changes. One series: show it (recording history). Several: multi-select mode
    /// (the canvas keeps the focused series). None: falls back to the shown series.
    public func setSelection(_ newValue: Set<Int>) {
        guard let doc = document else {
            selection = newValue
            return
        }
        let readable = newValue.filter { doc.file.unreadable[doc.file.series[$0].id] == nil }
        if readable.isEmpty {
            selection = [doc.selectedSeries]
            return
        }
        selection = readable
        if readable.count == 1, let only = readable.first, only != doc.selectedSeries {
            show(only, recordHistory: true)
        }
    }

    public func goBack() {
        guard let doc = document, let target = backStack.popLast() else { return }
        forwardStack.append(doc.selectedSeries)
        show(target, recordHistory: false)
    }

    public func goForward() {
        guard let doc = document, let target = forwardStack.popLast() else { return }
        backStack.append(doc.selectedSeries)
        show(target, recordHistory: false)
    }

    private func show(_ series: Int, recordHistory: Bool) {
        guard let doc = document else { return }
        let previous = doc.selectedSeries
        do {
            try doc.selectSeries(series)
        } catch {
            selection = [previous]
            return
        }
        if recordHistory, previous != series {
            backStack.append(previous)
            if backStack.count > Self.historyLimit { backStack.removeFirst() }
            forwardStack.removeAll()
        }
        selection = [series]
    }

    // MARK: Viewer commands

    public func stepZ(by delta: Int) {
        guard let doc = document, !isMultiSelect else { return }
        let target = min(max(doc.z + delta, 0), doc.seriesInfo.depth - 1)
        if target != doc.z { try? doc.setZ(target) }
    }

    public func setZ(_ z: Int) {
        guard let doc = document else { return }
        let target = min(max(z, 0), doc.seriesInfo.depth - 1)
        if target != doc.z { try? doc.setZ(target) }
    }

    public func setProjection(_ mode: ProjectionMode) {
        document?.setProjection(mode)
    }

    public func toggleProjection() {
        guard let doc = document, !isMultiSelect, doc.seriesInfo.depth > 1 else { return }
        doc.setProjection(doc.projection == .max ? .none : .max)
    }

    public func toggleChannel(_ c: Int) {
        guard let doc = document, doc.currentSettings.indices.contains(c) else { return }
        try? doc.setChannel(c, visible: !doc.currentSettings[c].visible)
    }

    /// View ▸ Show Clipping (S, toolbar).
    public func toggleClipping() {
        guard let doc = document else { return }
        doc.clippingOverlay.toggle()
    }

    /// View ▸ Split Channels (⌥⌘G, the toolbar's Composite | Split): one series on screen only.
    public func toggleSplit() {
        guard let doc = document, !isMultiSelect else { return }
        doc.viewMode = doc.viewMode == .split ? .composite : .split
    }

    /// View ▸ Grayscale Tiles, Show Merge Tile, Show Tile Labels (and the split view's chips). Turning one on from
    /// the composite also switches to the split view, so the change shows.
    public func toggleSplitGrayscale() {
        guard let doc = document else { return }
        doc.splitGrayscale.toggle()
        if !isMultiSelect { doc.viewMode = .split }
    }

    public func toggleSplitMerge() {
        guard let doc = document else { return }
        doc.splitShowsMerge.toggle()
        if !isMultiSelect { doc.viewMode = .split }
    }

    public func toggleSplitLabels() {
        guard let doc = document else { return }
        doc.splitShowsLabels.toggle()
        if !isMultiSelect { doc.viewMode = .split }
    }

    /// A double-click on a split tile: back to the composite, with that channel solo (the merge tile: the composite
    /// as it was).
    public func openTile(_ tile: SplitTile) {
        guard let doc = document, !isMultiSelect else { return }
        doc.viewMode = .composite
        if let c = tile.channel, doc.soloedChannel != c, doc.currentSettings.indices.contains(c) {
            doc.soloChannel(c)
        }
    }

    /// The panel look of a "Panel (as shown)" export from this window, in the UI's language.
    func panelStyle(_ doc: OpenDocument, l10n: L10n) -> PanelStyle {
        doc.panelStyle(channelLabels: doc.seriesInfo.channels.indices.map { ViewerFormat.channelName($0, l10n: l10n) },
                       mergeLabel: l10n["Merge"])
    }

    /// ⌥⌘1…9, ⌥-click, the card's Solo button: solo channel `c`, or leave solo when it already is.
    public func soloChannel(_ c: Int) {
        guard let doc = document, !isMultiSelect else { return }
        doc.soloChannel(c)
    }

    /// Esc on the canvas, the solo chip: leave solo. Returns false when there was no solo to leave.
    @discardableResult
    public func exitSolo() -> Bool {
        guard let doc = document, doc.soloedChannel != nil else { return false }
        doc.exitSolo()
        return true
    }

    // MARK: Export

    /// Exports the current view with `preferences` to `destination` and reports the result in a toast.
    /// Returns true when the export finished (also when every file was skipped).
    /// `panelGrayscale`: the export sheet's "Grayscale single channels" (nil: as the split view shows it).
    @discardableResult
    public func export(preferences: ExportPreferences, destination: ExportDestination, l10n: L10n,
                       panelGrayscale: Bool? = nil) async -> Bool {
        guard let doc = document, !isMultiSelect else { return false }
        var panel = panelStyle(doc, l10n: l10n)
        if let panelGrayscale { panel.grayscale = panelGrayscale }
        guard let outcome = await exporter.export(doc, preferences: preferences, destination: destination,
                                                  panel: panel) else {
            return false
        }
        toasts.show(Self.exportMessage(outcome, l10n: l10n), reveal: outcome.written)
        return true
    }

    /// The ⌘K palette or an export sheet is up: no export starts and no second export sheet opens (Task 15 M-3).
    /// The menu disables the export items with it; every export entry point (menu, palette, toolbar) checks it.
    public var exportModalIsUp: Bool { showCommandPalette || showExportSheet || showBatchExportSheet }

    /// File ▸ Export… (⇧⌘E) and the toolbar's Export button: the export sheet for one series, the batch sheet
    /// for several (owner decision 4).
    public func startExport() {
        guard document != nil, !exportModalIsUp else { return }
        if isMultiSelect {
            batchSheetZMode = nil
            showBatchExportSheet = true
        } else {
            showExportSheet = true
        }
    }

    /// The batch sheet for the selection with max projections ("Export Max Projections…" on several rows).
    public func exportMaxProjections() {
        startBatchExport(zMode: .maxProjection)
    }

    /// File ▸ Batch Export… (`zMode` nil: the last Z-stack choice).
    public func startBatchExport(zMode: BatchZMode? = nil) {
        guard document != nil, !exportModalIsUp else { return }
        batchSheetZMode = zMode
        showBatchExportSheet = true
    }

    /// File ▸ Export Max Projection… (one series): switches to the max projection and opens the export sheet.
    public func startExportMaxProjection() {
        guard let document, !exportModalIsUp else { return }
        document.setProjection(.max)
        showExportSheet = true
    }

    /// The jobs of this app session (the toolbar's progress control shows the newest).
    public var jobs: BatchJobCenter { viewer.jobs }

    /// Starts `spec` as a background job: checks the destination (creating the fallback default folder), records
    /// the choices as the last batch and the folder among the recents, and opens the progress popover. Returns why
    /// it could not start, or nil.
    @discardableResult
    public func startBatch(_ spec: BatchJobSpec, batch: BatchPreferences) async -> UserFacingError? {
        let store = exporter.store
        var paths: ResolvedFolders?
        if case .folder(let folder) = spec.destination {
            let defaultFolder = store.defaultFolder
            let create = store.defaultFolderIsFallback
                && FolderPath.normalize(folder.path) == FolderPath.normalize(defaultFolder.path)
            let checked = await Task.detached(priority: .userInitiated) { () -> ResolvedFolders? in
                let fm = FileManager.default
                if create, !fm.fileExists(atPath: folder.path) {
                    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    return nil
                }
                return ResolvedFolders(folder: FolderPath.resolved(folder.path),
                                       defaultFolder: FolderPath.resolved(defaultFolder.path))
            }.value
            guard let checked else { return .cannotWriteFolder }
            paths = checked
        }
        store.lastBatch = batch
        if let paths, case .folder = batch.destination {
            store.lastDestination = store.noteExportFolder(paths) ? .folder(paths.folder) : .defaultFolder
        } else {
            store.lastDestination = batch.destination
        }
        viewer.startBatch(spec)
        showExportProgress = true
        return nil
    }

    /// File ▸ Export Again (⌘E): the last export's choices, applied to the current view; in multi-select the last
    /// batch's choices, applied to the selected series.
    public func exportAgain(l10n: L10n) {
        guard !exportModalIsUp else { return }
        if isMultiSelect, let doc = document {
            guard let last = exporter.store.lastBatch else {
                startExport()
                return
            }
            let model = BatchExportModel(document: doc, selection: selection, store: exporter.store, batch: last)
            guard model.canStart else {
                startExport()
                return
            }
            let spec = model.spec(sessionSettings: viewer.sessionSettings(), panel: panelStyle(doc, l10n: l10n))
            Task {
                if let failure = await startBatch(spec, batch: last) { toasts.show(failure.message(l10n)) }
            }
            return
        }
        guard let doc = document, let preferences = exporter.store.lastPreferences else {
            showExportSheet = true
            return
        }
        // Blocked (all channels hidden, raw data of a projection): open the sheet, which shows why.
        if ExportController.blocker(doc, preferences) != nil {
            exportSheetStartsFromLastUsed = true
            showExportSheet = true
            return
        }
        let destination = exporter.store.lastDestination
        Task {
            if !(await export(preferences: preferences, destination: destination, l10n: l10n)),
               let failure = exporter.failure {
                toasts.show(failure.message(l10n))
            }
        }
    }

    /// "Exported 3 files", "Exported 1 file · 1 skipped", "Skipped 2 files that already exist".
    nonisolated static func exportMessage(_ outcome: ExportOutcome, l10n: L10n) -> String {
        let n = outcome.written.count
        if n == 0 {
            return outcome.skipped == 1 ? l10n["Skipped 1 file that already exists"]
                                        : l10n.format("Skipped %lld files that already exist", outcome.skipped)
        }
        var text = n == 1 ? l10n["Exported 1 file"] : l10n.format("Exported %lld files", n)
        if outcome.skipped > 0 { text += " · " + l10n.format("%lld skipped", outcome.skipped) }
        return text
    }

    /// Runs the command the palette chose (its sheet's `onDismiss`).
    func runPendingPaletteCommand() {
        guard let run = pendingPaletteRun else { return }
        pendingPaletteRun = nil
        Task { await run() }
    }

    public func showMetadata() {
        inspectorTab = .info
        showInspector = true
    }

    /// View ▸ Show or Hide Inspector (⌃⌘I).
    public func toggleInspector() {
        showInspector.toggle()
    }

    // MARK: Share

    /// True while File ▸ Share… renders the image it shares (the toolbar button waits meanwhile).
    @Published public private(set) var isPreparingShare = false
    /// The toolbar's Share button, which the share picker hangs from (set by the button itself; nil while the
    /// toolbar is hidden or the button is in the overflow menu).
    weak var shareAnchor: NSView?
    /// The picker on screen (kept until it closes).
    private var sharePicker: NSSharingServicePicker?
    /// This window's share folders (removed when the window closes).
    private var shareFolders: [URL] = []
    /// The window showing this model (set by the window itself), for the share picker's fallback anchor.
    weak var hostWindow: NSWindow?

    /// Whether File ▸ Share… can run: one series on screen, no share being prepared, no palette or export sheet up.
    public var canShare: Bool { document != nil && !isMultiSelect && !isPreparingShare && !exportModalIsUp }

    /// File ▸ Share… and the toolbar's Share button: the current view as a PNG at 1× (with the scale bar when the
    /// viewer shows it, `scaleBar` nil: the View ▸ Show Scale Bar setting), rendered off the main actor through the
    /// export path into a temporary file named as an export would be, then offered in the system share picker.
    public func share(scaleBar: Bool? = nil, l10n: L10n) {
        guard let doc = document, canShare else { return }
        guard doc.currentSettings.contains(where: \.visible) else {
            toasts.show(UserFacingError.noVisibleChannels.message(l10n))
            return
        }
        isPreparingShare = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isPreparingShare = false }
            do {
                let urls = try await self.renderShareImage(doc, scaleBar: scaleBar)
                guard self.document === doc, !urls.isEmpty else { return }
                self.presentSharePicker(urls)
            } catch is CancellationError {
            } catch {
                Logger.ui.error("Share failed: \(String(describing: error), privacy: .public)")
                self.toasts.show(UserFacingError(exportError: error).message(l10n))
            }
        }
    }

    /// Renders what File ▸ Share… shares: the view of `doc` as it is now, PNG at 1×, composite, into a new
    /// temporary folder. The view is frozen at the call; compositing runs in the render actor, encoding and IO
    /// detached.
    func renderShareImage(_ doc: OpenDocument, scaleBar: Bool? = nil, date: Date = Date()) async throws -> [URL] {
        let snapshot = doc.exportSnapshot()
        let showsScaleBar = scaleBar ?? (UserDefaults.standard.object(forKey: "showScaleBar") as? Bool ?? true)
        let name = ExportPlacement.names(for: snapshot, template: exporter.store.exportNamingTemplate, separate: false,
                                         date: date, fileExtension: "png").first ?? "Odak"
        let options = ExportOptions(format: .png, scaleBar: showsScaleBar, scale: 1, channels: .composite)
        let folder = try await Task.detached(priority: .userInitiated) { try WindowModel.makeShareFolder() }.value
        shareFolders.append(folder)
        let base = folder.appendingPathComponent(name).appendingPathExtension("png")
        return try await doc.export(snapshot, to: base, options: options)
    }

    /// Where shares are written: one folder per share under the temporary folder's "Odak Share".
    nonisolated static var shareRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Odak Share", isDirectory: true)
    }

    /// Share folders older than this are removed when the next share starts (any window's): their pickers and
    /// transfers have long finished. Younger ones may still be read by a picker, AirDrop or Mail.
    nonisolated static let shareFolderLifetime: TimeInterval = 3600

    /// A new folder for one share; share folders older than `shareFolderLifetime` are removed first.
    nonisolated static func makeShareFolder(now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let root = shareRoot
        if let old = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) {
            for url in old {
                let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                if now.timeIntervalSince(created) > shareFolderLifetime { try? fm.removeItem(at: url) }
            }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Removes every share folder (the app is quitting).
    nonisolated public static func removeAllShareFolders() {
        try? FileManager.default.removeItem(at: shareRoot)
    }

    /// Removes this window's share folders (the window is closing), off the main actor.
    func removeOwnShareFolders() {
        let folders = shareFolders
        shareFolders = []
        guard !folders.isEmpty else { return }
        Task.detached(priority: .utility) {
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
        }
    }

    private func presentSharePicker(_ urls: [URL]) {
        let picker = NSSharingServicePicker(items: urls)
        sharePicker = picker
        if let anchor = shareAnchor, anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor {
            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let content = (shareAnchor?.window ?? hostWindow)?.contentView {
            // From the palette or the menu with no toolbar button on screen: under the window's top right corner.
            let corner = NSRect(x: content.bounds.maxX - 60, y: content.isFlipped ? 0 : content.bounds.maxY - 1,
                                width: 1, height: 1)
            picker.show(relativeTo: corner, of: content, preferredEdge: .minY)
        }
    }

    // MARK: Canvas

    /// The canvas's first-responder status, or its window's key or sheet status, changed.
    func canvasFocusChanged(firstResponder: Bool, windowIsKey: Bool, hasAttachedSheet: Bool) {
        canvasFocus.update(canvasIsFirstResponder: firstResponder, windowIsKey: windowIsKey,
                           hasAttachedSheet: hasAttachedSheet)
    }

    /// The pointer moved over image pixel (x, y), or left the image (nil).
    func pointerMoved(toImagePixel point: CGPoint?) {
        analysis.pointerMoved(point, tile: analysis.pointerTile)
        guard let point else {
            probe.probe(nil, x: nil, y: nil)
            return
        }
        probe.probe(document, x: Int(point.x.rounded(.down)), y: Int(point.y.rounded(.down)))
    }

    /// The window became key: agents address the frontmost document.
    func becameKey() {
        if let doc = document { viewer.frontmost = doc.id }
    }
}
