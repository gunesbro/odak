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
public struct ResultsSource: Sendable {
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
/// condition label, sorting, collapsed groups, selection, the chart's data and the tab-separated copy. It follows
/// `ViewerState.documents` and each document's `analyses` and `conditionLabels` (display changes such as zoom never
/// reach it), rebuilding once per main-actor turn. Rows come from `ResultsTable.rows`, so the numbers are the CSV's.
/// The table itself (keyboard, clicks, disclosure) is AppKit's `NSOutlineView` (`ResultsOutlineController`).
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

    /// One series under its condition: its cell rows (sorted as shown) and their totals (the summary row).
    public struct SeriesGroup: Identifiable, Sendable {
        public var id: ResultsSeriesKey { key }
        public let key: ResultsSeriesKey
        public let source: ResultsSource
        public var rows: [CellRow]

        public var file: String { source.item.file }
        public var seriesName: String { source.item.analysis.seriesName }
        public var condition: String { source.item.condition }
        /// 1-based.
        public var slice: Int { source.item.analysis.z + 1 }
        public var cells: Int { rows.count }
        public var yellow: Int { rows.reduce(0) { $0 + $1.yellow } }
        public var red: Int { rows.reduce(0) { $0 + $1.red } }
        public var black: Int { rows.reduce(0) { $0 + $1.black } }
        public var total: Int { yellow + red + black }
        public var areaMicrons2: Double { rows.reduce(0) { $0 + $1.areaMicrons2 } }
        /// Σ yellow ÷ Σ red; nil when Σ red = 0 (shown "—").
        public var ratio: Double? { ResultsTable.ratio(yellow: yellow, red: red) }
    }

    /// One condition: its series (sorted as shown) and totals (Σ yellow ÷ Σ red for the ratio).
    public struct ConditionSection: Identifiable, Sendable {
        public var id: String { condition }
        public let condition: String
        public var series: [SeriesGroup]

        public var cells: Int { series.reduce(0) { $0 + $1.cells } }
        public var yellow: Int { series.reduce(0) { $0 + $1.yellow } }
        public var red: Int { series.reduce(0) { $0 + $1.red } }
        public var black: Int { series.reduce(0) { $0 + $1.black } }
        public var ratio: Double? { ResultsTable.ratio(yellow: yellow, red: red) }
        public var meanYellowPerCell: Double? { cells > 0 ? Double(yellow) / Double(cells) : nil }
        public var meanRedPerCell: Double? { cells > 0 ? Double(red) / Double(cells) : nil }
        /// How many different parameter sets (preset, puncta and segmentation values) its series were counted with;
        /// more than one means the pooled numbers mix methods.
        public var parameterSets: Int { ResultsModel.parameterSets(series.map(\.source.item.analysis)) }
    }

    /// The chart's points of one category (a condition or a series).
    public struct ChartCategory: Identifiable, Sendable {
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
    }

    // MARK: State
    // Plain properties announcing changes themselves (`@Published` would add a publisher type per property).

    /// Every analysed series of the open documents, in document then series order (unscoped).
    public private(set) var sources: [ResultsSource] = [] { willSet { objectWillChange.send() } }
    /// The scoped, grouped and sorted table.
    public private(set) var sections: [ConditionSection] = [] { willSet { objectWillChange.send() } }
    public var scope: Scope = .all {
        willSet { objectWillChange.send() }
        didSet { if scope != oldValue { recompute() } }
    }
    /// Nil: the analysis order (conditions by first appearance, series in file order, cells by number).
    public var sort: Sort? {
        willSet { objectWillChange.send() }
        didSet { if sort != oldValue { recompute() } }
    }
    /// Collapsed series, by their line id (`ResultsLine.series`), and collapsed conditions.
    public var collapsedSeries: Set<String> = [] { willSet { objectWillChange.send() } }
    public var collapsedConditions: Set<String> = [] { willSet { objectWillChange.send() } }
    /// Selected line ids (`ResultsLine`); set by the table.
    public var selection: Set<String> = [] { willSet { objectWillChange.send() } }
    /// The line the selection was last moved to (the table scrolls to it).
    public var cursor: String? { willSet { objectWillChange.send() } }
    public var chartGrouping: ChartGrouping = .condition { willSet { objectWillChange.send() } }
    public var chartStyle: ChartStyle = .dots { willSet { objectWillChange.send() } }

