import Foundation
import Combine
import LIFKit
import LIFAnalysis
import OdakCore

/// An analysed series of an open document (the results window's unit).
public struct ResultsSeriesKey: Hashable, Sendable {
    public let document: DocumentID
    /// 0-based.
    public let series: Int

    public init(document: DocumentID, series: Int) {
        self.document = document
        self.series = series
    }
}

/// One analysed series as the results window lists it: the core's `AnalysedSeries` plus where it comes from.
public struct ResultsSource: Equatable, Sendable {
    public var document: DocumentID
    /// The .lif (default export names and folders); nil in tests.
    public var fileURL: URL?
    public var item: AnalysedSeries
    /// Z step of the series, µm (the methods sheet's "z 3.00 µm"); nil when unknown or a single plane.
    public var zStepMicrons: Double?

    public init(document: DocumentID, fileURL: URL? = nil, item: AnalysedSeries, zStepMicrons: Double? = nil) {
        self.document = document
        self.fileURL = fileURL
        self.item = item
        self.zStepMicrons = zStepMicrons
    }

    public var key: ResultsSeriesKey { ResultsSeriesKey(document: document, series: item.analysis.series) }
}

/// The results window's state (ResultsWindow board): the analysed series of every open document grouped by
/// condition label, with per-series summary rows, sorting, collapsed groups, selection, the chart's data and the
/// tab-separated copy. Live: it follows `ViewerState.documents` and each document's `analyses` and
/// `conditionLabels`, rebuilding once per main-actor turn however many changes arrive (display changes such as
/// zoom or contrast never rebuild it). Rows are built from `ResultsTable`, so the numbers are the CSV's.
@MainActor
public final class ResultsModel: ObservableObject {
    public enum Column: String, CaseIterable, Sendable {
        case image, series, slice, cell, area, yellow, red, black, total, ratio, condition
    }

    public struct Sort: Equatable, Sendable {
        public var column: Column
        public var ascending: Bool

        public init(column: Column, ascending: Bool = true) {
            self.column = column
            self.ascending = ascending
        }
    }

    public enum Scope: Hashable, Sendable {
        case all
        case document(DocumentID)
    }

    public enum ChartGrouping: String, CaseIterable, Sendable { case condition, series }
    public enum ChartStyle: String, CaseIterable, Sendable { case dots, bars }

    /// One series under its condition: its summary row and its cell rows (sorted as shown).
    public struct SeriesGroup: Identifiable, Equatable, Sendable {
        public var id: ResultsSeriesKey { key }
        public let key: ResultsSeriesKey
        public let source: ResultsSource
        public let summary: SeriesSummary
        public var rows: [CellRow]
    }

    /// One condition: its series (sorted as shown) and totals (Σ yellow ÷ Σ red for the ratio).
    public struct ConditionSection: Identifiable, Equatable, Sendable {
        public var id: String { condition }
        public let condition: String
        public var series: [SeriesGroup]

        public var cells: Int { series.reduce(0) { $0 + $1.rows.count } }
        public var yellow: Int { series.reduce(0) { $0 + $1.summary.yellow } }
        public var red: Int { series.reduce(0) { $0 + $1.summary.red } }
        public var black: Int { series.reduce(0) { $0 + $1.summary.black } }
        /// Σ yellow ÷ Σ red; nil when Σ red = 0 (shown "—").
        public var ratio: Double? { ResultsTable.ratio(yellow: yellow, red: red) }
        public var meanYellowPerCell: Double? { cells > 0 ? Double(yellow) / Double(cells) : nil }
        public var meanRedPerCell: Double? { cells > 0 ? Double(red) / Double(cells) : nil }
    }

    /// A line's id (`ResultsLine`): a string, so selection sets and indexes reuse the app's `String` collections.
    public typealias LineID = String

