import SwiftUI
import AppKit
import Combine
import OdakCore

/// The results table: an `NSOutlineView` (AppKit keeps the binary small, draws only the rows in view and brings
/// keyboard navigation, type-select, column sorting and accessibility with it). Conditions are the top level,
/// series under them (summary rows, bold, with an editable condition combo box offering the labels in use), cells
/// under their series. ↑/↓ move, ←/→ collapse/expand, Space toggles, Return or a double-click reveals the row in
/// the viewer, ⌘C copies the selected rows (all rows when none), the context menu has Copy Row, Reveal in Viewer
/// and Export CSV…. State (sort, collapsed groups, selection) lives in `ResultsModel`.
struct ResultsTableView: NSViewRepresentable {
    let model: ResultsModel

    func makeCoordinator() -> ResultsOutlineController { ResultsOutlineController(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.l10n = context.environment.l10n
        context.coordinator.locale = context.environment.locale
        return context.coordinator.scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(l10n: context.environment.l10n, locale: context.environment.locale)
    }
}

/// The outline view with the table's keys.
final class ResultsOutlineView: NSOutlineView {
    var onReturn: () -> Void = {}
    var onSpace: () -> Void = {}
    var onCopy: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onReturn()
        case 49: onSpace()
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { onCopy() }
}

/// Condition rows get the board's group tint; series rows a line under them.
final class ResultsRowView: NSTableRowView {
    var level = 2

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if level == 0 {
            ResultsOutlineController.groupColor.setFill()
            bounds.fill()
        }
        if level < 2 {
            NSColor.separatorColor.setFill()
            NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        }
    }
}

@MainActor
final class ResultsOutlineController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    final class Node: NSObject {
        let id: String
        let level: Int
        let section: Int
        let group: Int
        let row: Int
        var children: [Node] = []

