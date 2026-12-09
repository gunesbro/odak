import Foundation
import AppKit
import Combine
import CoreGraphics
import LIFAnalysis
import OdakCore

// v1.1 Task D2: cell editing on the image (CellEditing board). Select (V), add by click (C), draw an outline (D),
// split along a drawn line (L), merge and delete the selection (⌫), drag a selected cell's handles to redraw its
// outline. Every edit goes through `OpenDocument.editCells` (off the main actor, recounts only the touched cells, one
// named undo step, saved in the sidecar) and shows a toast with its Undo button.

/// The line or outline being drawn and the selected cell's handles: observed only by the edit layer and the split
/// hint, so pointer moves never re-evaluate the tool palette, the banner or the inspector.
@MainActor
final class CellEditSketch: ObservableObject {
    /// The split line's points or the drawn outline so far (image coordinates).
    @Published var stroke: [CGPoint] = []
    /// The pointer while a split line is in progress (its rubber band).
    @Published var cursor: CGPoint?
    /// The selected cell's handles while editing (image coordinates); the dragged one follows the pointer.
    @Published var handles: [CGPoint] = []
    @Published var dragging: Int?
}

/// What the Analyze menu needs for Delete / Merge / Split Cell.
@MainActor
final class CellEditMenuState: ObservableObject {
    @Published var selected = 0
    @Published var editing = false
}

/// The message after an edit (worded by the view in the UI language), with the undo step it can revert.
struct CellEditToast: Equatable, Identifiable {
    enum Message: Equatable {
        case deleted([Int])
        case merged(count: Int, into: Int)
        case split(Int, pieces: Int)
        case added(Int)
        case outline(Int)
        /// The edit changed nothing (a line that separated nothing).
        case unchanged(UndoAction)
        case failed(AnalysisError)
        case failedText(String)
    }

    let id = UUID()
    let message: Message
    /// The step the Undo button reverts (nil: no button).
    let undo: UndoAction?
    /// The document's analysis revision right after the edit: Undo only while nothing else changed since.
    let revision: UInt64
}

@MainActor
final class CellEditModel: ObservableObject, CanvasEditing {
    enum Tool: CaseIterable, Sendable {
        case select, add, draw, split

        /// The key that chooses the tool while editing.
        var key: String {
            switch self {
            case .select: return "v"
            case .add: return "c"
            case .draw: return "d"
            case .split: return "l"
            }
        }
    }

    @Published private(set) var isActive = false
    @Published private(set) var tool: Tool = .select
    /// Selected cell ids, in the order they were selected.
    @Published private(set) var selection: [Int] = []
    /// Edits sent and not finished yet.
    @Published private(set) var pending = 0
    @Published private(set) var toast: CellEditToast?

    let sketch = CellEditSketch()
    let menu = CellEditMenuState()
    weak var analysis: AnalysisModel?
    /// How long a toast stays (tests shorten it).
    var toastDuration: Duration = .seconds(6)

    /// Handles are grabbed within this many points.
    static let grabRadius: CGFloat = 7
    /// A selected cell's outline gets at most this many handles.
    static let maxHandles = CellEditGeometry.maxHandles

    private var subscriptions: Set<AnyCancellable> = []
    private var toastTask: Task<Void, Never>?
    /// The cell a split line cuts (the selected one, else the first cell the line meets).
    private var splitTarget: Int?
    /// Where the current press started (image coordinates): the Add tool ignores a press that was dragged.
    private var pressPoint: CGPoint?
    /// The series this model last saw on screen (its selection belongs to it).
    private(set) var series: Int?

    var document: OpenDocument? { analysis?.document }

    // MARK: Document

    func attach(_ analysis: AnalysisModel, document doc: OpenDocument) {
        detach()
        self.analysis = analysis
        series = doc.selectedSeries
        doc.$analyses.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        doc.$selectedSeries.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        doc.$z.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        doc.$projection.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        analysis.overlay.$data.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
    }

    func detach() {
        subscriptions.removeAll()
        end()
        setSelection([])
        toastTask?.cancel()
        toast = nil
        series = nil
    }