    /// A shown line of the table, pointing into `sections`.
    public struct Line: Identifiable, Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case condition(section: Int)
            case series(section: Int, group: Int)
            case cell(section: Int, group: Int, row: Int)
        }

        public let id: LineID
        public let kind: Kind
        /// Every second cell row of a series is tinted (board "zebra").
        public let zebra: Bool
    }

    /// The chart's points of one category (a condition or a series).
    public struct ChartCategory: Identifiable, Equatable, Sendable {
        public var id: String { key }
        public let key: String
        public let name: String
        public let yellow: [Int]
        public let red: [Int]

        public var count: Int { yellow.count }
        public var yellowStats: (mean: Double, sd: Double?)? { Self.stats(yellow) }
        public var redStats: (mean: Double, sd: Double?)? { Self.stats(red) }

        /// Mean and sample SD (n − 1; nil below two cells). Nil without values.
        public static func stats(_ values: [Int]) -> (mean: Double, sd: Double?)? {
            guard !values.isEmpty else { return nil }
            let n = Double(values.count)
            let mean = values.reduce(0.0) { $0 + Double($1) } / n
            guard values.count > 1 else { return (mean, nil) }
            let ss = values.reduce(0.0) { $0 + (Double($1) - mean) * (Double($1) - mean) }
            return (mean, (ss / (n - 1)).squareRoot())
        }

        public static func == (a: ChartCategory, b: ChartCategory) -> Bool {
            a.key == b.key && a.name == b.name && a.yellow == b.yellow && a.red == b.red
        }
    }

    // MARK: State

    /// Every analysed series of the open documents, in document then series order (unscoped).
    // Plain properties announcing changes themselves (`@Published` would add a publisher type per property).
    public private(set) var sources: [ResultsSource] = [] { willSet { objectWillChange.send() } }
    /// The scoped, grouped and sorted table.
    public private(set) var sections: [ConditionSection] = [] { willSet { objectWillChange.send() } }
    /// The shown lines (collapsed groups left out).
    public private(set) var lines: [Line] = [] { willSet { objectWillChange.send() } }
    public var scope: Scope = .all {
        willSet { objectWillChange.send() }
        didSet { if scope != oldValue { recompute() } }
    }
    /// Nil: the analysis order (conditions by first appearance, series in file order, cells by number).
    public var sort: Sort? {
        willSet { objectWillChange.send() }
        didSet { if sort != oldValue { recompute() } }
    }
    /// Collapsed series, by their line id (`ResultsLine.series`).
    public var collapsedSeries: Set<String> = [] {
        willSet { objectWillChange.send() }
        didSet { if collapsedSeries != oldValue { relayout() } }
    }
    public var collapsedConditions: Set<String> = [] {
        willSet { objectWillChange.send() }
        didSet { if collapsedConditions != oldValue { relayout() } }
    }
    public var selection: Set<LineID> = [] { willSet { objectWillChange.send() } }
    /// The line keyboard navigation moves from (the last one clicked or reached by an arrow key).
    public var cursor: LineID? { willSet { objectWillChange.send() } }
    public var chartGrouping: ChartGrouping = .condition { willSet { objectWillChange.send() } }
    public var chartStyle: ChartStyle = .dots { willSet { objectWillChange.send() } }

    /// Bumped by every rebuild (tests, views that cache).
    public private(set) var revision = 0

    private let viewer: ViewerState?
    private var documentsObservation: AnyCancellable?
    private var documentObservations: [AnyCancellable] = []
    /// What the last rebuild read: each document's id and analysis revision.
    private var readState: [UInt64] = []
    private var observedIDs: [Int] = []
    private var rebuildScheduled = false
    private var lineIndex: [LineID: Int] = [:]

    /// Reveals a line's series (and cell) in its viewer window. Default: `ResultsCenter.reveal`.
    public var onReveal: @MainActor (ResultsSeriesKey, Int?) -> Void = { _, _ in }

    /// Follows `viewer`'s documents; nil for a model fed with `setSources` (tests).
    public init(viewer: ViewerState?) {
        self.viewer = viewer
        onReveal = { [weak self] key, cell in ResultsCenter.reveal(key, cell: cell, in: self?.document(key.document)) }
        guard let viewer else { return }
        // `objectWillChange` comes before the change lands (on the main thread): check on the next turn.
        documentsObservation = viewer.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck() }
        }
        scheduleCheck()
    }

    // MARK: Sources

    /// The documents' ids and analysis revisions (analyses and condition labels bump it; display changes don't).
    private func currentState() -> [UInt64] {
        viewer?.documents.flatMap { [UInt64(bitPattern: Int64($0.id.raw)), $0.analysisRevision] } ?? []
    }

    /// Coalesces document changes into one check on the next main-actor turn; rebuilds only when an analysis or
    /// a condition label changed, or documents came or went.
    func scheduleCheck() {
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rebuildScheduled = false
                self.observeDocuments()
                if self.currentState() != self.readState { self.rebuildNow() }
            }
        }
    }

    /// Follows each open document's `objectWillChange` (the list is renewed whenever the documents change).
    private func observeDocuments() {
        guard let viewer else { return }
        let ids = viewer.documents.map(\.id.raw)
        guard ids != observedIDs else { return }
        observedIDs = ids
        documentObservations = viewer.documents.map { doc in
            doc.objectWillChange.sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleCheck() } }
        }
    }

    /// Reads the documents' analyses now (also done automatically after any change).
    public func rebuildNow() {
        guard let viewer else { return }
        readState = currentState()
        var list: [ResultsSource] = []
        for doc in viewer.documents where !doc.isClosed {
            for item in doc.analysedSeries() {
                let index = item.analysis.series
                let step = doc.file.series.indices.contains(index) ? doc.file.series[index].zStepMicrons.map(abs) : nil
                list.append(ResultsSource(document: doc.id, fileURL: doc.file.url, item: item, zStepMicrons: step))
            }
        }
        setSources(list)
    }

    /// Replaces the analysed series (tests; `rebuildNow` for the app).
    public func setSources(_ list: [ResultsSource]) {
        sources = list
        if case .document(let id) = scope, !list.contains(where: { $0.document == id }) { scope = .all }
        recompute()
    }

    /// The document of `id` among the viewer's.
    func document(_ id: DocumentID) -> OpenDocument? {
        viewer?.documents.first { $0.id == id }
    }

    // MARK: Building

    public var scopedSources: [ResultsSource] {
        switch scope {
        case .all: return sources
        case .document(let id): return sources.filter { $0.document == id }
        }
    }

    /// The documents that have analysed series, in order, with their file names (the scope menu).
    public var analysedFiles: [(id: DocumentID, name: String)] {
        var seen = Set<DocumentID>()
        var out: [(id: DocumentID, name: String)] = []
        for s in sources where seen.insert(s.document).inserted { out.append((s.document, s.item.file)) }
        return out
    }

    private func recompute() {
        var order: [String] = []
        var buckets: [String: [SeriesGroup]] = [:]
        for source in scopedSources {
            let condition = source.item.condition
            if buckets[condition] == nil {
                order.append(condition)
                buckets[condition] = []
            }
            buckets[condition]?.append(SeriesGroup(key: source.key, source: source,
                                                   summary: ResultsTable.summary(source.item),
                                                   rows: ResultsTable.rows(source.item)))
        }
        var built = order.map { ConditionSection(condition: $0, series: buckets[$0] ?? []) }
        if let sort { built = Self.sorted(built, by: sort) }
        sections = built
        revision &+= 1
        relayout()
    }

    private func relayout() {
        var out: [Line] = []
        out.reserveCapacity(sections.reduce(0) { $0 + 1 + $1.series.count + $1.cells })
        for (si, section) in sections.enumerated() {
            out.append(Line(id: ResultsLine.condition(section.condition), kind: .condition(section: si), zebra: false))
            guard !collapsedConditions.contains(section.condition) else { continue }
            for (gi, group) in section.series.enumerated() {
                out.append(Line(id: ResultsLine.series(group.key), kind: .series(section: si, group: gi), zebra: false))
                guard !collapsedSeries.contains(ResultsLine.series(group.key)) else { continue }
                for (ri, row) in group.rows.enumerated() {
                    out.append(Line(id: ResultsLine.cell(group.key, row.cell), kind: .cell(section: si, group: gi, row: ri),
                                    zebra: ri % 2 == 1))
                }
            }
        }
        lines = out
        var index: [LineID: Int] = [:]
        index.reserveCapacity(out.count)
        for (i, line) in out.enumerated() { index[line.id] = i }
        lineIndex = index
        let existing = Set(allLineIDs())
        let kept = selection.filter { existing.contains($0) }
        if kept != selection { selection = kept }
        if let cursor, !existing.contains(cursor) { self.cursor = nil }
    }

    /// Every line id, collapsed ones included.
    private func allLineIDs() -> [LineID] {
        var ids: [LineID] = []
        for section in sections {
            ids.append(ResultsLine.condition(section.condition))
            for group in section.series {
                ids.append(ResultsLine.series(group.key))
                for row in group.rows { ids.append(ResultsLine.cell(group.key, row.cell)) }
            }
        }
        return ids
    }

    // MARK: Sorting

    /// Sorts series within their condition and cells within their series by `sort` (the Condition column sorts
    /// the conditions). Ties keep the analysis order; a missing ratio (red = 0) is last in either direction.
    static func sorted(_ sections: [ConditionSection], by sort: Sort) -> [ConditionSection] {
        var out = sections
        if sort.column == .condition {
            out = stable(out) { a, b in
                let order = a.condition.localizedStandardCompare(b.condition)
                return order == .orderedSame ? nil : (order == .orderedAscending) == sort.ascending
            }
        }
        for s in out.indices {
            out[s].series = stable(out[s].series) { a, b in
                compare(seriesValue(a, sort.column), seriesValue(b, sort.column), ascending: sort.ascending)
            }
            for g in out[s].series.indices {
                out[s].series[g].rows = stable(out[s].series[g].rows) { a, b in
                    compare(rowValue(a, sort.column), rowValue(b, sort.column), ascending: sort.ascending)
                }
            }
        }
        return out
    }

    enum SortValue {
        case text(String)
        case number(Double?)
        case none
    }

    static func rowValue(_ r: CellRow, _ column: Column) -> SortValue {
        switch column {
        case .image: return .text(r.file)
        case .series: return .text(r.seriesName)
        case .slice: return .number(Double(r.slice))
        case .cell: return .number(Double(r.cell))
        case .area: return .number(r.areaMicrons2)
        case .yellow: return .number(Double(r.yellow))
        case .red: return .number(Double(r.red))
        case .black: return .number(Double(r.black))
        case .total: return .number(Double(r.total))
        case .ratio: return .number(r.ratio)
        case .condition: return .none
        }
    }

    static func seriesValue(_ g: SeriesGroup, _ column: Column) -> SortValue {
        let s = g.summary
        switch column {
        case .image: return .text(s.file)
        case .series: return .text(s.seriesName)
        case .slice: return .number(Double(s.slice))
        case .cell: return .number(Double(s.cells))
        case .area: return .number(s.areaMicrons2)
        case .yellow: return .number(Double(s.yellow))
        case .red: return .number(Double(s.red))
        case .black: return .number(Double(s.black))
        case .total: return .number(Double(s.total))
        case .ratio: return .number(s.ratio)
        case .condition: return .none
        }
    }

    /// True: a before b; false: b before a; nil: tie.
    static func compare(_ a: SortValue, _ b: SortValue, ascending: Bool) -> Bool? {
        switch (a, b) {
        case (.text(let x), .text(let y)):
            let order = x.localizedStandardCompare(y)
            return order == .orderedSame ? nil : (order == .orderedAscending) == ascending
        case (.number(let x), .number(let y)):
            switch (x, y) {
            case (nil, nil): return nil
            case (nil, _): return false
            case (_, nil): return true
            case (let x?, let y?): return x == y ? nil : (x < y) == ascending
            }
        default:
            return nil
        }
    }

    /// A stable sort by a comparison that may tie (nil).
    static func stable<T>(_ items: [T], _ before: (T, T) -> Bool?) -> [T] {
        items.enumerated().sorted { a, b in before(a.element, b.element) ?? (a.offset < b.offset) }.map(\.element)
    }

    /// Clicking a column header: ascending first, then descending, then ascending again.
    public func toggleSort(_ column: Column) {
        if let sort, sort.column == column {
            self.sort = Sort(column: column, ascending: !sort.ascending)
        } else {
            sort = Sort(column: column, ascending: true)
        }
    }

    // MARK: Lookup

    public func section(_ line: Line) -> ConditionSection {
        switch line.kind {
        case .condition(let s), .series(let s, _), .cell(let s, _, _): return sections[s]
        }
    }

    public func group(_ line: Line) -> SeriesGroup? {
        switch line.kind {
        case .condition: return nil
        case .series(let s, let g), .cell(let s, let g, _): return sections[s].series[g]
        }
    }

    public func row(_ line: Line) -> CellRow? {
        guard case .cell(let s, let g, let r) = line.kind else { return nil }
        return sections[s].series[g].rows[r]
    }

    public func line(_ id: LineID) -> Line? { lineIndex[id].map { lines[$0] } }

    // MARK: Totals

    public var cellCount: Int { sections.reduce(0) { $0 + $1.cells } }
    public var seriesCount: Int { sections.reduce(0) { $0 + $1.series.count } }
    public var fileCount: Int { Set(scopedSources.map(\.document)).count }
    public var isEmpty: Bool { sources.isEmpty }

    /// The chart's categories: one per condition (or per series), each with its cells' yellow and red-only counts.
    public var chartCategories: [ChartCategory] {
        switch chartGrouping {
        case .condition:
            return sections.map { section in
                let rows = section.series.flatMap(\.rows)
                return ChartCategory(key: section.condition, name: section.condition, yellow: rows.map(\.yellow),
                                     red: rows.map(\.red))
            }
        case .series:
            let groups = sections.flatMap(\.series)
            let names = groups.map(\.summary.seriesName)
            return groups.map { group in
                // Same series name in two files: tell them apart by the file.
                let name = names.filter { $0 == group.summary.seriesName }.count > 1
                    ? "\(group.summary.seriesName) · \(group.summary.file)" : group.summary.seriesName
                return ChartCategory(key: "\(group.key.document.raw)-\(group.key.series)", name: name,
                                     yellow: group.rows.map(\.yellow), red: group.rows.map(\.red))
            }
        }
    }

    // MARK: Conditions

    /// The condition labels in use across all open documents, in order of first appearance (the condition field's
    /// suggestions).
    public var conditionSuggestions: [String] {
        var seen = Set<String>()
        return sources.map(\.item.condition).filter { seen.insert($0).inserted }
    }

    /// Sets the condition label of a series (blank: back to the default, the series name without a trailing copy
    /// index). Saved in the document's sidecar; the table regroups on the next turn.
    public func setCondition(_ label: String, for key: ResultsSeriesKey) {
        if let doc = document(key.document) {
            doc.setConditionLabel(label, for: key.series)
            return
        }
        // No viewer (tests): relabel the source here.
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let i = sources.firstIndex(where: { $0.key == key }) else { return }
        var list = sources
        list[i].item.condition = trimmed.isEmpty
            ? ConditionLabel.defaultLabel(seriesName: list[i].item.analysis.seriesName) : trimmed
        setSources(list)
    }

    // MARK: Selection and keyboard

    /// Click: selects `id` alone; ⌘-click toggles it; ⇧-click selects the shown lines from the cursor to it.
    public func click(_ id: LineID, command: Bool = false, shift: Bool = false) {
        if shift, let cursor, let from = lineIndex[cursor], let to = lineIndex[id] {
            selection = Set(lines[min(from, to)...max(from, to)].map(\.id))
            return
        }
        if command {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else {
            selection = [id]
        }
        cursor = id
    }

    /// ↑/↓: moves the selection one shown line. Returns the new cursor (to scroll to).
    @discardableResult
    public func moveSelection(by delta: Int) -> LineID? {
        guard !lines.isEmpty else { return nil }
        let current = cursor.flatMap { lineIndex[$0] } ?? (delta > 0 ? -1 : lines.count)
        let next = min(max(current + delta, 0), lines.count - 1)
        let id = lines[next].id
        selection = [id]
        cursor = id
        return id
    }

    /// Whether a condition or series line is expanded.
    public func isExpanded(_ id: LineID) -> Bool {
        switch ResultsLine.parse(id) {
        case .condition(let c): return !collapsedConditions.contains(c)
        case .series: return !collapsedSeries.contains(id)
        case .cell, nil: return false
        }
    }

    /// ←/→ and the disclosure buttons: collapses or expands a condition or series line.
    public func setExpanded(_ id: LineID, _ expanded: Bool) {
        switch ResultsLine.parse(id) {
        case .condition(let c):
            if expanded { collapsedConditions.remove(c) } else { collapsedConditions.insert(c) }
        case .series:
            if expanded { collapsedSeries.remove(id) } else { collapsedSeries.insert(id) }
        case .cell, nil:
            break
        }
    }

    public func toggleExpanded(_ id: LineID) { setExpanded(id, !isExpanded(id)) }

    /// ← on a cell row goes to its series line (as in a Finder list); otherwise collapses.
    public func collapseOrParent() {
        guard let cursor else { return }
        if case .cell(let key, _)? = ResultsLine.parse(cursor) {
            selection = [ResultsLine.series(key)]
            self.cursor = ResultsLine.series(key)
        } else {
            setExpanded(cursor, false)
        }
    }

    /// The series of the selected lines (a condition line stands for all its series), in table order.
    public var selectedSeries: [ResultsSource] {
        guard !selection.isEmpty else { return [] }
        var out: [ResultsSource] = []
        for section in sections {
            let whole = selection.contains(ResultsLine.condition(section.condition))
            for group in section.series {
                let picked = whole || selection.contains(ResultsLine.series(group.key))
                    || group.rows.contains { selection.contains(ResultsLine.cell(group.key, $0.cell)) }
                if picked { out.append(group.source) }
            }
        }
        return out
    }

    /// Reveals the line's series (and cell) in its viewer window.
    public func reveal(_ id: LineID) {
        switch ResultsLine.parse(id) {
        case .condition, nil: return
        case .series(let key): onReveal(key, nil)
        case .cell(let key, let cell): onReveal(key, cell)
        }
    }

    // MARK: Copy and export

    /// The table's column titles in the UI language (the copy's header).
    public static func columnTitle(_ column: Column, _ l10n: L10n) -> String {
        switch column {
        case .image: return l10n["Image"]
        case .series: return l10n["Series"]
        case .slice: return l10n["Slice"]
        case .cell: return l10n["Cell"]
        case .area: return l10n["Area µm²"]
        case .yellow: return l10n["Yellow"]
        case .red: return l10n["Red-only"]
        case .black: return l10n["Black"]
        case .total: return l10n["Total"]
        case .ratio: return l10n["Yellow/Red"]
        case .condition: return l10n["Condition"]
        }
    }

    /// The cell rows as shown (scope and sort; collapsed groups included), as tab-separated text with the column
    /// titles first. `onlySelected`: just the selected lines (a series or condition line copies all its cells).
    /// Numbers use "." whatever the locale and keep the CSV's precision; a ratio with red = 0 is an empty field.
    public func tsv(l10n: L10n, onlySelected: Bool = false, header: Bool = true) -> String {
        var out = header ? Column.allCases.map { Self.columnTitle($0, l10n) }.joined(separator: "\t") + "\n" : ""
        for section in sections {
            let whole = selection.contains(ResultsLine.condition(section.condition))
            for group in section.series {
                let groupPicked = whole || selection.contains(ResultsLine.series(group.key))
                for row in group.rows where !onlySelected || groupPicked
                    || selection.contains(ResultsLine.cell(group.key, row.cell)) {
                    out += Self.tsvLine(row)
                }
            }
        }
        return out
    }

    /// One cell row as a tab-separated line.
    static func tsvLine(_ r: CellRow) -> String {
        let fields = [r.file, r.seriesName, String(r.slice), String(r.cell), AnalysisCSV.number(r.areaMicrons2),
                      String(r.yellow), String(r.red), String(r.black), String(r.total),
                      r.ratio.map { AnalysisCSV.number($0) } ?? "", r.condition]
        return fields.map(tsvField).joined(separator: "\t") + "\n"
    }

    /// Tabs and line breaks inside a field become spaces (a TSV field cannot hold them).
    static func tsvField(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.map { $0 == "\t" || $0 == "\n" || $0 == "\r" ? " " : $0 }))
    }

    /// What Export CSV writes: the series and their cell rows as shown (scope and sort).
    public var exportContent: (items: [AnalysedSeries], rows: [CellRow]) {
        let groups = sections.flatMap(\.series)
        return (groups.map(\.source.item), groups.flatMap(\.rows))
    }

    /// The .lif of a single-file scope (default export name and folder), else nil.
    public var singleFileURL: URL? {
        let urls = Set(scopedSources.compactMap(\.fileURL))
        return urls.count == 1 ? urls.first : nil
    }
}

