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

    /// "Analyze N Series" (and ⌥⌘A in multi-select): starts the batch and opens its popover. False when blocked or
    /// one is already running.
    @discardableResult
    func start(_ window: WindowModel) -> Bool {
        guard let doc = window.document, blocker(window) == nil, running(window) == nil, let spec = spec(window),
              let job = window.viewer.startBatchAnalysis(spec, document: doc) else { return false }
        showProgress = true
        let openResults = openResultsWhenDone
        Task { @MainActor [weak window] in
            await job.wait()
            guard openResults, job.state == .finished, job.counts.done > 0, let window else { return }
            window.showResultsWindow()
        }
        return true
    }

    /// The batch's analysed series as one CSV (the results window's columns), saved where the user chooses.
    func exportCSV(_ job: BatchAnalysisJob, document: OpenDocument, l10n: L10n) {
        let done = Set(job.items.filter { $0.status == .done }.map(\.series))
        let items = document.analysedSeries().filter { done.contains($0.analysis.series) }
        guard !items.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = document.file.url.deletingPathExtension().lastPathComponent + " puncta.csv"
        panel.prompt = l10n["Export"]
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task.detached(priority: .userInitiated) {
                try? AnalysisCSV.cells(items).write(to: url, atomically: true, encoding: .utf8)
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) } else {
            panel.begin(completionHandler: finish)
        }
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