    nonisolated private func scheduleRefresh() {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    /// Keeps the selection to cells that exist, leaves edit mode when the analysed slice is no longer on screen,
    /// and places the selected cell's handles on its new outline.
    func refresh() {
        guard let doc = document else { return }
        if series != doc.selectedSeries {
            series = doc.selectedSeries
            end()
            setSelection([])
            // A Reveal in Viewer waiting for this switch selects its cell now (if the overlay is ready).
            analysis?.applyPendingReveal()
            return
        }
        // From the document itself: the overlay's placement may not have caught up yet.
        switch AnalysisModel.placement(doc) {
        case .otherSlice, .maxProjection: end()
        case .none, .shown: break
        }
        let ids = Set(doc.analysis(for: doc.selectedSeries)?.cells.map(\.id) ?? [])
        let kept = selection.filter { ids.contains($0) }
        if kept != selection { setSelection(kept) } else { placeHandles() }
    }

    // MARK: Mode and tools

    /// Edit Cells: shows the overlay and the tools. On another slice than the analysed one it goes to that slice;
    /// never in a max projection or with several series selected. Without cells yet it starts with Add.
    func begin(tool chosen: Tool? = nil) {
        guard let analysis, let doc = document, let window = analysis.window, !window.isMultiSelect,
              !(doc.projection == .max && doc.seriesInfo.depth > 1) else { return }
        if case .otherSlice(let z) = AnalysisModel.placement(doc) { window.setZ(z) }
        analysis.overlay.visible = true
        analysis.overlay.classes.insert(.cells)
        if !isActive {
            isActive = true
            analysis.overlay.editing = true
            menu.editing = true
        }
        let empty = doc.analysis(for: doc.selectedSeries)?.cells.isEmpty ?? true
        setTool(chosen ?? (empty ? .add : tool))
        placeHandles()
    }

    /// Done (↩): leaves edit mode (the selection stays).
    func end() {
        cancelStroke()
        guard isActive else { return }
        isActive = false
        tool = .select
        analysis?.overlay.editing = false
        menu.editing = false
        placeHandles()
    }

    func setTool(_ new: Tool) {
        cancelStroke()
        if tool != new { tool = new }
    }

    /// Esc: drops the line or outline in progress and a dragged handle.
    func cancelStroke() {
        if !sketch.stroke.isEmpty { sketch.stroke = [] }
        if sketch.cursor != nil { sketch.cursor = nil }
        splitTarget = nil
        if sketch.dragging != nil {
            sketch.dragging = nil
            placeHandles()
        }
    }

    // MARK: Selection

    func setSelection(_ ids: [Int]) {
        if selection != ids { selection = ids }
        if menu.selected != ids.count { menu.selected = ids.count }
        placeHandles()
    }

    /// Selects the cell under `q` (with ⇧ or ⌘: adds it, or removes it when selected); empty space clears.
    func select(at q: CGPoint, extend: Bool) {
        guard let id = cellID(at: q) else {
            if !extend { setSelection([]) }
            return
        }
        if extend {
            setSelection(selection.contains(id) ? selection.filter { $0 != id } : selection + [id])
        } else {
            setSelection([id])
        }
    }

    /// The overlay cells (with area and counts) of the selection, in selection order.
    var selectedCells: [OverlayCell] {
        guard let data = analysis?.overlay.data else { return [] }
        return selection.compactMap { id in data.cells.first { $0.id == id } }
    }

    private func cellID(at q: CGPoint) -> Int? {
        guard let data = analysis?.overlay.data, let index = data.cellIndex(at: q) else { return nil }
        return data.cells[index].id
    }

    /// The handles of the one selected cell while editing (none otherwise).
    private func placeHandles() {
        var handles: [CGPoint] = []
        if isActive, selection.count == 1, let data = analysis?.overlay.data,
           let index = data.cells.firstIndex(where: { $0.id == selection[0] }) {
            handles = data.geometry.shapes[index].handles
        }
        if sketch.dragging != nil { sketch.dragging = nil }
        if sketch.handles != handles { sketch.handles = handles }
    }

    // MARK: Edits

    /// The selection is updated as the edit is sent, so a second ⌫ before it finishes cannot repeat it.
    func deleteSelected() {
        guard !selection.isEmpty else { return }
        let ids = Set(selection)
        setSelection([])
        run(.delete(ids))
    }

    func mergeSelected() {
        guard selection.count >= 2, let keep = selection.min() else { return }
        let ids = Set(selection)
        setSelection([keep])
        run(.merge(ids))
    }

    /// Split Cell: the split tool, for the selected cell.
    func beginSplit() { begin(tool: .split) }

    /// Sends `op` to the document (edits queue there, one after another) and reports the outcome in the toast.
    func run(_ op: CellEditOp) {
        guard let doc = document, let analysis else { return }
        let series = doc.selectedSeries
        let before = doc.analysis(for: series)
        let preset = analysis.preset
        pending += 1
        Task { @MainActor [weak self] in
            var toast: CellEditToast?
            do {
                let after = try await doc.editCells(op, series: series, preset: preset)
                toast = self?.finished(op, before: before, after: after, revision: doc.analysisRevision)
            } catch is CancellationError {
            } catch let error as AnalysisError {
                toast = CellEditToast(message: .failed(error), undo: nil, revision: 0)
            } catch {
                toast = CellEditToast(message: .failedText(error.localizedDescription), undo: nil, revision: 0)
            }
            guard let self else { return }
            self.pending -= 1
            if let toast { self.show(toast) }
        }
    }

    /// The new selection and the toast after `op` turned `before` into `after`.
    private func finished(_ op: CellEditOp, before: SeriesAnalysis?, after: SeriesAnalysis,
                          revision: UInt64) -> CellEditToast {
        let old = Set(before?.cells.map(\.id) ?? [])
        let added = after.cells.map(\.id).filter { !old.contains($0) }
        if before == after { return CellEditToast(message: .unchanged(op.undoAction), undo: nil, revision: revision) }
        let message: CellEditToast.Message
        switch op {
        case .delete(let ids):
            setSelection([])
            message = .deleted(ids.sorted())
        case .merge(let ids):
            let kept = ids.min() ?? 0
            setSelection([kept])
            message = .merged(count: ids.count, into: kept)
        case .split(let id, _):
            setSelection([id])
            message = .split(id, pieces: added.count + 1)
        case .addByClick, .addOutline:
            if let id = added.first { setSelection([id]) }
            message = .added(added.first ?? 0)
        case .redraw(let id, _), .reshape(let id, _, _):
            message = .outline(id)
        }
        return CellEditToast(message: message, undo: op.undoAction, revision: revision)
    }

    func show(_ toast: CellEditToast) {
        self.toast = toast
        toastTask?.cancel()
        let duration = toastDuration
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.toast?.id == toast.id else { return }
            self.toast = nil
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        toast = nil
    }

    /// The toast's Undo works while its edit is still the document's last change.
    var canUndoToast: Bool {
        guard let toast, let undo = toast.undo, let doc = document else { return false }
        return doc.analysisRevision == toast.revision && doc.undoAction == undo
    }

    func undoToast() {
        guard canUndoToast, let doc = document else { return }
        doc.undo()
        dismissToast()
    }

    // MARK: Pointer and keys (CanvasEditing)

    func canvasPointer(_ phase: CanvasPointerPhase, at q: CGPoint, clickCount: Int,
                       modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let analysis else { return false }
        let extend = !modifiers.intersection([.shift, .command]).isEmpty
        guard isActive else {
            // Viewing: click selects, double-click on a cell starts editing it.
            guard analysis.overlay.isShown else { return false }
            if phase == .click, clickCount == 1 { select(at: q, extend: extend) }
            // In split view a double-click keeps opening the tile (Track B); editing starts from the menu or tab.
            if phase == .down, clickCount == 2, !isSplitView, let id = cellID(at: q) {
                setSelection([id])
                begin(tool: .select)
                return true
            }
            return false
        }
        switch analysis.overlay.placement {
        case .shown, .none: break
        case .otherSlice, .maxProjection: return false
        }
        // In split view a double-click off the cells still opens the tile; only a split line in progress keeps it.
        if phase == .down, clickCount >= 2, isSplitView, cellID(at: q) == nil,
           !(tool == .split && !sketch.stroke.isEmpty) {
            return false
        }
        if phase == .down { pressPoint = q }
        switch tool {
        case .select: return selectTool(phase, q, clickCount: clickCount, extend: extend)
        case .add:
            // A press dragged more than 3 points is not a click.
            let dragged = pressPoint.map { distance($0, q) * scale > 3 } ?? false
            if phase == .up, !dragged, let doc = document, q.x >= 0, q.y >= 0,
               q.x < CGFloat(doc.seriesInfo.width), q.y < CGFloat(doc.seriesInfo.height) {
                run(.addByClick(x: Int(q.x.rounded(.down)), y: Int(q.y.rounded(.down))))
            }
            return phase == .down
        case .draw: return drawTool(phase, q)
        case .split: return splitTool(phase, q, clickCount: clickCount)
        }
    }

    private var scale: CGFloat { max(analysis?.window?.viewport.transform.scale ?? 1, 1e-6) }

    private var isSplitView: Bool { document?.viewMode == .split }

    private func selectTool(_ phase: CanvasPointerPhase, _ q: CGPoint, clickCount: Int, extend: Bool) -> Bool {
        switch phase {
        case .down:
            let radius = Self.grabRadius / scale
            if let index = sketch.handles.indices.min(by: { distance(sketch.handles[$0], q) < distance(sketch.handles[$1], q) }),
               distance(sketch.handles[index], q) <= radius {
                sketch.dragging = index
                return true
            }
            // A double-click on a cell selects it (and is not the canvas's zoom or tile gesture).
            if clickCount >= 2, let id = cellID(at: q) {
                setSelection([id])
                return true
            }
            return false
        case .drag:
            if let index = sketch.dragging, sketch.handles.indices.contains(index) { sketch.handles[index] = q }
            return true
        case .up:
            if sketch.dragging != nil, selection.count == 1, let data = analysis?.overlay.data,
               let index = data.cells.firstIndex(where: { $0.id == selection[0] }) {
                let original = data.geometry.shapes[index].handles
                let outline = sketch.handles
                sketch.dragging = nil
                if outline != original, outline.count >= 3, original.count >= 3 {
                    // Only the region between the handle polygon before and after the drag changes.
                    func points(_ p: [CGPoint]) -> [CellPoint] { p.map { CellPoint(x: Double($0.x), y: Double($0.y)) } }
                    run(.reshape(selection[0], from: points(original), to: points(outline)))
                }
            }
            return true
        case .click:
            select(at: q, extend: extend)
            return false
        case .move:
            return false
        }
    }

    private func drawTool(_ phase: CanvasPointerPhase, _ q: CGPoint) -> Bool {
        switch phase {
        case .down:
            sketch.stroke = [q]
            return true
        case .drag:
            // A point every 1.5 points on screen is plenty for an outline.
            if let last = sketch.stroke.last, distance(last, q) * scale >= 1.5 { sketch.stroke.append(q) }
            return true
        case .up:
            let points = sketch.stroke + [q]
            sketch.stroke = []
            if points.count >= 3, CellEditGeometry.area(points) * scale * scale >= 16 {
                run(.addOutline(points.map { CellPoint(x: Double($0.x), y: Double($0.y)) }))
            }
            return true
        case .move, .click:
            return false
        }
    }

    /// Clicks add points to the line; a click outside the cell being cut (or a double-click) finishes it.
    private func splitTool(_ phase: CanvasPointerPhase, _ q: CGPoint, clickCount: Int) -> Bool {
        switch phase {
        case .move:
            if !sketch.stroke.isEmpty { sketch.cursor = q }
            return false
        case .down:
            return true
        case .drag:
            if !sketch.stroke.isEmpty { sketch.cursor = q }
            return true
        case .up:
            let hit = cellID(at: q)
            if sketch.stroke.isEmpty {
                sketch.stroke = [q]
                sketch.cursor = q
                splitTarget = selection.count == 1 ? selection[0] : hit
                return true
            }
            if let last = sketch.stroke.last, distance(last, q) * scale < 2 {
                if clickCount >= 2 { finishSplit() }
                return true
            }
            sketch.stroke.append(q)
            if splitTarget == nil { splitTarget = hit ?? crossedCell(sketch.stroke) }
            if clickCount >= 2 || (sketch.stroke.count >= 2 && (splitTarget == nil || hit != splitTarget)) {
                finishSplit()
            }
            return true
        case .click:
            return false
        }
    }

    /// Cuts the target cell along the line drawn so far.
    func finishSplit() {
        let line = sketch.stroke
        // The selected cell only when the line crosses it; otherwise the first cell the line meets.
        var target = splitTarget
        if let id = target, !crosses(line, id) { target = nil }
        target = target ?? crossedCell(line)
        cancelStroke()
        guard line.count >= 2, let target else { return }
        run(.split(target, line: line.map { CellPoint(x: Double($0.x), y: Double($0.y)) }))
    }

    /// The first cell the polyline passes over (sampled every half pixel), or nil.
    private func crossedCell(_ line: [CGPoint]) -> Int? {
        var found: Int?
        sample(line) { id in
            found = id
            return true
        }
        return found
    }

    private func crosses(_ line: [CGPoint], _ target: Int) -> Bool {
        var hit = false
        sample(line) { id in
            hit = id == target
            return hit
        }
        return hit
    }

    /// Calls `visit` with the cell under every half-pixel step of the polyline until it returns true.
    private func sample(_ line: [CGPoint], _ visit: (Int) -> Bool) {
        for (a, b) in zip(line, line.dropFirst()) {
            let steps = max(1, Int((distance(a, b) * 2).rounded(.up)))
            for k in 0...steps {
                let t = CGFloat(k) / CGFloat(steps)
                if let id = cellID(at: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)), visit(id) { return }
            }
        }
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    func canvasKey(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad, .capsLock])
        guard flags.isEmpty else { return false }
        switch keyCode {
        case 51, 117:   // ⌫, ⌦ (while editing, as the board)
            guard !selection.isEmpty, isActive else { return false }
            deleteSelected()
            return true
        case 53:   // Esc
            guard isActive else { return false }
            if !sketch.stroke.isEmpty || sketch.dragging != nil { cancelStroke() } else { end() }
            return true
        case 36, 76:   // Return
            guard isActive else { return false }
            if tool == .split, sketch.stroke.count >= 2 { finishSplit() } else { end() }
            return true
        default:
            guard isActive, let tool = Tool.allCases.first(where: { $0.key == characters?.lowercased() }) else { return false }
            setTool(tool)
            return true
        }
    }

    var canvasCursor: NSCursor? {
        guard isActive else { return nil }
        switch tool {
        case .select: return nil
        case .add, .draw, .split: return .crosshair
        }
    }
}