/// Line ids of the results table: "c" + condition, "s" + document and series, "r" + document, series and cell,
/// joined with U+0001 (never in a label).
public enum ResultsLine {
    public enum Parsed: Equatable, Sendable {
        case condition(String)
        case series(ResultsSeriesKey)
        case cell(ResultsSeriesKey, Int)
    }

    static let separator = "\u{1}"

    public static func condition(_ condition: String) -> String { "c" + separator + condition }

    public static func series(_ key: ResultsSeriesKey) -> String {
        "s" + separator + String(key.document.raw) + separator + String(key.series)
    }

    public static func cell(_ key: ResultsSeriesKey, _ cell: Int) -> String {
        "r" + separator + String(key.document.raw) + separator + String(key.series) + separator + String(cell)
    }

    public static func parse(_ id: String) -> Parsed? {
        let parts = id.components(separatedBy: separator)
        guard let kind = parts.first else { return nil }
        if kind == "c", parts.count >= 2 { return .condition(parts.dropFirst().joined(separator: separator)) }
        let numbers = parts.dropFirst().compactMap { Int($0) }
        guard numbers.count == parts.count - 1, numbers.count >= 2 else { return nil }
        let key = ResultsSeriesKey(document: DocumentID(raw: numbers[0]), series: numbers[1])
        if kind == "s", numbers.count == 2 { return .series(key) }
        if kind == "r", numbers.count == 3 { return .cell(key, numbers[2]) }
        return nil
    }
}