    /// Bumped by every rebuild of `sections` (the table and chart reload on it).
    public private(set) var revision = 0

    private let viewer: ViewerState?
    private var observations: [AnyCancellable] = []
    private var observedIDs: [Int] = []
    private var rebuildScheduled = false

    /// Reveals a line's series (and cell) in its viewer window. Default: `ResultsCenter.reveal`.
    public var onReveal: @MainActor (ResultsSeriesKey, Int?) -> Void = { _, _ in }

    /// Follows `viewer`'s documents; nil for a model fed with `setSources` (tests).
    public init(viewer: ViewerState?) {
        self.viewer = viewer
        onReveal = { [weak self] key, cell in ResultsCenter.reveal(key, cell: cell, in: self?.document(key.document)) }
        guard let viewer else { return }
        // Documents opened or closed. Each document's analyses and condition labels are observed on their own
        // publishers (not `objectWillChange`, which fires on every pan and zoom).
        observations = [viewer.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRebuild() }
        }]
        scheduleRebuild()
    }

    // MARK: Sources

    /// Coalesces document changes into one rebuild on the next main-actor turn.
    func scheduleRebuild() {
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.rebuildNow() }
        }
    }

    private func observeDocuments() {
        guard let viewer, let first = observations.first else { return }
        let ids = viewer.documents.map(\.id.raw)
        guard ids != observedIDs else { return }
        observedIDs = ids
        var list = [first]
        for doc in viewer.documents {
            list.append(doc.$analyses.sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleRebuild() } })
            list.append(doc.$conditionLabels.sink { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRebuild() }
            })
        }
        observations = list
    }

    /// Reads the documents' analyses now (also done automatically after any change).
    public func rebuildNow() {
        rebuildScheduled = false
        guard let viewer else { return }
        observeDocuments()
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

    /// Replaces the analysed series (tests; `rebuildNow` for the app). Cell selections of a series whose analysis
    /// changed (a new run or an edit can renumber cells) are dropped: cell 7 may now be another cell.
    public func setSources(_ list: [ResultsSource]) {
        var kept = selection
        if !selection.isEmpty {
            var old: [String: SeriesAnalysis] = [:]
            for s in sources { old[ResultsLine.series(s.key)] = s.item.analysis }
            for s in list {
                if let previous = old[ResultsLine.series(s.key)], previous != s.item.analysis {
                    let prefix = ResultsLine.cellPrefix(s.key)
                    kept = kept.filter { !$0.hasPrefix(prefix) }
                }
            }
        }
        sources = list
        if kept != selection { selection = kept }
        if case .document(let id) = scope, !list.contains(where: { $0.document == id }) {
            scope = .all   // recomputes
        } else {
            recompute()
        }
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
        var seen = Set<Int>()
        var out: [(id: DocumentID, name: String)] = []
        for s in sources where seen.insert(s.document.raw).inserted { out.append((s.document, s.item.file)) }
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
            buckets[condition]?.append(SeriesGroup(key: source.key, source: source, rows: ResultsTable.rows(source.item)))
        }
        var built = order.map { ConditionSection(condition: $0, series: buckets[$0] ?? []) }
        if let sort { built = Self.sorted(built, by: sort) }
        sections = built
        revision &+= 1
        // Drop selected lines that no longer exist.
        if !selection.isEmpty {
            var existing = Set<String>()
            for section in sections {
                existing.insert(ResultsLine.condition(section.condition))
                for group in section.series {
                    existing.insert(ResultsLine.series(group.key))
                    for row in group.rows { existing.insert(ResultsLine.cell(group.key, row.cell)) }
                }
            }
            let kept = selection.intersection(existing)
            if kept != selection { selection = kept }
        }
        if let cursor, !selection.contains(cursor) { self.cursor = selection.first }
    }

    // MARK: Sorting

    /// Sorts series within their condition and cells within their series by `sort` (the Condition column sorts
    /// the conditions). Ties keep the analysis order; a missing ratio (red = 0) is last in either direction.
    static func sorted(_ sections: [ConditionSection], by sort: Sort) -> [ConditionSection] {
        var out = sections
        if sort.column == .condition {
            let unsorted = out
            out = order(unsorted.count) { i, j in
                let o = unsorted[i].condition.localizedStandardCompare(unsorted[j].condition)
                return o == .orderedSame ? nil : (o == .orderedAscending) == sort.ascending
            }.map { unsorted[$0] }
        }
        for s in out.indices {
            let groups = out[s].series
            out[s].series = order(groups.count) { i, j in
                compare(seriesValue(groups[i], sort.column), seriesValue(groups[j], sort.column), ascending: sort.ascending)
            }.map { groups[$0] }
            for g in out[s].series.indices {
                let rows = out[s].series[g].rows
                out[s].series[g].rows = order(rows.count) { i, j in
                    compare(rowValue(rows[i], sort.column), rowValue(rows[j], sort.column), ascending: sort.ascending)
                }.map { rows[$0] }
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
        switch column {
        case .image: return .text(g.file)
        case .series: return .text(g.seriesName)
        case .slice: return .number(Double(g.slice))
        case .cell: return .number(Double(g.cells))
        case .area: return .number(g.areaMicrons2)
        case .yellow: return .number(Double(g.yellow))
        case .red: return .number(Double(g.red))
        case .black: return .number(Double(g.black))
        case .total: return .number(Double(g.total))
        case .ratio: return .number(g.ratio)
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

    /// A stable order of `count` items by a comparison of their indices that may tie (nil): one `[Int]` sort for
    /// every kind of item.
    static func order(_ count: Int, _ before: (Int, Int) -> Bool?) -> [Int] {
        Array(0..<count).sorted { i, j in before(i, j) ?? (i < j) }
    }

    /// Clicking a column header: ascending first, then descending, then ascending again.
    public func toggleSort(_ column: Column) {
        if let sort, sort.column == column {
            self.sort = Sort(column: column, ascending: !sort.ascending)
        } else {
            sort = Sort(column: column, ascending: true)
        }
    }

    // MARK: Totals

    public var cellCount: Int { sections.reduce(0) { $0 + $1.cells } }
    public var seriesCount: Int { sections.reduce(0) { $0 + $1.series.count } }
    public var fileCount: Int { Set(scopedSources.map(\.document.raw)).count }
    public var isEmpty: Bool { sources.isEmpty }

    /// How many different parameter sets (preset, puncta and segmentation values) `analyses` were made with.
    nonisolated static func parameterSets(_ analyses: [SeriesAnalysis]) -> Int {
        var seen: [SeriesAnalysis] = []
        for a in analyses where !seen.contains(where: {
            $0.presetName == a.presetName && $0.parameters == a.parameters && $0.segmentation == a.segmentation
        }) {
            seen.append(a)
        }
        return seen.count
    }

    /// True when the scoped series were counted with different parameters (the status line says so).
    public var parametersVary: Bool { Self.parameterSets(scopedSources.map(\.item.analysis)) > 1 }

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
            let names = groups.map(\.seriesName)
            return groups.map { group in
                // Same series name in two files: tell them apart by the file.
                let name = names.filter { $0 == group.seriesName }.count > 1
                    ? "\(group.seriesName) · \(group.file)" : group.seriesName
                return ChartCategory(key: ResultsLine.series(group.key), name: name,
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

    /// The series' current condition label.
    public func condition(of key: ResultsSeriesKey) -> String? {
        sources.first { $0.key == key }?.item.condition
    }

    /// Sets the condition label of a series (blank: back to the default, the series name without a trailing copy
    /// index). A label that differs from one in use only in case or accents becomes that label ("control " →
    /// "Control"), so it joins its group. Saved in the document's sidecar; the table regroups on the next turn.
    public func setCondition(_ label: String, for key: ResultsSeriesKey) {
        var trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        if let existing = conditionSuggestions.first(where: {
            $0 != trimmed && $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) == folded
        }) {
            trimmed = existing
        }
        if let doc = document(key.document) {
            doc.setConditionLabel(trimmed, for: key.series)
            return
        }
        // No viewer (tests): relabel the source here.
        guard let i = sources.firstIndex(where: { $0.key == key }) else { return }
        var list = sources
        list[i].item.condition = trimmed.isEmpty
            ? ConditionLabel.defaultLabel(seriesName: list[i].item.analysis.seriesName) : trimmed
        setSources(list)
    }

    // MARK: Expansion and selection

    public func isExpanded(_ id: String) -> Bool {
        switch ResultsLine.parse(id) {
        case .condition(let c): return !collapsedConditions.contains(c)
        case .series: return !collapsedSeries.contains(id)
        case .cell, nil: return false
        }
    }

    public func setExpanded(_ id: String, _ expanded: Bool) {
        switch ResultsLine.parse(id) {
        case .condition(let c):
            if expanded { collapsedConditions.remove(c) } else { collapsedConditions.insert(c) }
        case .series:
            if expanded { collapsedSeries.remove(id) } else { collapsedSeries.insert(id) }
        case .cell, nil:
            break
        }
    }

    /// The series of the selected lines (a condition line stands for all its series), in table order.
    public var selectedSeries: [ResultsSource] {
        guard !selection.isEmpty else { return [] }
        var out: [ResultsSource] = []
        for section in sections {
            let whole = selection.contains(ResultsLine.condition(section.condition))
            for group in section.series {
                let prefix = ResultsLine.cellPrefix(group.key)
                if whole || selection.contains(ResultsLine.series(group.key))
                    || selection.contains(where: { $0.hasPrefix(prefix) }) {
                    out.append(group.source)
                }
            }
        }
        return out
    }

    /// Reveals the line's series (and cell) in its viewer window.
    public func reveal(_ id: String) {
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
    /// titles first, for pasting into a spreadsheet: numbers with the decimal separator of `l10n`'s locale and no
    /// grouping (so Turkish Excel and Numbers read them as numbers), the CSV's precision, an empty ratio when
    /// red = 0, and text starting with = + - @ prefixed with ' (no formulas). `onlySelected`: just the selected lines
    /// (a series or condition line copies all its cells).
    public func tsv(l10n: L10n, onlySelected: Bool = false, header: Bool = true) -> String {
        let separator = l10n.locale.decimalSeparator ?? "."
        var out = header ? Column.allCases.map { Self.columnTitle($0, l10n) }.joined(separator: "\t") + "\n" : ""
        for section in sections {
            let whole = selection.contains(ResultsLine.condition(section.condition))
            for group in section.series {
                let groupPicked = whole || selection.contains(ResultsLine.series(group.key))
                for row in group.rows where !onlySelected || groupPicked
                    || selection.contains(ResultsLine.cell(group.key, row.cell)) {
                    out += Self.tsvLine(row, decimalSeparator: separator)
                }
            }
        }
        return out
    }

    /// One cell row as a tab-separated line.
    static func tsvLine(_ r: CellRow, decimalSeparator: String = ".") -> String {
        func number(_ v: Double) -> String {
            let s = AnalysisCSV.number(v)
            return decimalSeparator == "." ? s : s.replacingOccurrences(of: ".", with: decimalSeparator)
        }
        let fields = [tsvText(r.file), tsvText(r.seriesName), String(r.slice), String(r.cell), number(r.areaMicrons2),
                      String(r.yellow), String(r.red), String(r.black), String(r.total),
                      r.ratio.map(number) ?? "", tsvText(r.condition)]
        return fields.joined(separator: "\t") + "\n"
    }

    /// Text for a TSV field: tabs and line breaks become spaces, a leading = + - @ gets a ' (spreadsheets would run
    /// it as a formula).
    static func tsvText(_ s: String) -> String {
        var out = s
        if s.unicodeScalars.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) {
            out = String(String.UnicodeScalarView(s.unicodeScalars.map {
                $0 == "\t" || $0 == "\n" || $0 == "\r" ? " " : $0
            }))
        }
        if let first = out.first, "=+-@".contains(first) { out = "'" + out }
        return out
    }

    /// What Export CSV writes: the series and their cell rows as shown (scope and sort). `document` limits it to one
    /// file (File ▸ Export Results CSV… from a viewer window).
    public func exportContent(document: DocumentID? = nil) -> (items: [AnalysedSeries], rows: [CellRow]) {
        let groups = sections.flatMap(\.series).filter { document == nil || $0.key.document == document }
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

    public static func cell(_ key: ResultsSeriesKey, _ cell: Int) -> String { cellPrefix(key) + String(cell) }

    /// The common start of the cell ids of a series.
    static func cellPrefix(_ key: ResultsSeriesKey) -> String {
        "r" + separator + String(key.document.raw) + separator + String(key.series) + separator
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
