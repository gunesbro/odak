import Foundation

// Entry points the Analyze tab calls that other v1.1 tasks implement. Each is a no-op placeholder here; the task
// named in its comment replaces it (delete the placeholder when merging that task).
extension WindowModel {
    /// The results window (Show Results). D3
    func showResultsWindow() {}

    /// The methods sheet (Methods ⓘ, "Methods…" in the parameter help). D3
    func showMethodsSheet() {}

    /// Cell edit mode (Edit Cells, Click to Outline, Draw). D2
    func beginCellEditing() {}

    /// The red/green threshold helper (Adjust…, the first run with an unconfirmed preset). D2
    func showRatioHelper() {}
}
