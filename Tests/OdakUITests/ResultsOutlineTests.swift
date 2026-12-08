import XCTest
import AppKit
import LIFKit
import LIFRender
@testable import OdakCore
@testable import OdakUI

/// Task D3: the shipping AppKit table (`ResultsOutlineController`) driven like a person would: key events, header
/// sorting, disclosure, the condition combo box, the context menu; and the main thread with 5,000 rows on screen.
@MainActor
final class ResultsOutlineTests: XCTestCase {
    private typealias F = ResultsFixture
    private let en = L10n(code: "en")

    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The table of `model` in an on-screen window, the outline first responder.
    private func host(_ model: ResultsModel, size: CGSize = CGSize(width: 900, height: 600))
        -> (ResultsOutlineController, NSWindow) {
        _ = NSApplication.shared
        let controller = ResultsOutlineController(model: model)
        controller.update(l10n: en, locale: en.locale)
        let window = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: 40, y: 40), size: size),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.scroll.frame = CGRect(origin: .zero, size: size)
        window.contentView = controller.scroll
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(controller.outline)
        spin(0.1)
        return (controller, window)
    }

    private func key(_ code: UInt16, _ character: Int, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent {
        let chars = String(Character(UnicodeScalar(character)!))
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                windowNumber: window.windowNumber, context: nil, characters: chars,
                                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    private func down(_ window: NSWindow) -> NSEvent { key(125, NSDownArrowFunctionKey, in: window) }
    private func left(_ window: NSWindow) -> NSEvent { key(123, NSLeftArrowFunctionKey, in: window) }

    private func series(_ s: Int) -> ResultsSeriesKey { ResultsSeriesKey(document: DocumentID(raw: 1), series: s) }

    func testKeyboardSelectionDisclosureAndSortingGoThroughTheModel() {
        let model = ResultsWindowTests.smallModel()
        let (controller, window) = host(model)
        defer { window.orderOut(nil) }
        let outline = controller.outline
        XCTAssertEqual(outline.numberOfRows, 2 + 3 + 5, "everything open")
        XCTAssertEqual(outline.tableColumns.first?.title, "Image")

        // Arrow keys move the selection; the model follows.
        outline.keyDown(with: down(window))
        XCTAssertEqual(model.selection, [ResultsLine.condition("Control")])
        outline.keyDown(with: down(window))
        outline.keyDown(with: down(window))
        XCTAssertEqual(model.selection, [ResultsLine.cell(series(0), 1)])
        XCTAssertEqual(model.cursor, ResultsLine.cell(series(0), 1))
        // ← on a cell goes to its series (NSOutlineView), ← again closes it.
        outline.keyDown(with: left(window))
        XCTAssertEqual(model.selection, [ResultsLine.series(series(0))])
        outline.keyDown(with: left(window))
        XCTAssertTrue(model.collapsedSeries.contains(ResultsLine.series(series(0))))
        XCTAssertEqual(outline.numberOfRows, 8)
        // Space opens it again.
        outline.keyDown(with: key(49, 0x20, in: window))
        XCTAssertFalse(model.collapsedSeries.contains(ResultsLine.series(series(0))))
        XCTAssertEqual(outline.numberOfRows, 10)

        // ⌘A selects every row.
        outline.selectAll(nil)
        XCTAssertEqual(model.selection.count, 10)
        XCTAssertEqual(model.selectedSeries.count, 3)

        // The model's own changes reach the outline (collapse a condition, select a cell).
        model.collapsedConditions = ["Torin1"]
        controller.sync()
        XCTAssertEqual(outline.numberOfRows, 2 + 2 + 3)
        model.selection = [ResultsLine.cell(series(2), 1)]
        model.cursor = ResultsLine.cell(series(2), 1)
        controller.sync()
        XCTAssertEqual(outline.selectedRowIndexes.count, 1)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ResultsOutlineController.Node)?.id,
                       ResultsLine.cell(series(2), 1))
        // Opening the condition from the outline restores its series as they were.
        model.collapsedSeries = [ResultsLine.series(series(1))]
        controller.sync()
        outline.expandItem(outline.item(atRow: outline.numberOfRows - 1))
        controller.sync()
        XCTAssertTrue(model.collapsedConditions.isEmpty)
        XCTAssertEqual(outline.numberOfRows, 2 + 3 + 3, "Torin1 open, its series still closed")

        // Header click: sort descriptors → model sort, and "Original Order" back.
        outline.sortDescriptors = [NSSortDescriptor(key: "yellow", ascending: false)]
        XCTAssertEqual(model.sort, ResultsModel.Sort(column: .yellow, ascending: false))
        controller.sync()
        XCTAssertEqual(outline.sortDescriptors.first?.key, "yellow")
        model.sort = nil
        controller.sync()
        XCTAssertTrue(outline.sortDescriptors.isEmpty)
    }

    func testReturnRevealsCellsAndEditsSeriesConditions() {
        let model = ResultsWindowTests.smallModel()
        var revealed: [(ResultsSeriesKey, Int?)] = []
        model.onReveal = { revealed.append(($0, $1)) }
        let (controller, window) = host(model)
        defer { window.orderOut(nil) }
        let outline = controller.outline
        // Row 2 is cell 1 of series 0.
        outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        outline.keyDown(with: key(36, 0x0d, in: window))
        XCTAssertEqual(revealed.last?.0, series(0))
        XCTAssertEqual(revealed.last?.1, 1)
        // Return on a series row edits its condition; ⌘Return reveals it.
        outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        outline.keyDown(with: key(36, 0x0d, in: window))
        let editor = window.firstResponder as? NSTextView
        XCTAssertNotNil(editor, "the condition field is being edited")
        XCTAssertTrue((editor?.delegate as? NSComboBox) is ResultsConditionBox)
        outline.keyDown(with: key(36, 0x0d, modifiers: .command, in: window))
        XCTAssertEqual(revealed.last?.1, nil)
        XCTAssertEqual(revealed.count, 2)
    }

    /// I6: the combo box commits to its own series, even after the table was regrouped under it, and a label
    /// differing only in case joins the existing group.
    func testConditionComboBoxCommitsToItsSeries() throws {
        let model = ResultsWindowTests.smallModel()
        let (controller, window) = host(model)
        defer { window.orderOut(nil) }
        let outline = controller.outline
        let column = try XCTUnwrap(outline.tableColumns.firstIndex { $0.identifier.rawValue == "condition" })
        // Row 4: series 2 (Control).
        let box = try XCTUnwrap(outline.view(atColumn: column, row: 4, makeIfNecessary: true) as? ResultsConditionBox)
        XCTAssertEqual(box.seriesID, ResultsLine.series(series(2)))
        XCTAssertEqual(box.stringValue, "Control")
        XCTAssertEqual(box.objectValues as? [String], ["Control", "Torin1"])
        XCTAssertTrue((box.cell as? NSComboBoxCell)?.sendsActionOnEndEditing ?? false, "leaving the field saves")
        // The model changes under the field before it commits and before the table reloads (another series
        // relabelled, a re-sort): the row indices of the shown table no longer match the model.
        box.stringValue = "torin1"
        model.setCondition("Bafilomycin", for: series(0))
        model.sort = ResultsModel.Sort(column: .condition, ascending: true)
        controller.conditionEdited(box)
        XCTAssertEqual(model.condition(of: series(2)), "Torin1", "its own series, matched case-insensitively")
        XCTAssertEqual(model.condition(of: series(0)), "Bafilomycin")
        XCTAssertEqual(model.sections.map(\.condition), ["Bafilomycin", "Torin1"])
        controller.sync()
        XCTAssertEqual(controller.outline.numberOfRows, 2 + 3 + 5)
    }

    func testContextMenuHasRowActions() {
        let model = ResultsWindowTests.smallModel()
        let (controller, window) = host(model)
        defer { window.orderOut(nil) }
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)   // no clicked row: nothing
        XCTAssertEqual(menu.items.count, 0)
        XCTAssertEqual(controller.outline.headerView?.menu?.items.first?.title, "Original Order")
    }

    /// 5,000 cell rows on screen, driven by real key events: every step is a short main-thread job, including the
    /// first selection after opening all 5,000 rows, a ⌘A over all of them and the copy.
    func testMainActorStaysResponsiveWith5000Rows() throws {
        var sources: [ResultsSource] = []
        for s in 0..<10 {
            let a = F.analysis(series: s, name: "series \(s)", cells: F.counts(500, yellow: 10, red: 10, seed: s),
                               width: 1024, height: 1024)
            sources.append(F.source(a, condition: ["Control", "Bafilomycin", "Torin1"][s % 3]))
        }
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        let model = center.model
        let content = ResultsContentController(center: center)
        content.update(l10n: en, locale: en.locale)
        let window = SnapshotWindow(contentRect: CGRect(x: 40, y: 40, width: 1280, height: 820), styleMask: [.titled],
                                    backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        content.view.frame = CGRect(x: 0, y: 0, width: 1280, height: 820)
        window.contentView = content.view
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let outline = content.table.outline
        window.makeFirstResponder(outline)

        let beat = Beat()
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in beat.tick() }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }

        var worst: [String: TimeInterval] = [:]
        func step(_ name: String, _ action: () -> Void) {
            let start = ProcessInfo.processInfo.systemUptime
            action()
            content.table.sync()
            content.refresh()
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            worst[name] = max(worst[name] ?? 0, ProcessInfo.processInfo.systemUptime - start)
            spin(0.03)
        }
        step("load") { model.setSources(sources) }
        XCTAssertEqual(model.cellCount, 5000)
        XCTAssertEqual(outline.numberOfRows, 3 + 10 + 5000)
        for (column, ascending) in [("yellow", true), ("image", true), ("ratio", false), ("area", true)] {
            step("sort") { outline.sortDescriptors = [NSSortDescriptor(key: column, ascending: ascending)] }
        }
        step("collapse") { model.collapsedSeries = Set(model.sections.flatMap { $0.series.map { ResultsLine.series($0.key) } }) }
        step("expand") { model.collapsedSeries = [] }
        step("first selection") { outline.keyDown(with: down(window)) }
        for _ in 0..<50 { step("arrow") { outline.keyDown(with: down(window)) } }
        step("select all") { outline.selectAll(nil) }
        step("copy") { outline.copy(nil) }
        spin(0.2)
        let gaps = Array(beat.gaps.dropFirst())
        let slow = gaps.filter { $0 > 0.25 }
        print("RESULTS-HEARTBEAT 5000 rows: worst step \(worst.mapValues { Int($0 * 1000) }) ms, "
              + "max gap \(Int((gaps.max() ?? 0) * 1000)) ms, gaps over 250 ms \(slow.map { Int($0 * 1000) })")
        XCTAssertEqual(model.selection.count, 3 + 10 + 5000)
        XCTAssertLessThan(worst["first selection"] ?? 1, 0.3)
        XCTAssertLessThan(worst["arrow"] ?? 1, 0.1)
        XCTAssertLessThan(worst["sort"] ?? 1, 0.5)
        XCTAssertLessThan(worst["select all"] ?? 1, 0.5)
        XCTAssertLessThanOrEqual(slow.count, 1, "at most one gap over 250 ms in the whole run")
        XCTAssertGreaterThan(gaps.count, 20, "the heartbeat ran")
    }
}

/// The heartbeat's ticks (main run loop timer; main thread only).
final class Beat: @unchecked Sendable {
    private(set) var gaps: [TimeInterval] = []
    private var last = ProcessInfo.processInfo.systemUptime

    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        gaps.append(now - last)
        last = now
    }
}
