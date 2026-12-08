import XCTest
import SwiftUI
import OdakCore
@testable import OdakUI

/// Task C: the analysis commands declared in OdakCore for the UI tasks to bind: every name and summary has a Turkish
/// translation, and no shortcut collides with a command the app already has.
final class AnalysisCommandsUITests: XCTestCase {
    func testAnalysisCommandsAreTranslatedAndTheirShortcutsAreFree() {
        let tr = L10n(code: "tr"), en = L10n(code: "en")
        let taken = AppCommands.registry.all.filter { command in
            !AnalysisCommands.specs.contains { $0.id == command.id }
        }
        for spec in AnalysisCommands.specs {
            XCTAssertNotEqual(tr[spec.title], spec.title, "missing Turkish for “\(spec.title)”")
            XCTAssertNotEqual(tr[spec.summary], spec.summary, "missing Turkish for “\(spec.summary)”")
            XCTAssertEqual(en[spec.title], spec.title)
            if let shortcut = spec.shortcut {
                XCTAssertNil(taken.first { $0.shortcut == shortcut }, "\(spec.id): \(shortcut.display) is taken")
            }
            let shown = taken.filter { !$0.exposure.isDisjoint(with: [.palette, .menu]) }
            XCTAssertNil(shown.first { AppCommands.title($0, tr) == tr[spec.title] }, "\(spec.id): name taken in Turkish")
            XCTAssertNil(shown.first { AppCommands.title($0, en) == spec.title }, "\(spec.id): name taken")
        }
        XCTAssertEqual(tr["Analyze Puncta…"], "Noktacıkları Analiz Et…")
        XCTAssertEqual(UndoTitles.undo(.deleteCell, l10n: tr), "Hücre Silmeyi Geri Al")
        XCTAssertEqual(UndoTitles.redo(.changeThreshold, l10n: en), "Redo Change Threshold")
        XCTAssertEqual(KeyboardShortcut(AnalysisCommands.spec(AnalysisCommandID.analyze)!.shortcut!),
                       KeyboardShortcut("a", modifiers: [.command, .option]))
    }
}
