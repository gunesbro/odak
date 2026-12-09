import Foundation
import AppKit
import UniformTypeIdentifiers
import LIFKit
import LIFAnalysis
import OdakCore

/// The window's batch analysis (BatchAnalysis and BatchAnalysisDone boards): the choices of the Analyze tab in
/// multi-select (slice policy, cells, "Open Results when done") and its progress popover. The job itself is the
/// app's (`BatchJobCenter`); it runs on when this window closes its popover or switches series.
@MainActor
final class BatchAnalysisModel: ObservableObject {
    @Published var policy: SlicePolicy = .middle
    @Published var cells: AnalysisCellSource = .nuclei
    @Published var openResultsWhenDone = true
    /// The toolbar popover.
    @Published var showProgress = false

    /// The readable selected series, in order.
    func series(_ window: WindowModel) -> [Int] {
        guard let doc = window.document else { return [] }
        return window.selection.sorted().filter {
            doc.file.series.indices.contains($0) && doc.file.unreadable[doc.file.series[$0].id] == nil
        }
    }

    /// Why "Analyze N Series" can't start (nil: it can).
    func blocker(_ window: WindowModel) -> AnalyzeBlocker? {
        guard let doc = window.document else { return .noDocument }
        let list = series(window)
        if list.isEmpty { return .unreadable }
        // `OpenDocument.analyze` refuses the series on screen while it is shown as a max projection.
        if doc.projection == .max, doc.seriesInfo.depth > 1, list.contains(doc.selectedSeries) { return .maxProjection }
        if let field = window.analysis.parameterProblem { return .parameter(field) }
        return nil
    }

    /// The running (or paused) batch analysis of the window's document.
    func running(_ window: WindowModel) -> BatchAnalysisJob? {
        window.document.flatMap { window.jobs.runningAnalysis(of: $0.id) }
    }

    /// The job for the selection with the tab's preset, fields and roles.
    func spec(_ window: WindowModel) -> BatchAnalysisSpec? {
        let analysis = window.analysis
        guard let parameters = analysis.draftParameters else { return nil }
        let list = series(window)
        var roles: [Int: ChannelRoles] = [:]
        for s in list { roles[s] = analysis.roles(for: s) }
        return BatchAnalysisSpec(series: list, policy: policy, preset: analysis.preset, parameters: parameters,
                                 roles: roles, cells: cells)
    }

    /// Selected series that already have an analysis, and how many of those have cells edited or marked by hand.
    func existingResults(_ window: WindowModel) -> (analysed: Int, handEdited: Int) {
        guard let doc = window.document else { return (0, 0) }
        var analysed = 0, edited = 0
        for s in series(window) {
            guard !doc.isAnalysisStale(s), let a = doc.analysis(for: s) else { continue }
            analysed += 1
            if !a.cells.isEmpty, !a.edits.isEmpty || a.cellOrigin == .manual { edited += 1 }
        }
        return (analysed, edited)
    }

