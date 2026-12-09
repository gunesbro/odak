import Foundation
import Combine
import LIFKit
import LIFAnalysis
import OdakCore

/// One analysed series the methods sheet describes.
public struct MethodsSubject: Sendable {
    public var file: String
    public var analysis: SeriesAnalysis
    /// Z step, µm (the parameter table's "z 3.00 µm"); nil when unknown.
    public var zStepMicrons: Double?
    /// Where the analysis lives (to tell when it changed under an open sheet); nil in tests.
    public var key: ResultsSeriesKey?

    public init(file: String, analysis: SeriesAnalysis, zStepMicrons: Double? = nil, key: ResultsSeriesKey? = nil) {
        self.file = file
        self.analysis = analysis
        self.zStepMicrons = zStepMicrons
        self.key = key
    }

    public init(_ source: ResultsSource) {
        self.init(file: source.item.file, analysis: source.item.analysis, zStepMicrons: source.zStepMicrons,
                  key: source.key)
    }
}

/// The methods sheet's state (MethodsSheet board): which analyses it describes and in which language. Series
/// analysed with the same parameters (preset, puncta and segmentation values, channel roles, cell origin) are
/// described together: what differs between them (slices, pixel sizes, Odak versions, dates) is written as ranges
/// and their manual edits are added up (`MethodsText.paragraph(for: [SeriesAnalysis])`), so the text holds for each
/// of them. Series with other parameters get their own entry ("choice"); `allChoicesText` describes every choice.
@MainActor
public final class MethodsModel: ObservableObject {
    public struct Choice: Identifiable, Sendable {
        public let id: Int
        public let subjects: [MethodsSubject]
        public var analyses: [SeriesAnalysis] { subjects.map(\.analysis) }
        /// The first analysis with the edits of all summed (cell lines and the edit line).
        public var analysis: SeriesAnalysis {
            var a = subjects[0].analysis
            a.edits = MethodsText.SeriesFacts(analyses).edits
            return a
        }
        public var zStepMicrons: Double? { subjects.count == 1 ? subjects[0].zStepMicrons : nil }
    }

    public enum Language: String, CaseIterable, Sendable { case en, tr }

    public let subjects: [MethodsSubject]
    public let choices: [Choice]
    public var choiceIndex = 0 { willSet { objectWillChange.send() } }
    /// The paragraph's language (English by default: methods are mostly written in English).
    public var language: Language = .en { willSet { objectWillChange.send() } }

    /// `subjects` must not be empty.
    public init(subjects: [MethodsSubject]) {
        self.subjects = subjects
        choices = Self.group(subjects)
    }

    public var current: Choice { choices[min(max(choiceIndex, 0), choices.count - 1)] }
    public var analysis: SeriesAnalysis { current.analysis }

    /// Preset names of the subjects, in order, without repeats.
    public var presetNames: [String] {
        var seen = Set<String>()
        return subjects.map(\.analysis.presetName).filter { seen.insert($0).inserted }
    }

    public var presetsDiffer: Bool { presetNames.count > 1 }

    public func paragraph(_ language: Language? = nil) -> String {
        Self.paragraph(for: current.analyses, language: language ?? self.language)
    }

    /// The paragraph and the reference list of the current choice (the sheet's Copy Methods Text).
    public func fullText(_ language: Language? = nil) -> String {
        Self.withReferences(paragraph(language), language ?? self.language)
    }

    /// Every choice: one paragraph each, headed by the series it covers and its preset and red/green threshold, then
    /// the references once (Copy Methods Text without the sheet, when the series differ in parameters).
    public func allChoicesText(_ language: Language = .en, l10n: L10n) -> String {
        guard choices.count > 1 else { return fullText(language) }
        let parts = choices.map { choice -> String in
            let names = choice.subjects.map { "\($0.analysis.seriesName) (\($0.file))" }.joined(separator: ", ")
            let head = l10n.format("Series %@ — preset %@, rThresh %@:", names, choice.analyses[0].presetName,
                                   MethodsText.decimal(choice.analyses[0].parameters.rThresh, 2))
            return head + "\n" + Self.paragraph(for: choice.analyses, language: language)
        }
        return Self.withReferences(parts.joined(separator: "\n\n"), language)
    }

    public static func paragraph(for analyses: [SeriesAnalysis], language: Language) -> String {
        language == .tr ? MethodsWording.turkishParagraph(for: analyses) : MethodsText.paragraph(for: analyses)
    }

    static func withReferences(_ text: String, _ language: Language) -> String {
        text + (language == .tr ? "\n\nKaynaklar\n" : "\n\nReferences\n")
            + MethodsText.references.map(\.citation).joined(separator: "\n")
    }

    struct Key: Equatable {
        var parameters: PunctaParameters
        var segmentation: SegmentationParameters
        var roles: ChannelRoles
        var origin: CellOrigin
        var preset: String

        init(_ a: SeriesAnalysis) {
            parameters = a.parameters
            segmentation = a.segmentation
            roles = a.roles
            origin = a.cellOrigin
            preset = a.presetName
        }
    }

