import Foundation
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
        }
    }
}
