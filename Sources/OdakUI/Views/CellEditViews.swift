import SwiftUI
import AppKit
import OdakCore

// v1.1 Task D2: the cell editing chrome over the canvas (CellEditing board): the selected cells and handles, the
// split line, the tool palette under the legend, the "Editing cells" banner with Done, the split hint at the
// pointer, the undo toast; and the Delete / Merge / Split Cell menu items.

extension WindowModel {
    /// Edit Cells (the Analyze tab's button, the menu, ⌘K; "Click to Outline" and "Draw" choose their tool).
    func beginCellEditing(_ tool: CellEditModel.Tool? = nil) {
        analysis.editing.begin(tool: tool)
    }
}

/// The selected cells (accent outline, tinted, accent number) and, while editing, the selected cell's handles, the
/// split line and the outline being drawn. Observes the edit model, its sketch, the overlay state and the viewport.
struct CellEditLayer: View {
    @ObservedObject var editing: CellEditModel
    @ObservedObject var sketch: CellEditSketch
    @ObservedObject var state: AnalysisOverlayState
    @ObservedObject var viewport: ViewportModel
    let tileCount: Int?
    var splitEmpty = false
    let imageSize: CGSize

    var body: some View {
        if !splitEmpty, state.visible, state.placement == .shown || editing.isActive,
           !editing.selection.isEmpty || !sketch.stroke.isEmpty {
            let t = viewport.transform
            let data = state.data
            let selected = data.map { d in editing.selection.compactMap { id in d.cells.firstIndex { $0.id == id } } } ?? []
            let handles = editing.isActive ? sketch.handles : []
            let dragging = sketch.dragging
            let stroke = sketch.stroke
            let cursor = editing.tool == .split ? sketch.cursor : nil
            let closed = editing.tool == .draw
            let tiles = tileCount
            let imageSize = imageSize
            Canvas { context, size in
                let frames = AnalysisOverlayGeometry.tileFrames(tileCount: tiles, splitEmpty: false, size: size,
                                                                imageSize: imageSize)
                guard let tileSize = frames.first?.size else { return }
                let toView = AnalysisOverlayGeometry.transform(t, view: tileSize)
                for frame in frames where frame.width >= 1 && frame.height >= 1 {
                    var tile = context
                    tile.clip(to: Path(frame))
                    tile.translateBy(x: frame.minX, y: frame.minY)
                    if let data {
                        for index in selected {
                            var shape = Path(data.outlines[index]).applying(toView)
                            if dragging != nil, handles.count >= 3 {
                                shape = Path { $0.addLines(handles.map { $0.applying(toView) }); $0.closeSubpath() }
                            }
                            tile.fill(shape, with: .color(Color.accentColor.opacity(0.1)), style: FillStyle(eoFill: true))
                            tile.stroke(shape, with: .color(.accentColor), lineWidth: 2.4)
                            let cell = data.cells[index]
                            if AnalysisOverlayGeometry.showsLabel(cell, scale: t.scale) {
                                let center = cell.label.applying(toView)
                                let pill = Path(roundedRect: AnalysisOverlayGeometry.labelPill(cell.id, center: center),
                                                cornerRadius: 8.5)
                                tile.fill(pill, with: .color(.accentColor))
                                tile.stroke(pill, with: .color(.white.opacity(0.55)), lineWidth: 0.8)
                                tile.draw(Text(verbatim: "\(cell.id)").font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.white), at: center, anchor: .center)
                            }
                        }
                    }
                    for (i, h) in handles.enumerated() {
                        let p = h.applying(toView)
                        let side: CGFloat = i == dragging ? 9 : 7
                        let box = Path(CGRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side))
                        tile.fill(box, with: .color(.white))
                        tile.stroke(box, with: .color(.accentColor), lineWidth: 1.2)
                    }
                    if !stroke.isEmpty {
                        var line = Path()
                        line.addLines((stroke + (cursor.map { [$0] } ?? [])).map { $0.applying(toView) })
                        if closed { line.closeSubpath() }
                        tile.stroke(line, with: .color(.black.opacity(0.55)), lineWidth: 4)
                        tile.stroke(line, with: .color(.white), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        if !closed {
                            let s = stroke[0].applying(toView)
                            let dot = Path(ellipseIn: CGRect(x: s.x - 4, y: s.y - 4, width: 8, height: 8))
                            tile.fill(dot, with: .color(.white))
                            tile.stroke(dot, with: .color(.black), lineWidth: 1)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// The tool palette (under the legend while editing): Select V, Add Cell by Click C, Draw Cell Outline D, Split L |
/// Merge Selected Cells, Delete Cell ⌫.
struct CellEditTools: View {
    @ObservedObject var editing: CellEditModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        if editing.isActive {
            VStack(spacing: 2) {
                tool(.select, l10n["Select (V)"])
                tool(.add, l10n["Add Cell by Click (C)"])
                tool(.draw, l10n["Draw Cell Outline (D)"])
                tool(.split, l10n["Split Cell — draw a line (L)"])
                Rectangle().fill(.white.opacity(0.18)).frame(width: 22, height: 1).padding(.vertical, 3)
                button(.merge, l10n["Merge Selected Cells"], pressed: false, enabled: editing.selection.count >= 2) {
                    editing.mergeSelected()
                }
                button(.delete, l10n["Delete Cell (⌫)"], pressed: false, enabled: !editing.selection.isEmpty) {
                    editing.deleteSelected()
                }
            }
            .padding(4)
            .canvasChrome()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l10n["Cell editing tools"])
        }
    }

    private func tool(_ tool: CellEditModel.Tool, _ title: String) -> some View {
        let glyph: CellToolGlyph.Kind
        switch tool {
        case .select: glyph = .select
        case .add: glyph = .add
        case .draw: glyph = .draw
        case .split: glyph = .split
        }
        return button(glyph, title, pressed: editing.tool == tool, enabled: true) { editing.setTool(tool) }
    }

    private func button(_ glyph: CellToolGlyph.Kind, _ title: String, pressed: Bool, enabled: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CellToolGlyph(kind: glyph)
                .frame(width: 30, height: 30)
                .foregroundStyle(pressed ? Color.white : Color(white: 0.93).opacity(enabled ? 1 : 0.4))
                .background(RoundedRectangle(cornerRadius: 6).fill(pressed ? Color.accentColor : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(pressed ? [.isButton, .isSelected] : .isButton)
    }
}

/// The board's tool glyphs (16-unit box, 1.4 stroke).
struct CellToolGlyph: View {
    enum Kind { case select, add, draw, split, merge, delete }
    let kind: Kind

    var body: some View {
        let kind = kind
        Canvas { context, size in
            let origin = CGPoint(x: (size.width - 16) / 2, y: (size.height - 16) / 2)
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x, y: origin.y + y) }
            var path = Path()
            var dashed = Path()
            switch kind {
            case .select:
                path.addLines([p(4, 2.5), p(4, 12.7), p(6.7, 10.2), p(8.6, 14.1), p(10.3, 13.3), p(8.4, 9.5), p(12, 9.2)])
                path.closeSubpath()
            case .add:
                dashed.addEllipse(in: CGRect(origin: p(2.4, 2.4), size: CGSize(width: 9.2, height: 9.2)))
                path.move(to: p(12.4, 9.6)); path.addLine(to: p(12.4, 14.6))
                path.move(to: p(9.9, 12.1)); path.addLine(to: p(14.9, 12.1))
            case .draw:
                path.move(to: p(2.5, 12))
                path.addCurve(to: p(7.1, 8.8), control1: p(4.1, 9.4), control2: p(5.5, 11))
                path.addCurve(to: p(9.5, 3.5), control1: p(8.5, 6.9), control2: p(7.5, 5))
                path.addLines([p(10.6, 2.2), p(13.2, 4.8), p(11.8, 6.2), p(9.2, 3.6)])
                path.closeSubpath()
            case .split:
                path.move(to: p(8, 2.2))
                path.addCurve(to: p(13.8, 8), control1: p(11.4, 2.2), control2: p(13.8, 4.7))
                path.addCurve(to: p(8, 13.8), control1: p(13.8, 11.3), control2: p(11.4, 13.8))
                path.addCurve(to: p(2.2, 8), control1: p(4.6, 13.8), control2: p(2.2, 11.4))
                dashed.move(to: p(2, 14)); dashed.addLine(to: p(14, 2))
            case .merge:
                path.addEllipse(in: CGRect(origin: p(2.1, 4.1), size: CGSize(width: 7.8, height: 7.8)))
                path.addEllipse(in: CGRect(origin: p(6.1, 4.1), size: CGSize(width: 7.8, height: 7.8)))
            case .delete:
                path.move(to: p(3, 4.5)); path.addLine(to: p(13, 4.5))
                path.addLines([p(6.5, 4.5), p(6.5, 3), p(9.5, 3), p(9.5, 4.5)])
                path.addLines([p(4.4, 4.5), p(5.1, 13.7), p(10.9, 13.7), p(11.6, 4.5)])
            }
            let style = StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
            context.stroke(path, with: .foreground, style: style)
            context.stroke(dashed, with: .foreground, style: StrokeStyle(lineWidth: 1.4, dash: [2.2, 1.6]))
        }
        .accessibilityHidden(true)
    }
}

/// "Editing cells · Counts update as you edit · Done ↩" (top centre), the split hint at the pointer, and the undo
/// toast (bottom centre).
struct CellEditHUD: View {
    @ObservedObject var editing: CellEditModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(spacing: 0) {
            if editing.isActive {
                HStack(spacing: 10) {
                    Text(l10n["Editing cells"]).fontWeight(.semibold)
                    Text(l10n["Counts update as you edit"]).foregroundStyle(Color(white: 0.71))
                    if editing.pending > 0 { ProgressView().controlSize(.mini) }
                    Button { editing.end() } label: {
                        HStack(spacing: 6) {
                            Text(l10n["Done (editing cells)"])
                            KeyCap("↩")
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .foregroundStyle(.white)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(l10n["Leave cell editing (↩)"])
                }
                .font(.system(size: 12))
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .frame(height: 32)
                .canvasChrome()
                .padding(.top, 12)
                .accessibilityElement(children: .contain)
            }
            Spacer(minLength: 0)
            if let toast = editing.toast {
                CellEditToastView(editing: editing, toast: toast).padding(.bottom, 56)
            }
        }
    }
}

private struct CellEditToastView: View {
    let editing: CellEditModel
    let toast: CellEditToast
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 12) {
            CellToolGlyph(kind: CellEditText.glyph(toast.message)).frame(width: 16, height: 16).scaleEffect(14 / 16)
            Text(CellEditText.message(toast.message, l10n: l10n))
            if let undo = toast.undo, editing.canUndoToast {
                Button { editing.undoToast() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .medium))
                        Text(UndoTitles.undo(undo, l10n: l10n))
                        KeyCap("⌘Z")
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.14)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Button { editing.dismissToast() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 22, height: 26)
                }
                .buttonStyle(.plain)
                .help(l10n["Dismiss"])
                .accessibilityLabel(l10n["Dismiss"])
            }
        }
        .font(.system(size: 12))
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .canvasChrome()
        .shadow(color: .black.opacity(0.4), radius: 12, y: 8)
        .accessibilityElement(children: .contain)
    }
}

