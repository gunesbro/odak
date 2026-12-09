import AppKit
import Combine
import OdakCore

/// The outline view with the table's keys: Return reveals a cell row in the viewer and edits a series row's
/// condition label, ⌘Return always reveals, Space opens or closes a group, ⌘C copies.
final class ResultsOutlineView: NSOutlineView {
    var onReturn: (_ command: Bool) -> Void = { _ in }
    var onSpace: () -> Void = {}
    var onCopy: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onReturn(event.modifierFlags.contains(.command))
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

/// A series row's condition label editor; it knows its series, so a commit after the table reloaded (the row
/// gone or reused) still goes to the right series.
final class ResultsConditionBox: NSComboBox {
    var seriesID = ""
}

/// The results table: an `NSOutlineView` (small binary, draws only the rows in view, native keyboard navigation,
/// type-select, column sorting and accessibility). Conditions are the top level, series under them (summary rows,
/// bold, with an editable condition combo box offering the labels in use), cells under their series. State (sort,
/// collapsed groups, selection) lives in `ResultsModel`; this controller syncs both ways, touching only what changed.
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

    static let groupColor = ResultsPalette.dynamic(0x2a2a2c, 0xe6e6e9)
    static let conditionColumn = NSUserInterfaceItemIdentifier(ResultsModel.Column.condition.rawValue)