    static func group(_ subjects: [MethodsSubject]) -> [Choice] {
        var keys: [Key] = []
        var members: [[MethodsSubject]] = []
        for s in subjects {
            let key = Key(s.analysis)
            if let i = keys.firstIndex(of: key) {
                members[i].append(s)
            } else {
                keys.append(key)
                members.append([s])
            }
        }
        return members.enumerated().map { Choice(id: $0.offset, subjects: $0.element) }
    }
}

/// The methods sheet's localised wording that the core does not have (cell lines, the edit line) and the Turkish
/// paragraph. Numbers are written as in the paragraph and the CSV ("." decimals) in every language.
enum MethodsWording {
    static func channel(_ index: Int?, _ l10n: L10n) -> String {
        index.map { l10n.format("Ch%lld", $0 + 1) } ?? "—"
    }

    static func cellLines(_ a: SeriesAnalysis, _ l10n: L10n) -> [String] {
        let s = a.segmentation
        switch a.cellOrigin {
        case .nuclei:
            let border = s.discardBorderNuclei ? l10n["border objects discarded"] : l10n["border objects kept"]
            return [
                l10n.format("Nuclei (%@): Gaussian smoothing, Otsu two-class global threshold, holes filled, declumped by intensity, %@, diameter %@–%@ µm",
                            channel(a.roles.nuclei, l10n), border, MethodsText.number(s.nucleusDiameterMicrons.lowerBound),
                            MethodsText.number(s.nucleusDiameterMicrons.upperBound)),
                l10n.format("Cells: Propagation from each nucleus over (mRFP + GFP) / 2, λ %@, bounded by an Otsu foreground mask",
                            MethodsText.number(s.propagationLambda)),
            ]
        case .manual:
            var lines = [l10n["Cells marked by hand (no nuclear channel)"]]
            if a.edits.addedByClick > 0 {
                lines.append(l10n.format("%lld outlined from a click by propagation over (mRFP + GFP) / 2, λ %@, within %@ µm",
                                         a.edits.addedByClick, MethodsText.number(s.propagationLambda),
                                         MethodsText.number(s.maxClickRadiusMicrons)))
            }
            if a.edits.addedByDrawing > 0 {
                lines.append(l10n.format("%lld drawn by hand", a.edits.addedByDrawing))
            }
            return lines
        }
    }

    /// The manual-edit line (the board's pencil line). Odak cannot know whether anyone reviewed the cells, so it
    /// only says what was changed.
    static func editLine(_ a: SeriesAnalysis, _ l10n: L10n) -> String {
        let e = a.edits
        var parts: [String] = []
        func add(_ n: Int, _ one: String, _ many: String) {
            if n > 0 { parts.append(l10n.format(n == 1 ? one : many, n)) }
        }
        add(e.deleted, "%lld cell removed", "%lld cells removed")
        add(e.merged, "%lld merge", "%lld merges")
        add(e.split, "%lld cell split", "%lld cells split")
        if a.cellOrigin == .nuclei { add(e.added, "%lld cell added", "%lld cells added") }
        add(e.outlinesEdited, "%lld outline redrawn", "%lld outlines redrawn")
        guard !parts.isEmpty else { return l10n["No cell outlines were changed by hand"] }
        return l10n.format("Changed by hand: %@", parts.joined(separator: ", "))
    }

    struct ParameterRow {
        let label: String
        let value: String
        let key: String
    }

    /// The parameter table (the core's, worded in the UI language); the preset row says when its red/green threshold
    /// was confirmed in the ratio helper.
    static func parameterRows(_ analyses: [SeriesAnalysis], zStepMicrons: Double?, _ l10n: L10n,
                              presets: AnalysisPresetStore = .shared) -> [ParameterRow] {
        let localized: MethodsText.Localizer = { l10n[$0] }
        return MethodsText.parameters(for: analyses, zStepMicrons: zStepMicrons, localized: localized).map { row in
            var value = row.value
            if row.key == "preset", presets.preset(named: value)?.rThreshConfirmed == true {
                value += " " + l10n["(rThresh confirmed)"]
            }
            return ParameterRow(label: row.label, value: value, key: row.key)
        }
    }

    static func steps(_ a: SeriesAnalysis, _ l10n: L10n) -> [String] {
        MethodsText.steps(for: a, localized: { l10n[$0] })
    }

    static func microns(_ value: Double, _ decimals: Int = 2) -> String {
        MethodsText.microns(value, decimals: decimals)
    }

    // MARK: Turkish paragraph

    /// The methods paragraph in Turkish: the same facts and numbers as `MethodsText.paragraph`.
    static func turkishParagraph(for a: SeriesAnalysis) -> String { turkishParagraph(for: [a]) }

