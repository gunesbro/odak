import Foundation
import Combine
import LIFKit
import LIFAnalysis
import OdakCore

/// One analysed series the methods sheet describes.
public struct MethodsSubject: Equatable, Sendable {
    public var file: String
    public var analysis: SeriesAnalysis
    /// Z step, µm (the parameter table's "z 3.00 µm"); nil when unknown.
    public var zStepMicrons: Double?

    public init(file: String, analysis: SeriesAnalysis, zStepMicrons: Double? = nil) {
        self.file = file
        self.analysis = analysis
        self.zStepMicrons = zStepMicrons
    }

    public init(_ source: ResultsSource) {
        self.init(file: source.item.file, analysis: source.item.analysis, zStepMicrons: source.zStepMicrons)
    }
}

/// The methods sheet's state (MethodsSheet board): which analysis it describes and in which language the
/// paragraph is written. Series analysed with the same parameters (preset, puncta and segmentation values,
/// channel roles, cell origin) are described together: the text is the first one's, with the manual edits of all
/// of them added up, so the paragraph discloses every hand correction. Series with other parameters get their own
/// entry in a picker; a note says when the series were analysed with different presets.
@MainActor
public final class MethodsModel: ObservableObject {
    public struct Choice: Identifiable, Equatable, Sendable {
        public let id: Int
        public let subjects: [MethodsSubject]
        /// The first subject's analysis with the manual edits of all subjects summed.
        public let analysis: SeriesAnalysis
        public var zStepMicrons: Double? { subjects.first?.zStepMicrons }
        public var first: MethodsSubject { subjects[0] }
    }

    public enum Language: String, CaseIterable, Sendable { case en, tr }

    public let subjects: [MethodsSubject]
    public let choices: [Choice]
    public var choiceIndex = 0 { willSet { objectWillChange.send() } }
    /// The paragraph's language (the sheet's "Text language"; English by default: methods are mostly written in
    /// English).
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
        Self.paragraph(for: analysis, language: language ?? self.language)
    }

    /// The paragraph and the reference list ("Copy Methods Text").
    public func fullText(_ language: Language? = nil) -> String {
        Self.fullText(for: analysis, language: language ?? self.language)
    }

    public static func paragraph(for a: SeriesAnalysis, language: Language) -> String {
        language == .tr ? MethodsWording.turkishParagraph(for: a) : MethodsText.paragraph(for: a)
    }

    public static func fullText(for a: SeriesAnalysis, language: Language) -> String {
        guard language == .tr else { return MethodsText.fullText(for: a) }
        return MethodsWording.turkishParagraph(for: a) + "\n\nKaynaklar\n"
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
        return members.enumerated().map { index, list in
            var a = list[0].analysis
            var edits = EditSummary()
            for s in list {
                let e = s.analysis.edits
                edits.deleted += e.deleted
                edits.merged += e.merged
                edits.split += e.split
                edits.addedByClick += e.addedByClick
                edits.addedByDrawing += e.addedByDrawing
                edits.outlinesEdited += e.outlinesEdited
            }
            a.edits = edits
            return Choice(id: index, subjects: list, analysis: a)
        }
    }
}

/// The methods sheet's localised wording: steps, cell lines, the manual-edit line, the parameter table and the
/// Turkish paragraph. Numbers are written as in the paragraph and the CSV ("." decimals) in every language.
enum MethodsWording {
    static func microns(_ value: Double, _ decimals: Int = 2) -> String {
        MethodsText.decimal(value, decimals) + " µm"
    }

    static func steps(_ a: SeriesAnalysis, _ l10n: L10n) -> [String] {
        let p = a.parameters
        return [
            l10n["Median filter, radius 1 px, on all channels"],
            l10n.format("Difference of Gaussians on median-filtered mRFP: σ₁ %@, σ₂ %@ (%@ × spot size)",
                        microns(p.spotSizeMicrons), microns(p.spotSizeMicrons * PunctaParameters.dogMultiplier),
                        MethodsText.number(PunctaParameters.dogMultiplier)),
            l10n.format("Peak threshold = %@ × SD of the whole DoG image", MethodsText.number(p.peakNstd)),
            l10n["Local maxima of the DoG inside each cell, prominence ≥ peak threshold"],
            l10n.format("Red minimum per cell = mean + %@ × SD of median-filtered mRFP in that cell",
                        MethodsText.number(p.redMinimumSD)),
            l10n.format("Each maximum: R < red minimum → black; R > G × %@ → red-only; else yellow",
                        MethodsText.decimal(p.rThresh, 2)),
        ]
    }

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