/// "Click outside the cell to finish · Esc cancels" next to the pointer while a split line is drawn.
struct CellSplitHint: View {
    @ObservedObject var sketch: CellEditSketch
    @ObservedObject var viewport: ViewportModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        GeometryReader { geometry in
            if !sketch.stroke.isEmpty, let q = sketch.cursor {
                let p = q.applying(AnalysisOverlayGeometry.transform(viewport.transform, view: geometry.size))
                HStack(spacing: 8) {
                    Text(l10n["Click outside the cell to finish · Esc cancels"])
                    KeyCap("Esc")
                }
                .font(.system(size: 11))
                .padding(.horizontal, 9)
                .frame(height: 24)
                .fixedSize()
                .canvasChrome()
                .offset(x: min(p.x + 16, geometry.size.width - 320), y: min(p.y + 8, geometry.size.height - 30))
            }
        }
        .allowsHitTesting(false)
    }
}

/// The edit overlay over the canvas: layer, HUD and split hint (one `overlay` in the viewport).
struct CellEditOverlay: View {
    let model: AnalysisModel
    let viewport: ViewportModel
    let tileCount: Int?
    var splitEmpty = false
    let imageSize: CGSize

    var body: some View {
        ZStack {
            CellEditLayer(editing: model.editing, sketch: model.editing.sketch, state: model.overlay, viewport: viewport,
                          tileCount: tileCount, splitEmpty: splitEmpty, imageSize: imageSize)
            if tileCount == nil { CellSplitHint(sketch: model.editing.sketch, viewport: viewport) }
            CellEditHUD(editing: model.editing)
        }
    }
}