/// Handle placement and polygon helpers (pure; tested).
enum CellEditGeometry {
    /// A selected cell's outline gets at most this many handles.
    static let maxHandles = 24

    /// The closed loops of a path of straight segments (outline paths), in order.
    static func loops(_ path: CGPath) -> [[CGPoint]] {
        var loops: [[CGPoint]] = []
        var current: [CGPoint] = []
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint:
                if !current.isEmpty { loops.append(current) }
                current = [e.points[0]]
            case .addLineToPoint:
                current.append(e.points[0])
            case .closeSubpath:
                if !current.isEmpty { loops.append(current) }
                current = []
            default:
                break
            }
        }
        if !current.isEmpty { loops.append(current) }
        return loops
    }

    /// Unsigned area of a closed polygon (shoelace).
    static func area(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        var sum: CGFloat = 0
        for (a, b) in zip(points, points.dropFirst() + [points[0]]) { sum += a.x * b.y - b.x * a.y }
        return abs(sum) / 2
    }

    /// The handles of a cell outline: its largest loop simplified (tolerance doubling from half a pixel) until at
    /// most `maximum` vertices remain.
    static func handles(_ outline: CGPath, maximum: Int) -> [CGPoint] {
        guard let loop = loops(outline).max(by: { area($0) < area($1) }), loop.count >= 3 else { return [] }
        var tolerance: CGFloat = 0.5
        var points = OverlayGeometry.simplify(loop, tolerance: tolerance)
        while points.count > maximum, tolerance < 1e6 {
            tolerance *= 2
            points = OverlayGeometry.simplify(loop, tolerance: tolerance)
        }
        return points
    }
}
