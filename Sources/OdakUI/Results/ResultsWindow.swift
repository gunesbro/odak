import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The results window (ResultsWindow board): the per-cell table of every analysed series of the open documents,
/// grouped by condition with collapsible series and summary rows, the chart and the condition summary on the
/// right, the methods/preset line at the bottom. Toolbar: scope, Copy, Methods ⓘ, Export CSV….
public struct ResultsWindow: View {
    @ObservedObject var center: ResultsCenter
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n

    public init(center: ResultsCenter = .shared) {
        self.center = center
        model = center.model
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.isEmpty {
                ResultsEmptyState()
            } else {
                HStack(spacing: 0) {
                    ResultsTableView(model: model)
                    Rectangle().fill(ResultsPalette.line).frame(width: 1)
                    ResultsSidebar(model: model)
                }
            }
            ResultsStatusBar(model: model, notice: center.notice)
        }
        .frame(minWidth: 900, minHeight: 480)
        .background(ResultsPalette.window)
        .navigationTitle(l10n["Results"])
        .toolbar { toolbar }
        .sheet(item: Binding(get: { center.methods.map(MethodsSheetItem.init) },
                             set: { if $0 == nil { center.methods = nil } })) { item in
            MethodsSheet(model: item.model) { center.methods = nil }.localized(l10n)
        }
        .onAppear { model.rebuildNow() }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(l10n["Results"]).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Picker(l10n["Scope"], selection: $model.scope) {
                    Text(l10n["All analysed series"]).tag(ResultsModel.Scope.all)
                    ForEach(model.analysedFiles, id: \.id) { file in
                        Text(file.name).tag(ResultsModel.Scope.document(file.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(model.isEmpty)
                .help(l10n["Which series the table, chart and export include"])
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                ResultsCenter.copy(model.tsv(l10n: l10n))
                center.show(notice: l10n["Table copied"])
            } label: {
                Label(l10n["Copy"], systemImage: "doc.on.doc").labelStyle(.titleAndIcon)
            }
            .help(l10n["Copy table as tab-separated text (⌘C)"])
            .disabled(model.isEmpty)
            Button {
                center.showMethodsSheet()
            } label: {
                Label(l10n["Methods"], systemImage: "info.circle").labelStyle(.iconOnly)
            }
            .help(l10n["Methods (how these numbers were made)"])
            .accessibilityLabel(l10n["Methods (how these numbers were made)"])
            .disabled(model.isEmpty)
            Button {
                center.exportCSV(l10n: l10n, parent: NSApp.keyWindow)
            } label: {
                Label(l10n["Export CSV…"], systemImage: "square.and.arrow.down").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .help(l10n["Export per-cell CSV with the methods header"])
            .disabled(model.isEmpty)
        }
    }

    private var subtitle: String {
        let files = model.fileCount
        let head: String
        if files == 1, let name = model.scopedSources.first?.item.file {
            head = name
        } else {
            head = l10n.format("%lld files", files)
        }
        return [head, l10n.format("%lld series", model.seriesCount), l10n.format("%lld cells", model.cellCount)]
            .joined(separator: " · ")
    }
}

private struct MethodsSheetItem: Identifiable {
    let model: MethodsModel
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}

// MARK: - Table

/// The board's column widths; Image takes what is left.
enum ResultsColumns {
    static let widths: [ResultsModel.Column: CGFloat] = [
        .image: 120, .series: 92, .slice: 38, .cell: 40, .area: 64, .yellow: 50, .red: 66, .black: 44, .total: 44,
        .ratio: 70, .condition: 124,
    ]
    static let gap: CGFloat = 8
    static let leading: CGFloat = 34
    static let trailing: CGFloat = 14

    static func isNumeric(_ c: ResultsModel.Column) -> Bool {
        ![.image, .series, .condition].contains(c)
    }
}

/// The lines in a lazy stack (only the rows on screen are built, so thousands of cells stay smooth). Keyboard:
/// ↑/↓ move, ←/→ collapse/expand (← on a cell goes to its series), Space toggles, Return reveals the row in the
/// viewer, ⌘C copies the selected rows (all rows when none is selected).
struct ResultsTableView: View {
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ResultsHeaderRow(model: model)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(model.lines) { line in
                            ResultsLineView(model: model, line: line, selected: model.selection.contains(line.id))
                                .id(line.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    let flags = NSApp.currentEvent?.modifierFlags ?? []
                                    model.click(line.id, command: flags.contains(.command), shift: flags.contains(.shift))
                                    focused = true
                                }
                                .simultaneousGesture(TapGesture(count: 2).onEnded { model.reveal(line.id) })
                                .contextMenu { contextMenu(line) }
                        }
                    }
                }
                .onChange(of: model.cursor) { _, cursor in
                    if let cursor, focused { proxy.scrollTo(cursor) }
                }
            }
        }
        .background(ResultsPalette.raised)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in move(direction) }
        .onKeyPress(.space) {
            guard let cursor = model.cursor else { return .ignored }
            model.toggleExpanded(cursor)
            return .handled
        }
        .onKeyPress(.return) {
            guard let cursor = model.cursor else { return .ignored }
            model.reveal(cursor)
            return .handled
        }
        .onCopyCommand {
            [NSItemProvider(object: model.tsv(l10n: l10n, onlySelected: !model.selection.isEmpty) as NSString)]
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n["Results"])
    }

    private func move(_ direction: MoveCommandDirection) {
        switch direction {
        case .up:
            model.moveSelection(by: -1)
        case .down:
            model.moveSelection(by: 1)
        case .left:
            model.collapseOrParent()
        case .right:
            if let cursor = model.cursor { model.setExpanded(cursor, true) }
        @unknown default:
            break
        }
    }

    @ViewBuilder
    private func contextMenu(_ line: ResultsModel.Line) -> some View {
        Button(l10n["Copy Row"]) {
            if !model.selection.contains(line.id) { model.click(line.id) }
            ResultsCenter.copy(model.tsv(l10n: l10n, onlySelected: true, header: false))
        }
        Button(l10n["Reveal in Viewer"]) { model.reveal(line.id) }
            .disabled({ if case .condition = line.id { return true }; return false }())
        Divider()
        Button(l10n["Export CSV…"]) { ResultsCenter.shared.exportCSV(l10n: l10n, parent: NSApp.keyWindow) }
    }
}