/// Toast and inspector wording.
enum CellEditText {
    static func message(_ m: CellEditToast.Message, l10n: L10n) -> String {
        switch m {
        case .deleted(let ids):
            return ids.count == 1 ? l10n.format("Deleted Cell %lld", ids[0]) : l10n.format("Deleted %lld cells", ids.count)
        case let .merged(count, into):
            return l10n.format("Merged %lld cells into Cell %lld", count, into)
        case let .split(id, pieces):
            return l10n.format("Split Cell %lld into %lld cells", id, pieces)
        case .added(let id):
            return l10n.format("Added Cell %lld", id)
        case .outline(let id):
            return l10n.format("Edited the outline of Cell %lld", id)
        case .unchanged(let action):
            return action == .splitCell ? l10n["The line didn’t separate the cell"] : l10n["Nothing changed"]
        case .failed(let error):
            switch error {
            case .noCellAtPoint: return l10n["No cell found here — try Draw (D)"]
            case .emptyOutline: return l10n["The outline is empty or covered by other cells"]
            default: return AnalysisText.errorMessage(error, l10n: l10n)
            }
        case .failedText(let text):
            return l10n.format("The edit failed: %@", text)
        }
    }

    static func glyph(_ m: CellEditToast.Message) -> CellToolGlyph.Kind {
        switch m {
        case .deleted: return .delete
        case .merged: return .merge
        case .split: return .split
        case .added: return .add
        case .outline, .unchanged, .failed, .failedText: return .select
        }
    }

