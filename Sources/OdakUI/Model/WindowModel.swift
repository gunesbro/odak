import Foundation
import Combine
import CoreGraphics
import LIFKit
import LIFRender
import OdakCore

/// Inspector tabs; Task 9b fills them.
public enum InspectorTab: String, CaseIterable, Sendable {
    case channels, info, export
}

/// Why a file could not be opened (the view words it).
public enum OpenFailure: Equatable, Sendable {
    case notALIF
    case other(String)
}

/// Per-window view state: the window's document, its rendered image, sidebar selection and history.
/// State only; opening, rendering, thumbnails and the pixel readout run off the main actor.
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
    /// The latest delivered render of the current view; released when the window closes.
    @Published public private(set) var image: CGImage?
    /// Shown when a render has taken longer than `pillDelay` (never a modal spinner).
    @Published public private(set) var isRenderingSlowly = false
    @Published public private(set) var renderError: String?
    /// Sidebar selection (⌘/⇧-click for several). One selected series is shown in the canvas.
    @Published public private(set) var selection: Set<Int> = []
    @Published public var searchText = ""
    @Published public var showInspector = false
    @Published public var inspectorTab: InspectorTab = .channels
    @Published public var showExportSheet = false
    @Published public private(set) var canvasHasFocus = false
    @Published public private(set) var backStack: [Int] = []
    @Published public private(set) var forwardStack: [Int] = []
    @Published public private(set) var fileBytes: Int64?

    public let viewport = ViewportModel()
    public let probe = PixelProbe()
    public let viewer: ViewerState
    public let recents: RecentFiles

    static let pillDelay: Duration = .milliseconds(150)
    static let historyLimit = 50

    private var observation: AnyCancellable?
    private var renderInFlight = false
    private var requestedRevision: UInt64?
    private var pillTask: Task<Void, Never>?

    public init(viewer: ViewerState = .shared, recents: RecentFiles = .shared) {
        self.viewer = viewer
        self.recents = recents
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
            let doc = try await viewer.open(url: url)
            attach(doc)
            phase = .open
            let bytes = await Task.detached(priority: .utility) { () -> Int64? in
                (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            }.value
            fileBytes = bytes
            recents.note(RecentFile(path: url.path, seriesCount: doc.file.series.count, bytes: bytes ?? 0,
                                    opened: Date()))
        } catch let error as LIFError where error == .notALIF {
            phase = .failed(url, .notALIF)
        } catch {
            phase = .failed(url, .other(String(describing: error)))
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
        image = nil
        selection = []
        backStack = []
        forwardStack = []
        fileBytes = nil
        isRenderingSlowly = false
        renderError = nil
        let doc = document
        document = nil
        phase = .empty
        if let doc { await viewer.close(doc.id) }
    }

    /// Clears a failed open so the empty state shows again.
    public func dismissFailure() {
        if case .failed = phase { phase = .empty }
    }

    private func attach(_ doc: OpenDocument) {
        document = doc
        thumbnails = ThumbnailStore(file: doc.file)
        selection = [doc.selectedSeries]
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
        renderInFlight = true
        requestedRevision = doc.revision
        pillTask?.cancel()
        pillTask = Task { [weak self] in
            try? await Task.sleep(for: Self.pillDelay)
            guard !Task.isCancelled, let self, self.renderInFlight else { return }
            self.isRenderingSlowly = true
        }
        Task { [weak self] in
            let result = await doc.requestRender(scale: 1)
            guard let self, self.document === doc else { return }
            self.renderInFlight = false
            if let result {
                self.image = result.image
                self.viewport.setImageSize(CGSize(width: result.image.width, height: result.image.height))
            }
            self.renderError = doc.lastRenderError
            if doc.revision != self.requestedRevision {
                self.scheduleRender()
            } else {
                self.pillTask?.cancel()
                self.isRenderingSlowly = false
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
        guard let doc = document, doc.seriesInfo.depth > 1 else { return }
        doc.setProjection(doc.projection == .max ? .none : .max)
    }

    public func toggleChannel(_ c: Int) {
        guard let doc = document, doc.currentSettings.indices.contains(c) else { return }
        try? doc.setChannel(c, visible: !doc.currentSettings[c].visible)
    }

    public func showMetadata() {
        inspectorTab = .info
        showInspector = true
    }

    // MARK: Canvas

    func canvasFocusChanged(_ focused: Bool) {
        if canvasHasFocus != focused { canvasHasFocus = focused }
    }

    /// The pointer moved over image pixel (x, y), or left the image (nil).
    func pointerMoved(toImagePixel point: CGPoint?) {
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
