import Foundation
import LIFRender

/// What an undoable change did, for the menu ("Undo Gamma Change") and MCP (`undo` names the step it undid).
/// `rawValue` is the English name; the UI words it per language.
public enum UndoAction: String, Codable, Sendable, CaseIterable {
    case visibility = "Channel Visibility"
    case gamma = "Gamma Change"
    case contrast = "Contrast Change"
    case colour = "Colour Change"
    case solo = "Solo"
    case palette = "Palette"
    case autoContrast = "Auto Contrast"
    case reset = "Reset"
    case paste = "Paste Settings"
    /// Several kinds of change at once.
    case displaySettings = "Display Settings Change"
    // Puncta analysis (cell edits and the red/green threshold).
    case deleteCell = "Delete Cell"
    case mergeCells = "Merge Cells"
    case splitCell = "Split Cell"
    case addCell = "Add Cell"
    case editCellOutline = "Edit Cell Outline"
    case changeThreshold = "Change Threshold"
    /// A batch analysis replaced the series' analysis.
    case batchAnalysis = "Batch Analysis"
    /// An explicit Analyze (the Analyze tab or MCP `analyze_puncta`) replaced the series' analysis.
    case analyzePuncta = "Analyze Puncta"
    /// Spots detected again in the same cells (live preview of spot size or sensitivity).
    case changeSpotDetection = "Change Spot Detection"

    /// The kind of change from `before` to `after` (one setting kind, or `displaySettings` for several).
    public static func inferred(from before: [ChannelSettings], to after: [ChannelSettings]) -> UndoAction {
        var kinds = Set<UndoAction>()
        for (a, b) in zip(before, after) {
            if a.visible != b.visible { kinds.insert(.visibility) }
            if a.gamma != b.gamma { kinds.insert(.gamma) }
            if a.min != b.min || a.max != b.max { kinds.insert(.contrast) }
            if a.lut != b.lut || a.customColor != b.customColor { kinds.insert(.colour) }
        }
        return kinds.count == 1 ? kinds.first! : .displaySettings
    }
}

/// A bounded undo/redo history of snapshots (small value types). Pure; the owner applies the snapshots.
///
/// `record(before)` is called with the state *before* each change. Inside `beginBatch()` … `endBatch()` only
/// the first change is recorded, so a slider drag is one step; a change recorded with `joinsBatch: false` (an
/// analysis that finishes during a drag) is its own step and leaves the batch's step alone. A change recorded with the same `coalescing` key
/// as the step on top of the stack (and nothing to redo) merges into that step too (a colour panel dragged
/// without a start/end). Any recorded change clears the redo history.
public struct UndoStack<State: Equatable> {
    public struct Entry {
        public let state: State
        public let action: UndoAction
        let coalescing: String?
    }

    public let limit: Int
    public private(set) var undoEntries: [Entry] = []
    public private(set) var redoEntries: [Entry] = []
    private var batchDepth = 0
    private var batchRecorded = false

    /// `limit`: the most steps kept (200 by default); older ones are dropped.
    public init(limit: Int = 200) {
        self.limit = max(1, limit)
    }

    public var canUndo: Bool { !undoEntries.isEmpty }
    public var canRedo: Bool { !redoEntries.isEmpty }
    /// The step `undo` would revert.
    public var undoAction: UndoAction? { undoEntries.last?.action }
    /// The step `redo` would apply again.
    public var redoAction: UndoAction? { redoEntries.last?.action }
    public var isBatching: Bool { batchDepth > 0 }

    /// Records the state before a change. `joinsBatch: false` keeps the change out of a batch in progress: it is
    /// always its own step (or merges by `coalescing`), and the batch still records its own first change.
    public mutating func record(_ before: State, action: UndoAction, coalescing: String? = nil,
                                joinsBatch: Bool = true) {
        if batchDepth > 0, joinsBatch {
            if batchRecorded { return }
            batchRecorded = true
        } else if let coalescing, redoEntries.isEmpty, undoEntries.last?.coalescing == coalescing {
            return
        }
        undoEntries.append(Entry(state: before, action: action, coalescing: coalescing))
        if undoEntries.count > limit { undoEntries.removeFirst(undoEntries.count - limit) }
        redoEntries.removeAll()
    }

    /// Starts a group of changes that undo as one step (calls nest).
    public mutating func beginBatch() {
        if batchDepth == 0 { batchRecorded = false }
        batchDepth += 1
    }

    /// Ends the group started by the matching `beginBatch()`.
    public mutating func endBatch() {
        batchDepth = max(0, batchDepth - 1)
    }

    /// Pops the last step; `current` goes onto the redo history. Returns the entry whose state to restore.
    public mutating func undo(current: State) -> Entry? {
        guard let entry = undoEntries.popLast() else { return nil }
        redoEntries.append(Entry(state: current, action: entry.action, coalescing: nil))
        endAnyBatch()
        return entry
    }

    /// Re-applies the last undone step; `current` goes back onto the undo history.
    public mutating func redo(current: State) -> Entry? {
        guard let entry = redoEntries.popLast() else { return nil }
        undoEntries.append(Entry(state: current, action: entry.action, coalescing: nil))
        endAnyBatch()
        return entry
    }

    public mutating func removeAll() {
        undoEntries.removeAll()
        redoEntries.removeAll()
    }

    /// Drops the undo and redo steps whose state matches (steps that no longer apply).
    public mutating func removeAll(where shouldRemove: (State) -> Bool) {
        undoEntries.removeAll { shouldRemove($0.state) }
        redoEntries.removeAll { shouldRemove($0.state) }
    }

    /// Undo or redo in the middle of a batch ends it: the next change starts a new step.
    private mutating func endAnyBatch() {
        if batchDepth > 0 { batchRecorded = false }
    }
}