    /// "Analyze N Series" (and ⌥⌘A in multi-select). When some selected series already have results, a sheet asks
    /// first: Re-analyse All (default; hand-edited cells are kept and recounted, each replaced analysis is an undo
    /// step), Only Series Without Results, or Cancel.
    func requestStart(_ window: WindowModel, l10n: L10n) {
        guard window.document != nil, blocker(window) == nil, running(window) == nil else { return }
        let existing = existingResults(window)
        guard existing.analysed > 0 else {
            start(window)
            return
        }
        let total = series(window).count
        let alert = NSAlert()
        alert.messageText = Self.existingTitle(existing.analysed, of: total, l10n: l10n)
        alert.informativeText = Self.existingMessage(handEdited: existing.handEdited, l10n: l10n)
        alert.addButton(withTitle: l10n["Re-analyse All"])
        if existing.analysed < total { alert.addButton(withTitle: l10n["Only Series Without Results"]) }
        alert.addButton(withTitle: l10n["Cancel"])
        let onlyNew = existing.analysed < total
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self, weak window] response in
            guard let self, let window else { return }
            switch response {
            case .alertFirstButtonReturn: self.start(window, existing: .reanalyse)
            case .alertSecondButtonReturn where onlyNew: self.start(window, existing: .skip)
            default: break
            }
        }
        if let parent = window.hostWindow {
            alert.beginSheetModal(for: parent, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    /// "4 of 6 selected series already have results."
    static func existingTitle(_ analysed: Int, of total: Int, l10n: L10n) -> String {
        analysed == total ? l10n.format("All %lld selected series already have results.", total)
            : l10n.format("%lld of %lld selected series already have results.", analysed, total)
    }

    static func existingMessage(handEdited: Int, l10n: L10n) -> String {
        var text = handEdited == 0 ? "" : handEdited == 1 ? l10n["1 of them has hand-edited cells."]
            : l10n.format("%lld of them have hand-edited cells.", handEdited)
        if !text.isEmpty { text += " " }
        return text + l10n["Re-analysing keeps hand-edited cell outlines and recounts the puncta inside them. Each replaced analysis can be undone (Edit ▸ Undo)."]
    }

    /// Starts the batch and opens its popover. False when blocked or one is already running.
    @discardableResult
    func start(_ window: WindowModel, existing: BatchExistingPolicy = .reanalyse) -> Bool {
        guard let doc = window.document, blocker(window) == nil, running(window) == nil,
              var spec = spec(window) else { return false }
        spec.existing = existing
        guard let job = window.viewer.startBatchAnalysis(spec, document: doc) else { return false }
        showProgress = true
        let openResults = openResultsWhenDone
        Task { @MainActor [weak window] in
            await job.wait()
            guard openResults, job.state == .finished, job.counts.done > 0, let window else { return }
            window.showResultsWindow()
        }
        return true
    }

    /// Export CSV… of the finished popover: the results window's export (UTF-8 BOM, per-spot option, Replace /
    /// Keep Both, errors shown) limited to this document.
    func exportCSV(_ window: WindowModel, document: OpenDocument, l10n: L10n) {
        ResultsCenter.shared.exportCSV(l10n: l10n, parent: window.hostWindow, document: document.id)
    }
}

/// Turkish number suffixes for the board's wording ("6’dan 3’ü", "6 serinin 5’i", "kesit 4’te", "4.’sü"): the
/// suffix follows the last spoken word of the number (vowel harmony, voiceless final consonant).
enum TurkishNumber {
    enum Form { case possessive, locative, ablative, ordinalPossessive, possessiveLocative }

    /// The last word's last vowel and whether the word ends in a vowel or a voiceless consonant.
    private static func lastWord(_ n: Int) -> (vowel: Character, endsInVowel: Bool, voiceless: Bool) {
        let units: [(Character, Bool, Bool)] = [("ı", false, false), ("i", false, false), ("i", true, false),
                                                ("ü", false, true), ("ö", false, true), ("e", false, true),
                                                ("ı", true, false), ("i", true, false), ("i", false, false),
                                                ("u", false, false)]
        let tens: [(Character, Bool, Bool)] = [("ı", false, false), ("o", false, false), ("i", true, false),
                                               ("u", false, false), ("ı", false, true), ("i", true, false),
                                               ("ı", false, true), ("i", false, true), ("e", false, false),
                                               ("a", false, false)]
        let m = abs(n)
        if m == 0 { return units[0] }
        if m % 10 != 0 { return units[m % 10] }
        if m % 100 != 0 { return tens[(m / 10) % 10] }
        if m % 1000 != 0 { return ("ü", false, false) }          // yüz
        if m % 1_000_000 != 0 { return ("i", false, false) }     // bin
        return ("o", false, false)                               // milyon
    }

    private static func fourWay(_ v: Character) -> Character {
        switch v {
        case "a", "ı": return "ı"
        case "o", "u": return "u"
        case "ö", "ü": return "ü"
        default: return "i"
        }
    }

    private static func twoWay(_ v: Character) -> Character {
        "aıou".contains(v) ? "a" : "e"
    }

    /// `n` with the suffix, e.g. 3 → "3’ü", 6 → "6’dan" (ablative).
    static func word(_ n: Int, _ form: Form) -> String {
        let w = lastWord(n)
        let suffix: String
        switch form {
        case .possessive:
            suffix = (w.endsInVowel ? "s" : "") + String(fourWay(w.vowel))
        case .locative, .ablative:
            let base = (w.voiceless ? "t" : "d") + String(twoWay(w.vowel))
            suffix = form == .ablative ? base + "n" : base
        case .ordinalPossessive:
            // The ordinal (-ıncı) ends in a vowel: -sı / -si / -su / -sü.
            return "\(n).’s" + String(fourWay(w.vowel))
        case .possessiveLocative:
            let p = fourWay(w.vowel)
            suffix = (w.endsInVowel ? "s" : "") + String(p) + "nd" + String(twoWay(p))
        }
        return "\(n)’" + suffix
    }
}

extension L10n {
    /// A number for a sentence: plain in English, with its Turkish suffix in Turkish.
    func count(_ n: Int, _ form: TurkishNumber.Form) -> String {
        languageCode == "tr" ? TurkishNumber.word(n, form) : "\(n)"
    }
}
