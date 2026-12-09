import Foundation
import AppKit
import Combine
import OdakCore

/// Menu titles of Edit ▸ Undo / Redo for a document's next step ("Undo Gamma Change"). Every title is a literal
/// catalog key, so the localisation test sees them all.
public enum UndoTitles {
    public static func undo(_ action: UndoAction?, l10n: L10n) -> String {
        switch action {
        case nil: return l10n["Undo"]
        case .visibility?: return l10n["Undo Channel Visibility"]
        case .gamma?: return l10n["Undo Gamma Change"]
        case .contrast?: return l10n["Undo Contrast Change"]
        case .colour?: return l10n["Undo Colour Change"]
        case .solo?: return l10n["Undo Solo"]
        case .palette?: return l10n["Undo Palette"]
        case .autoContrast?: return l10n["Undo Auto Contrast"]
        case .reset?: return l10n["Undo Reset"]
        case .paste?: return l10n["Undo Paste Settings"]
        case .displaySettings?: return l10n["Undo Display Settings Change"]
        case .deleteCell?: return l10n["Undo Delete Cell"]
        case .mergeCells?: return l10n["Undo Merge Cells"]
        case .splitCell?: return l10n["Undo Split Cell"]
        case .addCell?: return l10n["Undo Add Cell"]
        case .editCellOutline?: return l10n["Undo Edit Cell Outline"]
        case .changeThreshold?: return l10n["Undo Change Threshold"]
        case .batchAnalysis?: return l10n["Undo Batch Analysis"]
        case .changeSpotDetection?: return l10n["Undo Change Spot Detection"]
        case .analyzePuncta?: return l10n["Undo Analyze Puncta"]
        }
    }

    public static func redo(_ action: UndoAction?, l10n: L10n) -> String {
        switch action {
        case nil: return l10n["Redo"]
        case .visibility?: return l10n["Redo Channel Visibility"]
        case .gamma?: return l10n["Redo Gamma Change"]
        case .contrast?: return l10n["Redo Contrast Change"]
        case .colour?: return l10n["Redo Colour Change"]
        case .solo?: return l10n["Redo Solo"]
        case .palette?: return l10n["Redo Palette"]
        case .autoContrast?: return l10n["Redo Auto Contrast"]
        case .reset?: return l10n["Redo Reset"]
        case .paste?: return l10n["Redo Paste Settings"]
        case .displaySettings?: return l10n["Redo Display Settings Change"]
        case .deleteCell?: return l10n["Redo Delete Cell"]
        case .mergeCells?: return l10n["Redo Merge Cells"]
        case .splitCell?: return l10n["Redo Split Cell"]
        case .addCell?: return l10n["Redo Add Cell"]
        case .editCellOutline?: return l10n["Redo Edit Cell Outline"]
        case .changeThreshold?: return l10n["Redo Change Threshold"]
        case .batchAnalysis?: return l10n["Redo Batch Analysis"]
        case .changeSpotDetection?: return l10n["Redo Change Spot Detection"]
        case .analyzePuncta?: return l10n["Redo Analyze Puncta"]
        }
    }
}

/// The undo state of a text editor that is first responder (a field being edited).
public struct TextUndoState: Equatable, Sendable {
    public var canUndo: Bool
    public var canRedo: Bool

    public init(canUndo: Bool, canRedo: Bool) {
        self.canUndo = canUndo
        self.canRedo = canRedo
    }
}

/// What Edit ▸ Undo / Redo show and do. Pure (tested).
public struct UndoMenuState: Equatable, Sendable {
    public var undoTitle: String
    public var undoEnabled: Bool
    public var redoTitle: String
    public var redoEnabled: Bool
    /// True: the items act on the text editor (responder chain), not on the document.
    public var routesToText: Bool

    /// `text` is non-nil while a text editor is first responder: then the text's own undo wins, with plain
    /// titles. Otherwise the document's next steps (nil: nothing to undo or redo), with named titles.
    public static func make(text: TextUndoState?, undo: UndoAction?, redo: UndoAction?, l10n: L10n) -> UndoMenuState {
        if let text {
            return UndoMenuState(undoTitle: UndoTitles.undo(nil, l10n: l10n), undoEnabled: text.canUndo,
                                 redoTitle: UndoTitles.redo(nil, l10n: l10n), redoEnabled: text.canRedo,
                                 routesToText: true)
        }
        return UndoMenuState(undoTitle: UndoTitles.undo(undo, l10n: l10n), undoEnabled: undo != nil,
                             redoTitle: UndoTitles.redo(redo, l10n: l10n), redoEnabled: redo != nil,
                             routesToText: false)
    }
}

/// Tracks whether the key window's first responder is a text editor, and its undo manager's state, for the Edit
/// menu. Event-driven (key-window notifications, KVO of `firstResponder`, undo-manager and text-change
/// notifications); publishes only when the state changes. No polling.
@MainActor
public final class TextUndoMonitor: ObservableObject {
    public static let shared = TextUndoMonitor()

    /// Non-nil while a text editor is the key window's first responder.
    @Published public private(set) var state: TextUndoState?

    private var observers: [NSObjectProtocol] = []
    private var responderObservation: NSKeyValueObservation?
    private weak var window: NSWindow?

    init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            .NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange,
            NSText.didChangeNotification, NSText.didEndEditingNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.refresh() }
            })
        }
        refresh()
    }

    /// The text-undo state of `window`'s first responder, or nil when it is not an editable text view.
    public static func state(for window: NSWindow?) -> TextUndoState? {
        guard let editor = window?.firstResponder as? NSTextView, editor.isEditable else { return nil }
        let manager = editor.undoManager
        return TextUndoState(canUndo: manager?.canUndo ?? false, canRedo: manager?.canRedo ?? false)
    }

    func refresh() {
        let key = NSApp?.keyWindow
        if key !== window {
            window = key
            responderObservation = key?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                guard let self else { return }
                Task { @MainActor in self.refresh() }
            }
        }
        let next = Self.state(for: key)
        if next != state { state = next }
    }
}