    struct ParameterRow: Equatable {
        let label: String
        let value: String
        let key: String
    }

    static func parameterRows(_ a: SeriesAnalysis, zStepMicrons: Double?, _ l10n: L10n) -> [ParameterRow] {
        let p = a.parameters
        var slice = l10n.format("%lld of %lld", a.z + 1, a.depth)
        if let step = zStepMicrons, a.depth > 1 {
            slice += " · z " + microns(Double(a.z) * step)
        }
        var roles: [String] = []
        if let n = a.roles.nuclei { roles.append(l10n["Nuclei"] + " " + channel(n, l10n)) }
        if let r = a.roles.red { roles.append("mRFP " + channel(r, l10n)) }
        if let g = a.roles.green { roles.append("GFP " + channel(g, l10n)) }
        return [
            ParameterRow(label: l10n["Spot size"], value: microns(p.spotSizeMicrons), key: "spotSize"),
            ParameterRow(label: l10n["Spot sensitivity"], value: MethodsText.decimal(p.peakNstd, 1) + " " + l10n["SD"],
                         key: "peakNstd"),
            ParameterRow(label: l10n["Dim-spot cutoff"], value: MethodsText.decimal(p.redMinimumSD, 1) + " " + l10n["SD"],
                         key: "redMinimumSD"),
            ParameterRow(label: l10n["Red/green threshold"], value: MethodsText.decimal(p.rThresh, 2), key: "rThresh"),
            ParameterRow(label: l10n["Median radius"], value: "1 px · " + l10n["fixed"], key: "medianRadius"),
            ParameterRow(label: l10n["DoG multiplier"],
                         value: MethodsText.number(PunctaParameters.dogMultiplier) + " · " + l10n["fixed"],
                         key: "DoGmultiplier"),
            ParameterRow(label: l10n["Propagation λ"], value: MethodsText.number(a.segmentation.propagationLambda),
                         key: "lambda"),
            ParameterRow(label: l10n["Pixel size"], value: microns(a.pixelSizeMicrons, 3), key: "pixelSize"),
            ParameterRow(label: l10n["Slice"], value: slice, key: "slice"),
            ParameterRow(label: l10n["Channels"], value: roles.joined(separator: " · "), key: "channels"),
            ParameterRow(label: l10n["Preset"], value: a.presetName, key: "preset"),
        ]
    }

    // MARK: Turkish paragraph

    /// The methods paragraph in Turkish: the same facts and numbers as `MethodsText.paragraph`.
    static func turkishParagraph(for a: SeriesAnalysis) -> String {
        let p = a.parameters
        let s = a.segmentation
        var text = "Noktacıklar, Odak \(a.odakVersion) ile auto-QC counter’ın (Singh, Ball & Ganley, 2020; "
            + "doi:10.17504/protocols.io.bnzamf2e; \(MethodsText.macroSource)) bir uyarlaması kullanılarak sayıldı. "
        text += "Tek bir konfokal kesitte (\(a.depth) kesitin \(a.z + 1).’si; piksel boyutu "
            + "\(microns(a.pixelSizeMicrons, 3))) tüm kanallara medyan filtre (yarıçap 1 px) uygulandı. "
        text += "Noktacıklar mRFP kanalında, Gauss farkı görüntüsünün (σ₁ = \(microns(p.spotSizeMicrons)), σ₂ = "
            + "\(microns(p.spotSizeMicrons * PunctaParameters.dogMultiplier))) en az \(MethodsText.number(p.peakNstd)) SS "
            + "belirginliğe sahip yerel maksimumları olarak saptandı. "
        text += "Her hücrede mRFP değeri hücre ortalaması + \(MethodsText.number(p.redMinimumSD)) SS’nin altında kalan "
            + "noktacıklar reddedildi; kalanlar mRFP > \(MethodsText.decimal(p.rThresh, 1)) × GFP ise yalnız kırmızı "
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
                    + "içinde; Jones ve ark., 2005) çıkarıldı")
            }
            if e.addedByDrawing > 0 { how.append("\(e.addedByDrawing) hücre elle çizildi") }
            text += "Hücreler elle işaretlendi" + (how.isEmpty ? "." : ": " + turkishList(how) + ".")
            let later = turkishEditParts(e, includeAdded: false)
            if !later.isEmpty { text += " Ardından elle " + turkishList(later) + "." }
        }
        return text
    }

    static func turkishEditParts(_ e: EditSummary, includeAdded: Bool) -> [String] {
        var parts: [String] = []
        if e.deleted > 0 { parts.append("\(e.deleted) hücre çıkarıldı") }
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