    /// Analyses with the same parameters (the first one's values; slices, pixel sizes and versions as ranges, edits
    /// summed), as `MethodsText.paragraph(for:)`.
    static func turkishParagraph(for analyses: [SeriesAnalysis]) -> String {
        guard var a = analyses.first else { return "" }
        let facts = MethodsText.SeriesFacts(analyses)
        a.edits = facts.edits
        let p = a.parameters
        let s = a.segmentation
        var text = "Noktalar, Odak \(facts.versions) ile auto-QC counter’ın (Singh, Ball & Ganley, 2020; "
            + "doi:10.17504/protocols.io.bnzamf2e; \(MethodsText.macroSource)) bir uyarlaması kullanılarak sayıldı. "
        if facts.count == 1 {
            text += "Tek bir konfokal kesitte (kesit \(a.z + 1)/\(a.depth); piksel boyutu \(facts.pixelSize)) tüm "
                + "kanallara medyan filtre (yarıçap 1 px) uygulandı. "
        } else {
            text += "Her görüntünün tek bir konfokal kesitinde (\(facts.count) görüntü; kesit \(facts.slices)/"
                + "\(facts.depths); piksel boyutu \(facts.pixelSize)) tüm kanallara medyan filtre (yarıçap 1 px) uygulandı. "
        }
        text += "Noktalar mRFP kanalında, Gauss farkı görüntüsünün (σ₁ = \(microns(p.spotSizeMicrons)), σ₂ = "
            + "\(microns(p.spotSizeMicrons * PunctaParameters.dogMultiplier))) en az \(MethodsText.number(p.peakNstd)) SS "
            + "belirginliğe sahip yerel maksimumları olarak saptandı. "
        text += "Her hücrede mRFP değeri hücre ortalaması + \(MethodsText.number(p.redMinimumSD)) SS’nin altında kalan "
            + "noktalar reddedildi; kalanlar mRFP > \(MethodsText.decimal(p.rThresh, 1)) × GFP ise yalnız kırmızı "
            + "(otolizozom), değilse sarı (otofagozom) olarak sınıflandırıldı. "
        switch a.cellOrigin {
        case .nuclei:
            let nucleus = a.roles.nuclei.map { "kanal \($0 + 1)" } ?? "çekirdek boyası"
            let border = s.discardBorderNuclei ? ", görüntü kenarına değen çekirdekler atıldı" : ""
            text += "Çekirdekler (\(nucleus)) Otsu eşiklemesiyle (Otsu, 1979; kabul edilen çaplar "
                + "\(MethodsText.number(s.nucleusDiameterMicrons.lowerBound))–"
                + "\(MethodsText.number(s.nucleusDiameterMicrons.upperBound)) µm\(border)), hücreler ise çekirdeklerden "
                + "mRFP + GFP görüntüsü üzerinde yayılımla (λ = \(MethodsText.number(s.propagationLambda)); Jones ve ark., "
                + "2005) CellProfiler \(MethodsText.cellProfilerVersion)’deki gibi (Carpenter ve ark., 2006) bölütlendi. "
            let parts = turkishEditParts(a.edits, includeAdded: true)
            text += parts.isEmpty ? "Hücre sınırlarında elle değişiklik yapılmadı."
                                  : "Elle " + turkishList(parts) + "."
        case .manual:
            var how: [String] = []
            let e = a.edits
            if e.addedByClick > 0 {
                how.append("\(e.addedByClick) hücre bir tıklamadan, mRFP + GFP görüntüsü üzerinde yayılımla "
                    + "(λ = \(MethodsText.number(s.propagationLambda)), \(MethodsText.number(s.maxClickRadiusMicrons)) µm "
                    + "içinde; Jones ve ark., 2005) belirlendi")
            }
            if e.addedByDrawing > 0 { how.append("\(e.addedByDrawing) hücre elle çizildi") }
            text += "Hücreler elle işaretlendi" + (how.isEmpty ? "." : ": " + turkishList(how) + ".")
            let later = turkishEditParts(e, includeAdded: false)
            if !later.isEmpty { text += " Ardından elle " + turkishList(later) + "." }
        }
        // Owner ruling R2: a slice kept despite a low focus score says so.
        let low = MethodsText.lowFocus(analyses)
        if let first = low.first {
            if analyses.count == 1 {
                text += " Kesit \(first.analysis.z + 1) düşük odak puanına sahipti (yığının en iyisine göre "
                    + "%\(Int((first.relative * 100).rounded()))); sayımları korundu."
            } else {
                text += " \(analyses.count) görüntünün \(low.count) tanesinde analiz edilen kesitin odak puanı düşüktü "
                    + "(yığının en iyisine göre %\(Int((AnalysisWarning.focusLimit * 100).rounded())) altında); "
                    + "sayımları korundu."
            }
        }
        return text
    }

    static func turkishEditParts(_ e: EditSummary, includeAdded: Bool) -> [String] {
        var parts: [String] = []
        if e.deleted > 0 { parts.append("\(e.deleted) hücre silindi") }
        if e.merged > 0 { parts.append("\(e.merged) birleştirme yapıldı") }
        if e.split > 0 { parts.append("\(e.split) hücre bölündü") }
        if includeAdded, e.added > 0 { parts.append("\(e.added) hücre eklendi") }
        if e.outlinesEdited > 0 { parts.append("\(e.outlinesEdited) sınır yeniden çizildi") }
        return parts
    }

    static func turkishList(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " ve " + parts[parts.count - 1]
    }
}