    let model: ResultsModel
    let outline = ResultsOutlineView()
    let scroll = NSScrollView()
    var l10n = L10n(code: "en")
    var locale = Locale(identifier: "en")
    /// Announces a notice (VoiceOver) and shows it in the status bar.
    var announce: (String) -> Void = { _ in }
    private var roots: [Node] = []
    private var shownRevision = -1
    private var syncing = false
    private var observation: AnyCancellable?
    private var pending = false
    /// The model state last applied to (or read from) the outline: only differences are applied.
    private var appliedSeries: Set<String>?
    private var appliedConditions: Set<String>?
    private var appliedSelection: Set<String> = []
    private var appliedCursor: String?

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
        outline.onReturn = { [weak self] command in self?.returnPressed(command: command) }
        outline.onSpace = { [weak self] in self?.toggleSelection() }
        outline.onCopy = { [weak self] in self?.copy(header: true) }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        let headerMenu = NSMenu()
        let original = NSMenuItem(title: "Original Order", action: #selector(originalOrder(_:)), keyEquivalent: "")
        original.target = self
        headerMenu.addItem(original)
        outline.headerView?.menu = headerMenu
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

    private var labelled = false

    func update(l10n: L10n, locale: Locale) {
        guard !labelled || l10n != self.l10n || locale != self.locale else { return }
        labelled = true
        self.l10n = l10n
        self.locale = locale
        for column in outline.tableColumns {
            guard let c = ResultsModel.Column(rawValue: column.identifier.rawValue) else { continue }
            column.title = ResultsModel.columnTitle(c, l10n)
            column.headerToolTip = column.title
        }
        outline.headerView?.menu?.items.first?.title = l10n["Original Order"]
        outline.setAccessibilityLabel(l10n["Results"])
        outline.reloadData()
        appliedSeries = nil
        appliedConditions = nil
        appliedSelection = []
        appliedCursor = nil
        applyState()
    }

    private func scheduleSync() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending = false
                self.sync()
            }
        }
    }

    /// Applies the model now (tests; otherwise once per main-actor turn after a change).
    func sync() {
        if model.revision != shownRevision { reload() } else { applyState() }
    }

    private func reload() {
        shownRevision = model.revision
        roots = model.sections.enumerated().map { si, section in
            let node = Node(id: ResultsLine.condition(section.condition), level: 0, section: si)
            node.children = section.series.enumerated().map { gi, group in
                let series = Node(id: ResultsLine.series(group.key), level: 1, section: si, group: gi)
                series.children = group.rows.enumerated().map { ri, row in
                    Node(id: ResultsLine.cell(group.key, row.cell), level: 2, section: si, group: gi, row: ri)
                }
                return series
            }
            return node
        }
        syncing = true
        outline.reloadData()
        syncing = false
        appliedSeries = nil
        appliedConditions = nil
        appliedSelection = []
        appliedCursor = nil
        applyState()
    }

    /// Expansion, selection and the sort indicator from the model, changing only what differs from the outline.
    private func applyState() {
        syncing = true
        defer { syncing = false }
        let series = model.collapsedSeries, conditions = model.collapsedConditions
        if series != appliedSeries || conditions != appliedConditions {
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            outline.beginUpdates()
            for root in roots where model.sections.indices.contains(root.section) {
                let open = !conditions.contains(model.sections[root.section].condition)
                if open {
                    if !outline.isItemExpanded(root) { outline.expandItem(root) }
                    applySeriesState(of: root)
                } else if outline.isItemExpanded(root) {
                    // Its series too: AppKit would otherwise reopen them as they were when the condition opens again.
                    outline.collapseItem(root, collapseChildren: true)
                }
            }
            outline.endUpdates()
            NSAnimationContext.endGrouping()
            appliedSeries = series
            appliedConditions = conditions
        }
        // Selection: one pass over the shown rows, only when the model's selection is not the outline's own.
        if model.selection != appliedSelection || model.cursor != appliedCursor {
            var rows = IndexSet()
            var cursorRow = -1
            if !model.selection.isEmpty || model.cursor != nil {
                for row in 0..<outline.numberOfRows {
                    guard let node = outline.item(atRow: row) as? Node else { continue }
                    if model.selection.contains(node.id) { rows.insert(row) }
                    if node.id == model.cursor { cursorRow = row }
                }
            }
            if rows != outline.selectedRowIndexes { outline.selectRowIndexes(rows, byExtendingSelection: false) }
            if cursorRow >= 0 {
                let visible = outline.rows(in: outline.visibleRect)
                if !(visible.location..<(visible.location + visible.length)).contains(cursorRow) {
                    outline.scrollRowToVisible(cursorRow)
                }
            }
            appliedSelection = model.selection
            appliedCursor = model.cursor
        }
        let descriptors = model.sort.map { [NSSortDescriptor(key: $0.column.rawValue, ascending: $0.ascending)] } ?? []
        if outline.sortDescriptors != descriptors { outline.sortDescriptors = descriptors }
    }

    /// Opens or closes the series of an open condition as the model says (a no-op for a series already so; AppKit's
    /// own state of a series under a just-reopened condition is not trusted).
    private func applySeriesState(of root: Node) {
        for series in root.children {
            if model.collapsedSeries.contains(series.id) {
                outline.collapseItem(series)
            } else if !outline.isItemExpanded(series) {
                outline.expandItem(series)
            }
        }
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
                var text = l10n.format("%lld series", section.series.count) + " · "
                    + l10n.format("%lld cells", section.cells)
                let sets = section.parameterSets
                if sets > 1 { text += "  ⚠︎ " + l10n.format("%lld parameter sets", sets) }
                let view = label(text, column, secondary: true, size: 11)
                if sets > 1 {
                    view.textField?.textColor = MethodsSheetController.warn
                    view.toolTip = l10n["The series in this condition were counted with different parameters; its pooled numbers mix methods."]
                }
                return view
            default: return nil
            }
        case 1:
            guard section.series.indices.contains(node.group) else { return nil }
            let g = section.series[node.group]
            if column == .condition { return conditionBox(g) }
            let text: String
            switch column {
            case .image: text = g.file
            case .series: text = g.seriesName
            case .slice: text = String(g.slice)
            case .cell: text = "Σ \(g.cells)"
            case .area: text = format.area(g.areaMicrons2)
            case .yellow: text = format.int(g.yellow)
            case .red: text = format.int(g.red)
            case .black: text = format.int(g.black)
            case .total: text = format.int(g.total)
            case .ratio: text = format.ratio(g.ratio)
            case .condition: text = g.condition
            }
            let warnings = column == .series ? Self.warningLines(g.source.item.analysis, l10n: l10n) : []
            let view = label(warnings.isEmpty ? text : "⚠︎ " + text, column,
                             weight: column == .image ? .medium : .semibold)
            if column == .cell { view.textField?.setAccessibilityLabel(l10n.format("%lld cells", g.cells)) }
            if !warnings.isEmpty {
                // Owner ruling R2: a saturated channel or a low-focus slice stays flagged with the numbers.
                view.textField?.textColor = MethodsSheetController.warn
                view.toolTip = warnings.joined(separator: "\n")
                view.textField?.setAccessibilityLabel(text + ". " + warnings.joined(separator: ". "))
            }
            return view
        default:
            guard section.series.indices.contains(node.group),
                  section.series[node.group].rows.indices.contains(node.row) else { return nil }
            let r = section.series[node.group].rows[node.row]
            switch column {
            // The file is on the series row; repeating it truncated on every cell row is noise (V6).
            case .image: return label("", column, secondary: true)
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

    /// The lasting quality warnings of a series (saturated channel, low-focus slice), worded for the results window.
    static func warningLines(_ a: SeriesAnalysis, l10n: L10n) -> [String] {
        a.warnings.compactMap { warning -> String? in
            switch warning {
            case let .saturated(channel, percent):
                return l10n.format("%@: %@ saturated — counts may be underestimated",
                                   AnalysisText.channelRoleName(channel, roles: a.roles, l10n: l10n),
                                   AnalysisText.percent(percent, l10n: l10n))
            case let .outOfFocus(relative, _):
                return l10n.format("Slice %lld looks out of focus (%@ of the stack’s best)", a.z + 1,
                                   AnalysisText.wholePercent(relative, l10n: l10n))
            case .noCells, .noPuncta:
                return nil
            }
        }
    }

    private func label(_ text: String, _ column: ResultsModel.Column, weight: NSFont.Weight = .regular,
                       secondary: Bool = false, size: CGFloat = 12) -> NSTableCellView {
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
        cell.toolTip = nil
        let field = cell.textField
        field?.stringValue = text
        field?.setAccessibilityLabel(nil)
        let numeric = ResultsColumns.isNumeric(column)
        field?.alignment = numeric ? .right : .left
        field?.font = numeric ? NSFont.monospacedDigitSystemFont(ofSize: size - 0.5, weight: weight)
                              : NSFont.systemFont(ofSize: size, weight: weight)
        field?.textColor = secondary ? NSColor.secondaryLabelColor : NSColor.labelColor
        return cell
    }

    private func conditionBox(_ group: ResultsModel.SeriesGroup) -> NSView {
        let id = NSUserInterfaceItemIdentifier("condition")
        let box = outline.makeView(withIdentifier: id, owner: nil) as? ResultsConditionBox ?? {
            let box = ResultsConditionBox()
            box.identifier = id
            box.controlSize = .small
            box.font = NSFont.systemFont(ofSize: 12)
            box.completes = true
            box.isButtonBordered = false
            box.target = self
            box.action = #selector(conditionEdited(_:))
            // Leaving the field saves too, not only Return.
            (box.cell as? NSComboBoxCell)?.sendsActionOnEndEditing = true
            return box
        }()
        box.seriesID = ResultsLine.series(group.key)
        box.removeAllItems()
        box.addItems(withObjectValues: model.conditionSuggestions)
        box.stringValue = group.condition
        box.toolTip = l10n["Existing labels"]
        box.setAccessibilityLabel(l10n.format("Condition label for %@", group.seriesName))
        return box
    }

    @objc func conditionEdited(_ sender: NSComboBox) {
        guard let box = sender as? ResultsConditionBox, case .series(let key)? = ResultsLine.parse(box.seriesID),
              let current = model.condition(of: key) else { return }
        let value = box.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != current else { return }
        model.setCondition(value, for: key)
        announce(l10n.format("Condition label set to %@", value.isEmpty ? l10n["the default"] : value))
    }

    /// Edit Condition Label…: focuses the series row's condition field.
    func editCondition(row: Int) {
        guard row >= 0, let node = outline.item(atRow: row) as? Node, node.level == 1,
              let column = outline.tableColumns.firstIndex(where: { $0.identifier == Self.conditionColumn }),
              let box = outline.view(atColumn: column, row: row, makeIfNecessary: true) as? NSComboBox else { return }
        outline.window?.makeFirstResponder(box)
    }

    // MARK: View → model

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !syncing else { return }
        var ids = Set<String>()
        for row in outline.selectedRowIndexes {
            if let node = outline.item(atRow: row) as? Node { ids.insert(node.id) }
        }
        let cursor = outline.selectedRow >= 0 ? (outline.item(atRow: outline.selectedRow) as? Node)?.id : nil
        // Recorded as applied, so the model's change notification does not walk the rows back.
        appliedSelection = ids
        appliedCursor = cursor ?? model.cursor
        model.selection = ids
        if let cursor { model.cursor = cursor }
    }

    func outlineViewItemDidExpand(_ notification: Notification) { expansionChanged(notification, expanded: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { expansionChanged(notification, expanded: false) }

    private func expansionChanged(_ notification: Notification, expanded: Bool) {
        guard !syncing, let node = notification.userInfo?["NSObject"] as? Node else { return }
        model.setExpanded(node.id, expanded)
        if node.level == 0, expanded {
            // AppKit reopens the children it remembers after this notification: the series are set to the model's
            // state on the next sync.
            appliedSeries = nil
        } else {
            appliedSeries = model.collapsedSeries
        }
        appliedConditions = model.collapsedConditions
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? Node else { return }
        model.reveal(node.id)
    }

    private func returnPressed(command: Bool) {
        guard outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
        if node.level == 1, !command {
            editCondition(row: outline.selectedRow)
        } else {
            model.reveal(node.id)
        }
    }

    private func toggleSelection() {
        guard outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node,
              node.level < 2 else { return }
        if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
    }

    private func copy(header: Bool) {
        ResultsCenter.copy(model.tsv(l10n: l10n, onlySelected: !model.selection.isEmpty, header: header))
    }

    // MARK: Menus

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
            item.representedObject = row
            return item
        }
        menu.addItem(item(l10n["Copy Row"], #selector(copyRows(_:))))
        let reveal = item(l10n["Reveal in Viewer"], #selector(revealClicked(_:)))
        reveal.isEnabled = node.level > 0
        menu.addItem(reveal)
        if node.level == 1 { menu.addItem(item(l10n["Edit Condition Label…"], #selector(editClicked(_:)))) }
        menu.addItem(.separator())
        menu.addItem(item(l10n["Export CSV…"], #selector(exportClicked(_:))))
        menu.autoenablesItems = false
    }

    @objc private func copyRows(_ sender: Any?) { copy(header: false) }

    @objc private func revealClicked(_ sender: NSMenuItem) {
        guard let row = sender.representedObject as? Int, let node = outline.item(atRow: row) as? Node else { return }
        model.reveal(node.id)
    }

    @objc private func editClicked(_ sender: NSMenuItem) {
        if let row = sender.representedObject as? Int { editCondition(row: row) }
    }

    @objc private func exportClicked(_ sender: Any?) {
        ResultsCenter.shared.exportCSV(l10n: l10n, parent: outline.window)
    }

    @objc private func originalOrder(_ sender: Any?) { model.sort = nil }
}
