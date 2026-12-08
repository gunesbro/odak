import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The methods sheet (MethodsSheet board): the puncta steps, how cells were made and changed by hand, the
/// parameter table with CSV names, references with DOI links, and the generated paragraph with Copy Methods Text.
/// It describes one analysis; when the series it was opened for differ in parameters a picker chooses which, and a
/// note says when they were analysed with different presets.
struct MethodsSheet: View {
    @ObservedObject var model: MethodsModel
    let onDone: () -> Void
    @Environment(\.l10n) private var l10n
    @Environment(\.locale) private var locale
    @State private var copied = false

    init(model: MethodsModel, onDone: @escaping () -> Void) {
        self.model = model
        self.onDone = onDone
    }

    var body: some View {
        let a = model.analysis
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n["Methods"]).font(.system(size: 15, weight: .semibold))
                Text(subtitle(a)).font(.system(size: 12)).foregroundStyle(.secondary)
                if model.choices.count > 1 || model.presetsDiffer { choiceBar }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            HStack(alignment: .top, spacing: 24) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        stepsCard(a)
                        cellsCard(a)
                        parameterTable(a)
                    }
                    .padding(.bottom, 8)
                }
                VStack(alignment: .leading, spacing: 14) {
                    paragraphSection
                    referencesSection
                }
                .frame(width: 356)
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            Divider().padding(.top, 14)
            HStack(spacing: 10) {
                Text(footer(a)).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button(l10n["Done"], action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 900, height: 820)
        .background(ResultsPalette.window)
    }

    // MARK: Header

    private func subtitle(_ a: SeriesAnalysis) -> String {
        let date = a.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
        return l10n.format("How these numbers were made · %@ · analysed %@", Self.version(a), date)
    }

    static func version(_ a: SeriesAnalysis) -> String {
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty,
           a.odakVersion == LIFKit.version {
            return "Odak \(a.odakVersion) (\(build))"
        }
        return "Odak \(a.odakVersion)"
    }

    private func footer(_ a: SeriesAnalysis) -> String {
        "\(Self.version(a)) · auto-QC counter 3af7b6a · " + l10n.format("CellProfiler %@ pipeline", MethodsText.cellProfilerVersion)
    }

    @ViewBuilder
    private var choiceBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.choices.count > 1 {
                Picker(l10n["Describe"], selection: $model.choiceIndex) {
                    ForEach(model.choices) { choice in
                        Text(choiceLabel(choice)).tag(choice.id)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .font(.system(size: 12))
            }
            if model.presetsDiffer {
                Label(l10n.format("These series were analysed with different presets: %@.",
                                  model.presetNames.joined(separator: ", ")), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(ResultsPalette.warn)
            }
        }
        .padding(.top, 6)
    }

    private func choiceLabel(_ choice: MethodsModel.Choice) -> String {
        let a = choice.analysis
        return l10n.format("%@ · rThresh %@ · %lld series", a.presetName, MethodsText.decimal(a.parameters.rThresh, 2),
                           choice.subjects.count)
    }

    // MARK: Left column

    private func card<Content: View>(_ title: String, _ subtitle: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            content()
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(ResultsPalette.raised))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ResultsPalette.line, lineWidth: 0.5))
    }

    private func numbered(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, text in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1).").monospacedDigit().frame(width: 16, alignment: .trailing)
                    Text(text).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12))
            }
        }
    }

    private func stepsCard(_ a: SeriesAnalysis) -> some View {
        card(l10n["PUNCTA — AUTO-QC COUNTER"],
             l10n["Port of autoQC_counter.ijm @ 3af7b6a (MIT), Singh, Ball & Ganley 2020"]) {
            numbered(MethodsWording.steps(a, l10n))
        }
    }

    private func cellsCard(_ a: SeriesAnalysis) -> some View {
        card(l10n["CELLS — CELLPROFILER-STYLE"],
             l10n.format("Matches CellProfiler %@ IdentifyPrimary/SecondaryObjects", MethodsText.cellProfilerVersion)) {
            numbered(MethodsWording.cellLines(a, l10n))
            Label(MethodsWording.editLine(a, l10n), systemImage: "pencil")
                .font(.system(size: 12))
                .foregroundStyle(a.edits.isEmpty ? Color.secondary : ResultsPalette.warn)
        }
    }

    private func parameterTable(_ a: SeriesAnalysis) -> some View {
        let rows = MethodsWording.parameterRows(a, zStepMicrons: model.current.zStepMicrons, l10n)
        return VStack(alignment: .leading, spacing: 6) {
            Text(l10n["PARAMETERS"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    Text(l10n["Parameter"])
                    Text(l10n["Value"])
                    Text(l10n["CSV name"])
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                ForEach(rows, id: \.key) { row in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text(row.label).lineLimit(1)
                        Text(row.value)
                        Text(row.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                    .accessibilityElement(children: .combine)
                }
            }
            Text(l10n["The same values head every exported CSV as “# key: value” lines."])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
        .padding(.horizontal, 2)
    }

    // MARK: Right column

    private var paragraphSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n["METHODS TEXT"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text(l10n["Generated from this analysis — paste into your paper and edit freely"])
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text(l10n["Text language"]).font(.system(size: 12)).foregroundStyle(.secondary)
                Picker(l10n["Text language"], selection: $model.language) {
                    Text(l10n["English"]).tag(MethodsModel.Language.en)
                    Text(l10n["Turkish"]).tag(MethodsModel.Language.tr)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            ScrollView {
                Text(model.paragraph())
                    .font(.system(size: 12.5, design: .serif))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
            }
            .frame(maxHeight: 330)
            .background(RoundedRectangle(cornerRadius: 8).fill(ResultsPalette.raised))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ResultsPalette.line, lineWidth: 1))
            .accessibilityLabel(l10n["METHODS TEXT"])
            Button {
                ResultsCenter.copy(model.fullText())
                copied = true
            } label: {
                Label(copied ? l10n["Copied"] : l10n["Copy Methods Text"], systemImage: "doc.on.doc")
            }
            .help(l10n["Copy the paragraph above with its references"])
        }
    }

    private var referencesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l10n["REFERENCES"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(MethodsText.references.enumerated()), id: \.offset) { index, reference in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(index + 1).")
                        Text(Self.citation(reference)).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The citation with its DOI as a link (https://doi.org/…), added when the citation does not name it.
    static func citation(_ reference: Reference) -> AttributedString {
        guard let doi = reference.doi, let url = URL(string: "https://doi.org/" + doi) else {
            return AttributedString(reference.citation)
        }
        let marker = "doi:" + doi
        var text = AttributedString(reference.citation.contains(marker) ? reference.citation
                                                                         : reference.citation + ", " + marker)
        if let range = text.range(of: marker) {
            text[range].mergeAttributes(AttributeContainer([NSAttributedString.Key.link: url]))
        }
        return text
    }
}

/// Presents the methods sheet on a viewer window (AppKit sheet: the viewer's SwiftUI hierarchy stays untouched).
@MainActor
enum MethodsSheetPresenter {
    static func present(_ model: MethodsModel, on parent: NSWindow, l10n: L10n) {
        guard parent.attachedSheet == nil else { return }
        let box = SheetBox()
        let host = NSHostingController(rootView: MethodsSheet(model: model) { [weak parent] in
            if let parent, let sheet = box.window { parent.endSheet(sheet) }
        }.localized(l10n))
        let sheet = NSWindow(contentViewController: host)
        box.window = sheet
        parent.beginSheet(sheet)
    }

    private final class SheetBox {
        weak var window: NSWindow?
    }
}
