import AppKit
import OdakCore

/// The viewer window's results entry points (Analyze tab buttons, the registry's results commands).
extension WindowModel {
    /// Opens the results window (one per app), or brings it forward.
    public func showResultsWindow() {
        ResultsCenter.shared.showWindow()
    }

    /// The methods sheet (MethodsSheet board) of the analysis on screen, attached to this window. Falls back to
    /// the document's other analysed series; does nothing without any.
    public func showMethodsSheet() {
        guard let doc = document else { return }
        let center = ResultsCenter.shared
        var subjects = center.methodsSubjects(window: self)
        if doc.currentAnalysis == nil {
            subjects = doc.analysedSeries().map {
                MethodsSubject(file: $0.file, analysis: $0.analysis,
                               zStepMicrons: doc.file.series[$0.analysis.series].zStepMicrons.map(abs),
                               key: ResultsSeriesKey(document: doc.id, series: $0.analysis.series))
            }
        }
        guard !subjects.isEmpty, let parent = hostWindow else { return }
        MethodsSheetPresenter.present(MethodsModel(subjects: subjects), on: parent, l10n: ResultsCenter.appL10n,
                                      isCurrent: { [weak center] in center?.isCurrent(subjects) ?? true },
                                      changes: center.model.objectWillChange)
    }

    /// Shows `series` of `document` on its analysed slice in this window and reveals `cell` (Results ▸ Reveal in
    /// Viewer): once the series' overlay is built, the cell is selected and the view centred on it.
    public func revealCell(document id: DocumentID, series: Int, cell: Int?) {
        guard let doc = document, doc.id == id, doc.file.series.indices.contains(series) else { return }
        if selection != [series] || doc.selectedSeries != series { setSelection([series]) }
        Self.showAnalysedSlice(series, in: doc)
        if let analysis = doc.analysis(for: series) {
            ResultsCenter.shared.revealedCell = RevealedCell(document: id, series: series, cell: cell, z: analysis.z)
            if let cell { self.analysis.reveal(cell: cell, series: series) }
        }
        bridge.bringToFront(document: id)
    }

    /// Switches `doc` (showing `series`) to the slice its analysis was made on, out of a max projection.
    static func showAnalysedSlice(_ series: Int, in doc: OpenDocument) {
        guard doc.selectedSeries == series, let analysis = doc.analysis(for: series),
              analysis.z < doc.seriesInfo.depth else { return }
        if doc.projection == .max { doc.setProjection(.none) }
        if doc.z != analysis.z { try? doc.setZ(analysis.z) }
    }
}