    /// "1 cell deleted, 1 outline edited by hand — noted in Methods".
    static func editedNote(_ e: EditSummary, l10n: L10n) -> String {
        var parts: [String] = []
        if e.deleted > 0 { parts.append(e.deleted == 1 ? l10n["1 cell deleted"] : l10n.format("%lld cells deleted", e.deleted)) }
        if e.merged > 0 { parts.append(e.merged == 1 ? l10n["1 merge"] : l10n.format("%lld merges", e.merged)) }
        if e.split > 0 { parts.append(e.split == 1 ? l10n["1 split"] : l10n.format("%lld splits", e.split)) }
        if e.added > 0 { parts.append(e.added == 1 ? l10n["1 cell added"] : l10n.format("%lld cells added", e.added)) }
        if e.outlinesEdited > 0 {
            parts.append(e.outlinesEdited == 1 ? l10n["1 outline edited"]
                                               : l10n.format("%lld outlines edited", e.outlinesEdited))
        }
        return l10n.format("%@ by hand — noted in Methods", parts.joined(separator: ", "))
    }

    /// "Cell 6 selected · 556 µm²", "3 cells selected".
    static func selection(_ cells: [OverlayCell], l10n: L10n) -> String? {
        guard let first = cells.first else { return nil }
        if cells.count > 1 { return l10n.format("%lld cells selected", cells.count) }
        return l10n.format("Cell %lld selected · %@", first.id, AnalysisText.area(first.areaMicrons2, l10n: l10n))
    }
}

/// The LAST RUN header's right side: the selection while cells are selected, else the run's time and slice.
struct LastRunCaption: View {
    @ObservedObject var editing: CellEditModel
    let fallback: String
    @Environment(\.l10n) private var l10n

    var body: some View {
        Text(CellEditText.selection(editing.selectedCells, l10n: l10n) ?? fallback).analyzeCaption()
    }
}

/// Analyze ▸ Delete Cell (⌫ while editing on the image), Merge Cells, Split Cell.
struct CellEditMenuItems: View {
    let l10n: L10n
    let window: WindowModel?
    @ObservedObject var menu: CellEditMenuState
    let enabled: Bool
    let canvasHasFocus: Bool

    var body: some View {
        let editing = window?.analysis.editing
        Button(AppCommands.title(AnalysisCommandID.deleteCell, l10n)) { editing?.deleteSelected() }
            .keyboardShortcut(canvasHasFocus && menu.editing && menu.selected > 0 ? KeyboardShortcut(.delete, modifiers: []) : nil)
            .disabled(!enabled || menu.selected == 0)
        Button(AppCommands.title(AnalysisCommandID.mergeCells, l10n)) { editing?.mergeSelected() }
            .disabled(!enabled || menu.selected < 2)
        Button(AppCommands.title(AnalysisCommandID.splitCell, l10n)) { editing?.beginSplit() }
            .disabled(!enabled || menu.selected != 1)
    }
}

extension AppCommands {
    /// Delete Cell needs a selected cell, Merge Cells two, Split Cell exactly one; never in a max projection.
    @MainActor
    static func cellEditIsAvailable(_ id: String, _ target: (any CommandWindow)?) -> Bool {
        guard let window = (target as? UICommandTarget)?.window ?? (target as? WindowModel),
              let doc = window.document, !(doc.projection == .max && doc.seriesInfo.depth > 1) else { return false }
        let selected = window.analysis.editing.selection.count
        switch id {
        case AnalysisCommandID.deleteCell: return selected > 0
        case AnalysisCommandID.mergeCells: return selected >= 2
        case AnalysisCommandID.splitCell: return selected == 1
        default: return false
        }
    }
}