        init(id: String, level: Int, section: Int, group: Int = 0, row: Int = 0) {
            self.id = id
            self.level = level
            self.section = section
            self.group = group
            self.row = row
        }
    }

    static let groupColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ResultsPalette.hex(0x2a2a2c) : ResultsPalette.hex(0xe6e6e9)
    }

    let model: ResultsModel
    let outline = ResultsOutlineView()
    let scroll = NSScrollView()
    var l10n = L10n(code: "en")
    var locale = Locale(identifier: "en")
    private var roots: [Node] = []
    private var nodes: [String: Node] = [:]
    private var shownRevision = -1
    private var syncing = false
    private var observation: AnyCancellable?
    private var pending = false
    /// The collapsed sets last applied to the outline (expansion is redone only when they change).
    private var appliedCollapse: (series: Set<String>, conditions: Set<String>)?

    init(model: ResultsModel) {
        self.model = model
        super.init()
        for column in ResultsModel.Column.allCases {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            let width = ResultsColumns.width(column)
            c.width = width
            c.minWidth = column == .image ? width : min(width, 36)
            c.resizingMask = column == .image ? .autoresizingMask : .userResizingMask
            c.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            c.headerCell.alignment = ResultsColumns.isNumeric(column) ? .right : .left
            outline.addTableColumn(c)
        }
        outline.outlineTableColumn = outline.tableColumns.first
        outline.style = .plain
        // One row height for every row: AppKit then never measures rows one by one (thousands of cells).
        outline.rowHeight = 22
        outline.indentationPerLevel = 6
        outline.intercellSpacing = NSSize(width: ResultsColumns.gap, height: 0)
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.autosaveExpandedItems = false
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.onReturn = { [weak self] in self?.revealSelection() }
        outline.onSpace = { [weak self] in self?.toggleSelection() }
        outline.onCopy = { [weak self] in self?.copy(header: true) }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        observation = model.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSync() }
        }
        reload()
    }

    // MARK: Model → view

    func update(l10n: L10n, locale: Locale) {
        let changed = l10n != self.l10n || locale != self.locale
        self.l10n = l10n
        self.locale = locale
        if changed || outline.tableColumns.first?.headerCell.stringValue.isEmpty == true {
            for column in outline.tableColumns {
                guard let c = ResultsModel.Column(rawValue: column.identifier.rawValue) else { continue }
                column.title = ResultsModel.columnTitle(c, l10n)
                column.headerToolTip = column.title
            }
            outline.setAccessibilityLabel(l10n["Results"])
            outline.reloadData()
            applyState()
        }
    }

    private func scheduleSync() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending = false
                if self.model.revision != self.shownRevision { self.reload() } else { self.applyState() }
            }
        }
    }

    private func reload() {
        shownRevision = model.revision
        var map: [String: Node] = [:]
        roots = model.sections.enumerated().map { si, section in
            let node = Node(id: ResultsLine.condition(section.condition), level: 0, section: si)
            node.children = section.series.enumerated().map { gi, group in
                let series = Node(id: ResultsLine.series(group.key), level: 1, section: si, group: gi)
                series.children = group.rows.enumerated().map { ri, row in
                    let cell = Node(id: ResultsLine.cell(group.key, row.cell), level: 2, section: si, group: gi, row: ri)
                    map[cell.id] = cell
                    return cell
                }
                map[series.id] = series
                return series
            }
            map[node.id] = node
            return node
        }
        nodes = map
        syncing = true
        outline.reloadData()
        syncing = false
        appliedCollapse = nil
        applyState()
    }

    /// Expansion, selection and the sort indicator from the model.
    private func applyState() {
        syncing = true
        defer { syncing = false }
        let collapse = (series: model.collapsedSeries, conditions: model.collapsedConditions)
        if appliedCollapse?.series != collapse.series || appliedCollapse?.conditions != collapse.conditions {
            appliedCollapse = collapse
            for root in roots {
                let rootOpen = !(model.sections.indices.contains(root.section)
                                 && collapse.conditions.contains(model.sections[root.section].condition))
                // A series' state is set while its condition is open, then the condition is closed if it should be.
                if !outline.isItemExpanded(root) { outline.expandItem(root) }
                for series in root.children {
                    let open = !collapse.series.contains(series.id)
                    if open != outline.isItemExpanded(series) {
                        if open { outline.expandItem(series) } else { outline.collapseItem(series) }
                    }
                }
                if !rootOpen { outline.collapseItem(root) }
            }
        }
        var rows = IndexSet()
        for id in model.selection {
            if let node = nodes[id] {
                let row = outline.row(forItem: node)
                if row >= 0 { rows.insert(row) }
            }
        }
        if rows != outline.selectedRowIndexes { outline.selectRowIndexes(rows, byExtendingSelection: false) }
        if let cursor = model.cursor, let node = nodes[cursor] {
            let row = outline.row(forItem: node)
            let visible = outline.rows(in: outline.visibleRect)
            if row >= 0, !(visible.location..<(visible.location + visible.length)).contains(row) {
                outline.scrollRowToVisible(row)
            }
        }
        let descriptors = model.sort.map { [NSSortDescriptor(key: $0.column.rawValue, ascending: $0.ascending)] } ?? []
        if outline.sortDescriptors != descriptors { outline.sortDescriptors = descriptors }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        ((item as? Node)?.level ?? 2) < 2
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !syncing else { return }
        let first = outlineView.sortDescriptors.first
        model.sort = first.flatMap { d in
            d.key.flatMap(ResultsModel.Column.init(rawValue:)).map { ResultsModel.Sort(column: $0, ascending: d.ascending) }
        }
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let view = ResultsRowView()
        view.level = (item as? Node)?.level ?? 2
        return view
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node, let tableColumn,
              let column = ResultsModel.Column(rawValue: tableColumn.identifier.rawValue),
              model.sections.indices.contains(node.section) else { return nil }
        let section = model.sections[node.section]
        let format = ResultsFormat(locale: locale)
        switch node.level {
        case 0:
            switch column {
            case .image: return label(section.condition, column, weight: .semibold)
            case .series:
                return label(l10n.format("%lld series", section.series.count) + " · "
                             + l10n.format("%lld cells", section.cells), column, secondary: true, size: 11)
            default: return nil
            }
        case 1:
            guard section.series.indices.contains(node.group) else { return nil }
            let group = section.series[node.group]
            let s = group.summary
            if column == .condition { return conditionBox(group) }
            let text: String
            switch column {
            case .image: text = s.file
            case .series: text = s.seriesName
            case .slice: text = String(s.slice)
            case .cell: text = "Σ \(s.cells)"
            case .area: text = format.area(s.areaMicrons2)
            case .yellow: text = format.int(s.yellow)
            case .red: text = format.int(s.red)
            case .black: text = format.int(s.black)
            case .total: text = format.int(s.total)
            case .ratio: text = format.ratio(s.ratio)
            case .condition: text = s.condition
            }
            return label(text, column, weight: column == .image ? .medium : .semibold)
        default:
            guard section.series.indices.contains(node.group),
                  section.series[node.group].rows.indices.contains(node.row) else { return nil }
            let r = section.series[node.group].rows[node.row]
            switch column {
            case .image: return label(r.file, column, secondary: true)
            case .series: return label(r.seriesName, column, secondary: true)
            case .slice: return label(String(r.slice), column, secondary: true)
            case .cell: return label(String(r.cell), column)
            case .area: return label(format.area(r.areaMicrons2), column)
            case .yellow: return label(format.int(r.yellow), column)
            case .red: return label(format.int(r.red), column)
            case .black: return label(format.int(r.black), column)
            case .total: return label(format.int(r.total), column)
            case .ratio: return label(format.ratio(r.ratio), column)
            case .condition: return label(r.condition, column, secondary: true)
            }
        }
    }

    private func label(_ text: String, _ column: ResultsModel.Column, weight: NSFont.Weight = .regular,
                       secondary: Bool = false, size: CGFloat = 12) -> NSView {
        let id = NSUserInterfaceItemIdentifier("label")
        let cell = outline.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let field = NSTextField(labelWithString: "")
            field.lineBreakMode = .byTruncatingTail
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        let field = cell.textField
        field?.stringValue = text
        let numeric = ResultsColumns.isNumeric(column)
        field?.alignment = numeric ? .right : .left
        field?.font = numeric ? NSFont.monospacedDigitSystemFont(ofSize: size - 0.5, weight: weight)
                              : NSFont.systemFont(ofSize: size, weight: weight)
        field?.textColor = secondary ? NSColor.secondaryLabelColor : NSColor.labelColor
        return cell
    }

    private func conditionBox(_ group: ResultsModel.SeriesGroup) -> NSView {
        let id = NSUserInterfaceItemIdentifier("condition")
        let box = outline.makeView(withIdentifier: id, owner: nil) as? NSComboBox ?? {
            let box = NSComboBox()
            box.identifier = id
            box.controlSize = .small
            box.font = .systemFont(ofSize: 12)
            box.completes = true
            box.isButtonBordered = false
            box.target = self
            box.action = #selector(conditionEdited(_:))
            return box
        }()
        box.removeAllItems()
        box.addItems(withObjectValues: model.conditionSuggestions)
        box.stringValue = group.summary.condition
        box.toolTip = l10n["Existing labels"]
        box.setAccessibilityLabel(l10n.format("Condition label for %@", group.summary.seriesName))
        return box
    }

    @objc private func conditionEdited(_ sender: NSComboBox) {
        let row = outline.row(for: sender)
        guard row >= 0, let node = outline.item(atRow: row) as? Node,
              case .series(let key)? = ResultsLine.parse(node.id) else { return }
        let value = sender.stringValue
        guard value.trimmingCharacters(in: .whitespacesAndNewlines)
                != model.sections[node.section].series[node.group].summary.condition else { return }
        model.setCondition(value, for: key)
    }

    // MARK: View → model

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !syncing else { return }
        var ids = Set<String>()
        for row in outline.selectedRowIndexes {
            if let node = outline.item(atRow: row) as? Node { ids.insert(node.id) }
        }
        syncing = true
        model.selection = ids
        if outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node {
            model.cursor = node.id
        }
        syncing = false
    }

    func outlineViewItemDidExpand(_ notification: Notification) { expansionChanged(notification, expanded: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { expansionChanged(notification, expanded: false) }

    private func expansionChanged(_ notification: Notification, expanded: Bool) {
        guard !syncing, let node = notification.userInfo?["NSObject"] as? Node else { return }
        model.setExpanded(node.id, expanded)
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? Node else { return }
        model.reveal(node.id)
    }

    private func revealSelection() {
        guard outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
        model.reveal(node.id)
    }

    private func toggleSelection() {
        guard outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node,
              node.level < 2 else { return }
        if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
    }

    private func copy(header: Bool) {
        ResultsCenter.copy(model.tsv(l10n: l10n, onlySelected: !model.selection.isEmpty, header: header))
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? Node else { return }
        if !outline.selectedRowIndexes.contains(row) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        menu.addItem(item(l10n["Copy Row"], #selector(copyRows(_:))))
        let reveal = item(l10n["Reveal in Viewer"], #selector(revealClicked(_:)))
        reveal.isEnabled = node.level > 0
        reveal.representedObject = node.id
        menu.addItem(reveal)
        menu.addItem(.separator())
        menu.addItem(item(l10n["Export CSV…"], #selector(exportClicked(_:))))
        menu.autoenablesItems = false
    }

    @objc private func copyRows(_ sender: Any?) { copy(header: false) }

    @objc private func revealClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.reveal(id) }
    }

    @objc private func exportClicked(_ sender: Any?) {
        ResultsCenter.shared.exportCSV(l10n: l10n, parent: outline.window)
    }
}