/// The column titles; a click sorts by that column (again: the other direction).
struct ResultsHeaderRow: View {
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: ResultsColumns.gap) {
            ForEach(ResultsModel.Column.allCases, id: \.self) { column in
                header(column)
            }
        }
        .padding(.leading, ResultsColumns.leading)
        .padding(.trailing, ResultsColumns.trailing)
        .frame(height: 28)
        .background(ResultsPalette.bar)
        .overlay(alignment: .bottom) { Rectangle().fill(ResultsPalette.line).frame(height: 1) }
    }

    private func header(_ column: ResultsModel.Column) -> some View {
        let numeric = ResultsColumns.isNumeric(column)
        let sorted = model.sort?.column == column ? model.sort : nil
        let title = ResultsModel.columnTitle(column, l10n)
        return Button { model.toggleSort(column) } label: {
            HStack(spacing: 4) {
                if numeric { Spacer(minLength: 0) }
                switch column {
                case .yellow: ResultsClassDot(kind: .yellow)
                case .red: ResultsClassDot(kind: .red)
                case .black: ResultsClassDot(kind: .black)
                default: EmptyView()
                }
                Text(title).lineLimit(2).multilineTextAlignment(numeric ? .trailing : .leading)
                    .minimumScaleFactor(0.85)
                if let sorted {
                    Image(systemName: sorted.ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
                if !numeric { Spacer(minLength: 0) }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(ColumnFrame(column: column))
        .accessibilityLabel(title)
        .accessibilityValue(sorted.map { $0.ascending ? l10n["Sorted ascending"] : l10n["Sorted descending"] } ?? "")
        .accessibilityHint(l10n["Sorts the table by this column"])
    }
}

/// A fixed column width (Image: flexible, at least its board width).
struct ColumnFrame: ViewModifier {
    let column: ResultsModel.Column

    func body(content: Content) -> some View {
        let width = ResultsColumns.widths[column] ?? 40
        let alignment: Alignment = ResultsColumns.isNumeric(column) ? .trailing : .leading
        if column == .image {
            content.frame(minWidth: width, maxWidth: .infinity, alignment: alignment)
        } else {
            content.frame(width: width, alignment: alignment)
        }
    }
}

/// The class swatches of the board (yellow and red rings, a grey dot for black).
struct ResultsClassDot: View {
    enum Kind { case yellow, red, black }
    let kind: Kind

    var body: some View {
        Group {
            switch kind {
            case .yellow: Circle().strokeBorder(ResultsPalette.yellow, lineWidth: 2)
            case .red: Circle().strokeBorder(ResultsPalette.red, lineWidth: 2)
            case .black: Circle().fill(ResultsPalette.black)
            }
        }
        .background(Circle().strokeBorder(ResultsPalette.classRim, lineWidth: 0.5).padding(-0.5))
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
    }
}

/// One line: a condition header, a series summary or a cell.
struct ResultsLineView: View {
    @ObservedObject var model: ResultsModel
    let line: ResultsModel.Line
    let selected: Bool
    @Environment(\.l10n) private var l10n
    @Environment(\.locale) private var locale

    var body: some View {
        content
            .background(selected ? Color.accentColor.opacity(0.28) : Color.clear)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var content: some View {
        switch line.kind {
        case .condition:
            conditionRow(model.section(line))
        case .series:
            if let group = model.group(line) { seriesRow(group) }
        case .cell:
            if let row = model.row(line) { cellRow(row) }
        }
    }

    private var format: ResultsFormat { ResultsFormat(locale: locale) }

    private func disclosure(_ id: ResultsModel.LineID) -> some View {
        let expanded = model.isExpanded(id)
        return Button { model.toggleExpanded(id) } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? l10n["Hide cells"] : l10n["Show cells"])
        .accessibilityLabel(expanded ? l10n["Hide cells"] : l10n["Show cells"])
    }

    private func conditionRow(_ section: ResultsModel.ConditionSection) -> some View {
        HStack(spacing: 8) {
            disclosure(line.id)
            Text(section.condition).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            Text(l10n.format("%lld series", section.series.count) + " · " + l10n.format("%lld cells", section.cells))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
        .padding(.trailing, ResultsColumns.trailing)
        .frame(height: 26)
        .background(ResultsPalette.group)
        .overlay(alignment: .bottom) { Rectangle().fill(ResultsPalette.line).frame(height: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(l10n.format("Condition %@, %lld series, %lld cells", section.condition,
                                        section.series.count, section.cells))
    }

    private func seriesRow(_ group: ResultsModel.SeriesGroup) -> some View {
        let s = group.summary
        return HStack(spacing: ResultsColumns.gap) {
            text(s.file, .image, weight: .medium)
            text(s.seriesName, .series)
            number(String(s.slice), .slice)
            number("Σ \(s.cells)", .cell)
            number(format.area(s.areaMicrons2), .area)
            number(format.int(s.yellow), .yellow)
            number(format.int(s.red), .red)
            number(format.int(s.black), .black)
            number(format.int(s.total), .total)
            number(format.ratio(s.ratio), .ratio)
            ConditionField(value: s.condition, seriesName: s.seriesName, suggestions: model.conditionSuggestions) {
                model.setCondition($0, for: group.key)
            }
            .modifier(ColumnFrame(column: .condition))
        }
        .font(.system(size: 12, weight: .semibold))
        .padding(.leading, ResultsColumns.leading)
        .padding(.trailing, ResultsColumns.trailing)
        .frame(height: 24)
        .overlay(alignment: .leading) { disclosure(line.id).padding(.leading, 8) }
        .overlay(alignment: .bottom) { Rectangle().fill(ResultsPalette.line).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.format("Series %@ of %@: %lld cells, %lld yellow, %lld red-only, %lld black, yellow/red %@",
                                        s.seriesName, s.file, s.cells, s.yellow, s.red, s.black, format.ratio(s.ratio)))
    }

    private func cellRow(_ r: CellRow) -> some View {
        HStack(spacing: ResultsColumns.gap) {
            text(r.file, .image, secondary: true)
            text(r.seriesName, .series, secondary: true)
            number(String(r.slice), .slice, secondary: true)
            number(String(r.cell), .cell)
            number(format.area(r.areaMicrons2), .area)
            number(format.int(r.yellow), .yellow)
            number(format.int(r.red), .red)
            number(format.int(r.black), .black)
            number(format.int(r.total), .total)
            number(format.ratio(r.ratio), .ratio)
            text(r.condition, .condition, secondary: true)
        }
        .font(.system(size: 12))
        .padding(.leading, ResultsColumns.leading)
        .padding(.trailing, ResultsColumns.trailing)
        .frame(height: 22)
        .background(line.zebra ? ResultsPalette.zebra : Color.clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.format("Cell %lld of %@: area %@ µm², %lld yellow, %lld red-only, %lld black, total %lld, yellow/red %@",
                                        r.cell, r.seriesName, format.area(r.areaMicrons2), r.yellow, r.red, r.black,
                                        r.total, format.ratio(r.ratio)))
        .accessibilityAction(named: l10n["Reveal in Viewer"]) { model.reveal(line.id) }
    }

    private func text(_ value: String, _ column: ResultsModel.Column, weight: Font.Weight? = nil,
                      secondary: Bool = false) -> some View {
        Text(value)
            .fontWeight(weight)
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(secondary ? Color.secondary : Color.primary)
            .modifier(ColumnFrame(column: column))
    }

    private func number(_ value: String, _ column: ResultsModel.Column, secondary: Bool = false) -> some View {
        Text(value)
            .font(.system(size: 11.5, design: .monospaced))
            .lineLimit(1)
            .foregroundStyle(secondary ? Color.secondary : Color.primary)
            .modifier(ColumnFrame(column: column))
    }
}

/// UI numbers in the user's locale (the copy and the CSV always use ".").
struct ResultsFormat {
    let locale: Locale

    func int(_ n: Int) -> String { n.formatted(.number.locale(locale)) }
    func area(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(0)).locale(locale)) }
    /// Two decimals; "—" when red = 0.
    func ratio(_ v: Double?) -> String {
        v.map { $0.formatted(.number.precision(.fractionLength(2)).locale(locale)) } ?? "—"
    }
    /// One decimal; "—" without cells.
    func mean(_ v: Double?) -> String {
        v.map { $0.formatted(.number.precision(.fractionLength(1)).locale(locale)) } ?? "—"
    }
}

/// The editable condition label of a series: Return or leaving the field saves it (blank: back to the default);
/// the menu at its end offers the labels already in use.
struct ConditionField: View {
    let value: String
    let seriesName: String
    let suggestions: [String]
    let commit: (String) -> Void
    @Environment(\.l10n) private var l10n
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 0) {
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($editing)
                .onSubmit { save() }
                .padding(.leading, 6)
                .accessibilityLabel(l10n.format("Condition label for %@", seriesName))
            Menu {
                Section(l10n["Existing labels"]) {
                    ForEach(suggestions, id: \.self) { label in
                        Button(label) {
                            text = label
                            save()
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.horizontal, 4)
            .help(l10n["Existing labels"])
            .accessibilityLabel(l10n["Existing labels"])
        }
        .frame(height: 20)
        .background(RoundedRectangle(cornerRadius: 4).fill(editing ? ResultsPalette.raised : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 4)
            .strokeBorder(editing ? Color.accentColor : ResultsPalette.separator, lineWidth: 1))
        .onAppear { text = value }
        .onChange(of: value) { _, new in if !editing { text = new } }
        .onChange(of: editing) { _, now in if !now { save() } }
    }

    private func save() {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != value else { return }
        commit(text)
    }
}

// MARK: - Sidebar, status, empty state

struct ResultsSidebar: View {
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n
    @Environment(\.locale) private var locale

    init(model: ResultsModel) {
        self.model = model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(l10n["Puncta per cell"]).font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Picker(l10n["Puncta per cell"], selection: $model.chartGrouping) {
                    Text(l10n["By condition"]).tag(ResultsModel.ChartGrouping.condition)
                    Text(l10n["By series"]).tag(ResultsModel.ChartGrouping.series)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            }
            HStack(spacing: 12) {
                legend(ResultsPalette.yellow, ResultsPalette.yellowRim, l10n["Yellow"])
                legend(ResultsPalette.red, ResultsPalette.redRim, l10n["Red-only"])
                HStack(spacing: 5) {
                    Rectangle().fill(Color.primary).frame(width: 14, height: 2)
                    Text(l10n["mean ± SD"])
                }
                Spacer(minLength: 0)
                Picker(l10n["Chart style"], selection: $model.chartStyle) {
                    Text(l10n["Dots"]).tag(ResultsModel.ChartStyle.dots)
                    Text(l10n["Bars"]).tag(ResultsModel.ChartStyle.bars)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.mini)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            ResultsChart(categories: model.chartCategories, style: model.chartStyle)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 9).fill(ResultsPalette.raised))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ResultsPalette.line, lineWidth: 0.5))
            summaryTable
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 380)
        .background(ResultsPalette.side)
    }

    private func legend(_ fill: Color, _ rim: Color, _ title: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(fill).overlay(Circle().strokeBorder(rim, lineWidth: 0.6)).frame(width: 8, height: 8)
            Text(title)
        }
    }

    private var summaryTable: some View {
        let f = ResultsFormat(locale: locale)
        return VStack(alignment: .leading, spacing: 6) {
            Text(l10n["BY CONDITION"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text(l10n["Condition"]).gridColumnAlignment(.leading)
                    Text(l10n["Cells"])
                    Text(l10n["Yellow / cell"])
                    Text(l10n["Red / cell"])
                    Text(l10n["Y/R"])
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                ForEach(model.sections) { section in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text(section.condition).fontWeight(.medium).lineLimit(1)
                        Text(f.int(section.cells))
                        Text(f.mean(section.meanYellowPerCell))
                        Text(f.mean(section.meanRedPerCell))
                        Text(f.ratio(section.ratio)).fontWeight(.semibold)
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityElement(children: .combine)
                }
            }
            Text(l10n["Y/R of a group = total yellow ÷ total red-only. No statistics — export the CSV to your stats software."])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }
}

struct ResultsStatusBar: View {
    @ObservedObject var model: ResultsModel
    let notice: String?
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack {
            Text(notice ?? status).lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(ResultsPalette.bar)
        .overlay(alignment: .top) { Rectangle().fill(ResultsPalette.line).frame(height: 1) }
    }

    /// "Preset Tandem LC3 · rThresh 2.00 · Odak 1.1.0 · each CSV starts with this methods header".
    private var status: String {
        let analyses = model.scopedSources.map(\.item.analysis)
        guard !analyses.isEmpty else { return l10n.format("Odak %@", LIFKit.version) }
        let presets = Set(analyses.map(\.presetName))
        let thresholds = Set(analyses.map { MethodsText.decimal($0.parameters.rThresh, 2) })
        let versions = Set(analyses.map(\.odakVersion))
        return [
            presets.count == 1 ? l10n.format("Preset %@", presets.first ?? "") : l10n["Presets vary"],
            thresholds.count == 1 ? "rThresh " + (thresholds.first ?? "") : l10n["rThresh varies"],
            versions.count == 1 ? "Odak " + (versions.first ?? "") : "Odak " + versions.sorted().joined(separator: ", "),
            l10n["each CSV starts with this methods header"],
        ].joined(separator: " · ")
    }
}

struct ResultsEmptyState: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "tablecells").font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
            Text(l10n["No results yet"]).font(.system(size: 15, weight: .semibold))
            Text(l10n["Analyse a series in the inspector’s Analyze tab (⌥⌘A); its cells appear here, grouped by condition."])
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ResultsPalette.raised)
    }
}
