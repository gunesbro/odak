import SwiftUI
import AppKit
import LIFKit
import LIFAnalysis
import OdakCore

/// The inspector's Analyze tab (AnalyzeTab and AnalysisStates boards): channel roles, preset, parameters, cells and
/// slice, live preview, Analyze with progress and Cancel, the last run's summary, and the states' banners.
struct AnalyzeTab: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var analysis: AnalysisModel
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n
    @State private var duplicating = false
    @State private var duplicateName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if analysis.presetWarning != nil {
                    AnalyzeBanner(style: .warning, title: l10n["The presets file couldn’t be read"],
                                  message: l10n["It was set aside and the built-in preset is used. Saving creates a new file."])
                }
                if model.isMultiSelect {
                    BatchAnalyzePanel(window: model, analysis: analysis, batch: model.batchAnalysis, document: document,
                                      center: model.jobs)
                } else {
                    content
                }
            }
            .padding(EdgeInsets(top: 4, leading: 12, bottom: 12, trailing: 12))
        }
        .onAppear { analysis.setDecimalSeparator(l10n.locale.decimalSeparator ?? ".") }
        .onChange(of: l10n.languageCode) { analysis.setDecimalSeparator(l10n.locale.decimalSeparator ?? ".") }
        .alert(l10n["Duplicate Preset"], isPresented: $duplicating) {
            TextField(l10n["Name"], text: $duplicateName)
            Button(l10n["Duplicate"]) { analysis.duplicatePreset(named: duplicateName) }
                .disabled(analysis.duplicateProblem(duplicateName) != nil)
            Button(l10n["Cancel"], role: .cancel) {}
        } message: {
            Text(analysis.duplicateProblem(duplicateName).map { l10n[$0] }
                 ?? l10n["The copy starts with these parameters; confirm its red/green threshold again."])
        }
    }

    private var series: Int { document.selectedSeries }

    @ViewBuilder
    private var content: some View {
        let blocker = analysis.blocker
        if blocker == .maxProjection {
            AnalyzeBanner(style: .info, title: l10n["Analysis runs on a single slice — switch to Slice"],
                          message: l10n["A max projection merges puncta from different depths, so it is never counted."]) {
                Button(l10n["Switch to Slice"]) { document.setProjection(.none) }
                    .controlSize(.small)
            }
        } else if blocker == .unreadable {
            AnalyzeBanner(style: .warning, title: l10n["This series can’t be read, so it can’t be analysed."], message: nil)
        }
        AnyView(rolesCard)
        AnyView(roleBanner(blocker))
        AnyView(presetCard)
        AnyView(parametersCard)
        AnyView(liveRow)
        AnyView(warningBanners)
        AnyView(runControls(blocker))
        AnyView(errorBanner)
        AnyView(resultSection)
    }

    // MARK: Roles

    private var rolesCard: some View {
        AnalyzeCard {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                AnalyzeHeader(l10n["CHANNEL ROLES"])
                    .layoutPriority(1)
                Spacer(minLength: 4)
                if analysis.rolesAreGuessed(series) {
                    // Wraps instead of truncating in the 320 pt inspector (and in Turkish).
                    Text(l10n["Guessed from names and colours"])
                        .analyzeCaption()
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            roleRow(.nuclei, l10n["Nuclei"], help: l10n["Channel used to find nuclei, which seed the cells"])
            roleRow(.red, l10n["mRFP (red)"], help: l10n["Channel where puncta are detected (DoG on mRFP)"])
            roleRow(.green, l10n["GFP (green)"], help: l10n["Channel compared with mRFP to tell yellow from red-only"])
        }
    }

    private func roleRow(_ role: ChannelRoles.Role, _ label: String, help: String) -> some View {
        let roles = analysis.roles(for: series)
        let channels = document.seriesInfo.channels
        let settings = document.currentSettings
        let missing = roles[role] == nil && role != .nuclei
        let index = series
        return AnalyzeFormRow(label, help: help) {
            Picker(label, selection: Binding(get: { roles[role] },
                                             set: { analysis.setRole(role, channel: $0, series: index) })) {
                Text(role == .nuclei ? l10n["None"] : l10n["Choose…"]).tag(Int?.none)
                ForEach(channels.indices, id: \.self) { c in
                    Label {
                        Text(verbatim: Self.channelTitle(c, channels[c], l10n: l10n))
                    } icon: {
                        Image(nsImage: Self.swatch(c < settings.count ? ViewerFormat.swatch(settings[c]) : SIMD3(1, 1, 1)))
                    }
                    .tag(Int?.some(c))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.orange, lineWidth: missing ? 1.5 : 0)
                .allowsHitTesting(false))
            .accessibilityLabel(label)
        }
    }

    /// "Ch1 DAPI": the channel's number and the file's name for it.
    static func channelTitle(_ c: Int, _ channel: LIFChannel, l10n: L10n) -> String {
        let name = channel.lutName.trimmingCharacters(in: .whitespaces)
        let number = ViewerFormat.channelName(c, l10n: l10n)
        return name.isEmpty ? number : number + " " + name
    }

    /// A 10-point colour swatch for the role menus (not a template, so it keeps its colour in the menu).
    static func swatch(_ rgb: SIMD3<Float>) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            NSColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    @ViewBuilder
    private func roleBanner(_ blocker: AnalyzeBlocker?) -> some View {
        let roles = analysis.roles(for: series)
        let cells = document.analysis(for: series)?.cells.count ?? 0
        if case .roles(let problem) = blocker, problem != .noNuclearChannel {
            AnalyzeBanner(style: .warning, title: AnalysisText.roleTitle(problem, l10n: l10n),
                          message: AnalysisText.roleMessage(problem, l10n: l10n))
        } else if roles.nuclei == nil || blocker == .roles(.noNuclearChannel) {
            AnalyzeBanner(style: .info, title: l10n["No nuclear channel"],
                          message: l10n["Odak can’t find cells on its own in this series. Click inside each cell to outline it, or draw around it."]) {
                markCellsButtons
            }
            if cells > 0 {
                Text(cells == 1 ? l10n["1 cell marked"] : l10n.format("%lld cells marked", cells))
                    .analyzeCaption()
            }
        } else if blocker == .noCells {
            AnalyzeBanner(style: .info, title: l10n["No cells marked yet"],
                          message: l10n["Click inside each cell to outline it, or draw around it."]) {
                markCellsButtons
            }
        }
    }

    private var markCellsButtons: some View {
        HStack(spacing: 6) {
            Button(l10n["Click to Outline"]) { markCells(.add) }
                .buttonStyle(.borderedProminent)
                .help(l10n["Click to Outline (C)"])
            Button(l10n["Draw"]) { markCells(.draw) }
                .help(l10n["Draw (D)"])
        }
        .controlSize(.small)
    }

    private func markCells(_ tool: CellEditModel.Tool) {
        analysis.setCellMode(.existing, series: series)
        model.beginCellEditing(tool)
    }

    // MARK: Preset

    private var presetCard: some View {
        AnalyzeCard(spacing: 6) {
            HStack(spacing: 4) {
                // The heading keeps the other headings' grey: the links' accent style is applied to them alone.
                AnalyzeHeader(l10n["PRESET"])
                    .help(l10n["Experiment preset: parameters and channel roles, saved for images taken with the same settings"])
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    Button(l10n["Save"]) { analysis.savePreset() }
                        .disabled(!analysis.presetIsEdited || analysis.draftParameters == nil)
                        .help(l10n["Save these parameters and roles in the preset"])
                    Divider().frame(height: 11)
                    Button(l10n["Duplicate…"]) {
                        duplicateName = l10n.format("%@ copy", analysis.presetName)
                        duplicating = true
                    }
                    .disabled(analysis.draftParameters == nil)
                    .help(l10n["Save these parameters as a new preset"])
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
            }
            Picker(l10n["Preset"], selection: Binding(get: { analysis.presetName },
                                                      set: { analysis.selectPreset($0) })) {
                ForEach(analysis.presets) { preset in
                    Text(verbatim: preset.name).tag(preset.name)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityLabel(l10n["Preset"])
        }
    }

    // MARK: Parameters

    private var parametersCard: some View {
        AnalyzeCard(spacing: 6) {
            AnalyzeHeader(l10n["PARAMETERS"])
            ForEach(AnalysisParameterField.allCases, id: \.self) { field in
                parameterRow(field)
            }
            if let field = analysis.parameterProblem {
                Text(AnalysisText.rangeMessage(field, l10n: l10n))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider().padding(.vertical, 2)
            AnalyzeFormRow(l10n["Cells"], width: 52,
                           help: l10n["How cells are found: grown from nuclei (CellProfiler-style), or marked by you"]) {
                Picker(l10n["Cells"], selection: Binding(get: { analysis.cellMode(for: series) },
                                                         set: { analysis.setCellMode($0, series: document.selectedSeries) })) {
                    Text(l10n["From nuclei (automatic)"]).tag(AnalysisCellSource.nuclei)
                    Text(l10n["Click or draw"]).tag(AnalysisCellSource.existing)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityLabel(l10n["Cells"])
            }
            AnalyzeFormRow(l10n["Slice"], width: 52,
                           help: l10n["Analysis uses one Z slice of raw pixels; display settings never change counts"]) {
                let depth = document.seriesInfo.depth
                Picker(l10n["Slice"], selection: Binding(get: { document.z }, set: { model.setZ($0) })) {
                    ForEach(0..<max(depth, 1), id: \.self) { z in
                        Text(z == document.z ? l10n.format("Current slice · %lld / %lld", z + 1, depth)
                                             : l10n.format("Slice %lld", z + 1)).tag(z)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(depth <= 1 || document.projection == .max)
                .accessibilityLabel(l10n["Slice"])
            }
        }
    }

    private func parameterRow(_ field: AnalysisParameterField) -> some View {
        let title = AnalysisText.title(field, l10n: l10n)
        let invalid = analysis.isInvalid(field)
        return HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            ParameterHelpButton(field: field, onMethods: document.analyses.isEmpty ? nil : { model.showMethodsSheet() })
            if field == .ratio { RatioHelperButton(helper: analysis.ratioHelper, window: model) }
            TextField(title, text: Binding(get: { analysis.text(field) }, set: { analysis.setText($0, for: field) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 58)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.red, lineWidth: invalid ? 1.5 : 0)
                    .allowsHitTesting(false))
                .labelsHidden()
                .accessibilityLabel(title)
            Text(AnalysisText.unit(field, l10n: l10n))
                .analyzeCaption()
                .frame(width: 22, alignment: .leading)
        }
    }

    private var liveRow: some View {
        HStack(spacing: 8) {
            Toggle(l10n["Live preview"], isOn: $analysis.livePreview)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .accessibilityLabel(l10n["Live preview"])
            Text(l10n["Live preview"]).font(.system(size: 12))
            Spacer(minLength: 4)
            Text(l10n["Recounts as you edit"]).analyzeCaption().lineLimit(1)
        }
        .padding(.horizontal, 2)
        .help(l10n["Recounts the analysed slice a moment after a parameter changes"])
    }

    // MARK: Run

    @ViewBuilder
    private func runControls(_ blocker: AnalyzeBlocker?) -> some View {
        if analysis.currentRun == nil, let item = batchItem, item.status == .running {
            // The batch is analysing this series: its slice, and its progress instead of a Cancel that would knock
            // the series out of the batch.
            let slice = (item.slice ?? document.z) + 1
            HStack(spacing: 8) {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
                Text(l10n.format("Batch analysis · slice %lld", slice)).font(.system(size: 12)).lineLimit(1)
                Spacer(minLength: 4)
                Button(l10n["Show Progress"]) { model.batchAnalysis.showProgress = true }
                    .controlSize(.small)
                    .help(l10n["Show the batch analysis’ progress"])
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l10n.format("Batch analysis · slice %lld", slice))
            .padding(.horizontal, 2)
        } else if analysis.isRunning(series) {
            let run = analysis.currentRun
            let slice = (run?.z ?? document.z) + 1
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(l10n.format("Analysing slice %lld…", slice)).font(.system(size: 12))
                    Spacer()
                    if let fraction = run?.fraction {
                        Text(AnalysisText.wholePercent(fraction, l10n: l10n))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    if let fraction = run?.fraction {
                        ProgressView(value: min(max(fraction, 0), 1))
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Button(l10n["Cancel"]) { analysis.cancel() }
                        .help(l10n["Stop this analysis"])
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(l10n.format("Analysing slice %lld…", slice))
            }
            .padding(.horizontal, 2)
        } else {
            Button { analysis.analyze() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 10))
                    Text(l10n["Analyze (button)"])
                    KeyCap("⌥⌘A")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(blocker != nil)
            .help(blocker.map { AnalysisText.blockerReason($0, l10n: l10n) }
                  ?? AppCommands.help(AnalysisCommandID.analyze, l10n))
        }
    }

    /// The running batch analysis' item for the series on screen, if a batch of this document has it.
    private var batchItem: BatchAnalysisItem? {
        model.jobs.runningAnalysis(of: document.id)?.item(for: series)
    }

    @ViewBuilder
    private var errorBanner: some View {
        if let error = analysis.currentFailure?.error {
            AnalyzeBanner(style: .warning, title: AnalysisText.errorMessage(error, l10n: l10n), message: nil)
        } else if let failure = analysis.currentFailure?.text {
            AnalyzeBanner(style: .warning, title: l10n["The analysis failed"], message: failure)
        }
    }

    // MARK: Result

    /// The AnalysisStates banners: above the Analyze button, as on the board.
    @ViewBuilder
    private var warningBanners: some View {
        if let result = document.analysis(for: series) {
            let warnings = analysis.warnings(for: series)
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                AnyView(warningBanner(warning, warnings: warnings, result: result))
            }
        }
    }

    @ViewBuilder
    private var resultSection: some View {
        if let result = document.analysis(for: series) {
            AnyView(lastRunCard(result))
        }
    }

    @ViewBuilder
    private func warningBanner(_ warning: AnalysisWarning, warnings: [AnalysisWarning], result: SeriesAnalysis) -> some View {
        switch warning {
        case let .saturated(channel, percent):
            let name = AnalysisText.channelRoleName(channel, roles: result.roles, l10n: l10n)
            AnalyzeBanner(style: .warning,
                          title: l10n.format("%@: %@ saturated — counts may be underestimated", name,
                                             AnalysisText.percent(percent, l10n: l10n)),
                          message: l10n["Saturated puncta merge and their red/green ratio flattens. Re-acquire with lower gain if you can; results keep this warning."]) {
                HStack(spacing: 6) {
                    Button(l10n["Show Saturated Pixels"]) { document.clippingOverlay = true }
                        .controlSize(.small)
                    KeyCap("S").foregroundStyle(.secondary)
                }
            }
        case .noPuncta:
            focusBanner(title: l10n.format("No puncta found on slice %lld", result.z + 1), warnings: warnings,
                        result: result)
        case .outOfFocus:
            // With no puncta, the no-puncta banner already says it.
            if !warnings.contains(.noPuncta) {
                focusBanner(title: l10n.format("Slice %lld looks out of focus", result.z + 1), warnings: warnings,
                            result: result)
            }
        case .noCells:
            AnalyzeBanner(style: .warning, title: l10n["No cells were found"],
                          message: l10n["Mark cells by hand, or check the nuclear channel."]) {
                Button(l10n["Click to Outline"]) { markCells(.add) }.controlSize(.small)
            }
        }
    }

    private func focusBanner(title: String, warnings: [AnalysisWarning], result: SeriesAnalysis) -> some View {
        var focus: (relative: Double, bestZ: Int)?
        for case let .outOfFocus(relative, bestZ) in warnings { focus = (relative, bestZ) }
        let message = focus.map {
            l10n.format("This slice looks out of focus (mRFP focus score %@ of the stack’s best). Slice %lld is sharpest.",
                        AnalysisText.wholePercent($0.relative, l10n: l10n), $0.bestZ + 1)
        } ?? l10n["Check the channel roles and the spot sensitivity."]
        return AnalyzeBanner(style: .warning, title: title, message: message) {
            HStack(spacing: 6) {
                if let focus {
                    Button(l10n.format("Go to Slice %lld", focus.bestZ + 1)) {
                        model.setZ(focus.bestZ)
                        analysis.analyze()
                    }
                    .buttonStyle(.borderedProminent)
                    // It analyses right away: not while Analyze can't run (it would only switch slices).
                    .disabled(analysis.blocker != nil)
                    .help(l10n["Shows the sharpest slice and analyses it"])
                }
                // Owner ruling R2: keeps the result; only the banner hides, the warning stays on the result.
                Button(l10n["Keep This Result"]) {
                    for warning in warnings where warning == .noPuncta || Self.isFocus(warning) {
                        analysis.dismissWarning(warning, series: result.series)
                    }
                }
                .help(l10n["Keep this slice's result and hide the warning"])
            }
            .controlSize(.small)
        }
    }

    private static func isFocus(_ warning: AnalysisWarning) -> Bool {
        if case .outOfFocus = warning { return true }
        return false
    }

    /// The result's lasting warnings (saturated channel, low focus) as one tooltip line each; they stay after the
    /// banner was put aside (owner ruling R2).
    private func lastingWarnings(_ result: SeriesAnalysis) -> [String] {
        result.warnings.compactMap { warning -> String? in
            switch warning {
            case let .saturated(channel, percent):
                return l10n.format("%@ saturated %@ — see warning",
                                   AnalysisText.channelRoleName(channel, roles: result.roles, l10n: l10n),
                                   AnalysisText.percent(percent, l10n: l10n))
            case let .outOfFocus(relative, _):
                return l10n.format("Slice %lld looks out of focus (%@ of the stack’s best)", result.z + 1,
                                   AnalysisText.wholePercent(relative, l10n: l10n))
            case .noCells, .noPuncta:
                return nil
            }
        }
    }

    private func lastRunCard(_ result: SeriesAnalysis) -> some View {
        let counts = result.counts()
        let lasting = lastingWarnings(result)
        return AnalyzeCard {
            HStack(spacing: 6) {
                AnalyzeHeader(l10n["LAST RUN"])
                if !lasting.isEmpty {
                    let tip = lasting.joined(separator: "\n")
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.orange)
                        .help(tip)
                        .accessibilityLabel(tip)
                }
                if analysis.isStale(series) {
                    Text(l10n["Out of date"])
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .foregroundStyle(Color.orange)
                        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .help(l10n["The channel roles changed since this run. Analyze again to update it."])
                }
                Spacer(minLength: 4)
                LastRunCaption(editing: analysis.editing,
                               fallback: l10n.format("%@ · slice %lld", result.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(l10n.locale)),
                                                     result.z + 1))
            }
            if analysis.parametersDiffer(series) {
                // Owner ruling R4: the working parameters stay per window; a series analysed with others says so.
                HStack(spacing: 6) {
                    Text(l10n["Analysed with different parameters"])
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .foregroundStyle(Color.orange)
                        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .lineLimit(1)
                        .help(l10n["This series was analysed with other parameters than the ones above."])
                    Spacer(minLength: 4)
                    Button(l10n["Use This Series’ Parameters"]) { analysis.useSeriesParameters() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .help(l10n["Fill the parameters with the ones this series was analysed with"])
                }
            }
            HStack(alignment: .top, spacing: 6) {
                AnalyzeStat(value: result.cells.count, title: l10n["Cells (count)"], swatch: nil, help: nil)
                AnalyzeStat(value: counts.yellow, title: l10n["Yellow"], swatch: .yellow,
                            help: l10n["Yellow: mRFP+ GFP+ puncta (autophagosomes)"])
                AnalyzeStat(value: counts.red, title: l10n["Red-only"], swatch: .red,
                            help: l10n["Red-only: mRFP+ GFP− puncta (autolysosomes)"])
                AnalyzeStat(value: counts.black, title: l10n["Black"], swatch: .blackDot,
                            help: l10n["Black: rejected, dimmer than the cell’s red minimum"])
            }
            HStack(spacing: 6) {
                Text(l10n["Yellow / red"]).foregroundStyle(.secondary)
                Text(AnalysisText.ratio(ResultsTable.ratio(yellow: counts.yellow, red: counts.red), l10n: l10n))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                Spacer(minLength: 4)
                Button { model.showMethodsSheet() } label: {
                    Label(l10n["Methods"], systemImage: "info.circle")
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .help(l10n["Methods: how these numbers were made"])
            }
            .font(.system(size: 12))
            if !result.edits.isEmpty {
                Text(CellEditText.editedNote(result.edits, l10n: l10n))
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: ResultsPalette.dynamic(0xffb340, 0xa35200)))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button { model.showResultsWindow() } label: {
                    Label(l10n["Show Results"], systemImage: "tablecells").frame(maxWidth: .infinity)
                }
                .help(l10n["The per-cell results table of the analysed series"])
                Button { model.beginCellEditing() } label: {
                    Label(l10n["Edit Cells"], systemImage: "pencil.and.outline").frame(maxWidth: .infinity)
                }
                .help(l10n["Correct cell outlines; counts update immediately"])
                .disabled(document.projection == .max && document.seriesInfo.depth > 1)
            }
            .font(.system(size: 12))
        }
    }
}

// MARK: - Pieces

/// A labelled row of the tab: a secondary label of fixed width, then the control (roles, Cells, Slice).
struct AnalyzeFormRow: View {
    let label: String
    let width: CGFloat
    let help: String
    let content: AnyView

    init<Content: View>(_ label: String, width: CGFloat = 90, help: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.width = width
        self.help = help
        self.content = AnyView(content())
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: width, alignment: .leading)
            content
        }
        .help(help)
    }
}

/// A rounded card (as the Info tab's sections). Type-erased content keeps the tab's view types (and the binary) small.
struct AnalyzeCard: View {
    let spacing: CGFloat
    let content: AnyView
    @Environment(\.colorScheme) private var colorScheme

    init<Content: View>(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = AnyView(content())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.white)
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)))
            .accessibilityElement(children: .contain)
    }
}

struct AnalyzeHeader: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.3)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// An info (accent) or warning (orange) banner with optional buttons (AnalysisStates board).
struct AnalyzeBanner: View {
    enum Style { case info, warning }
    let style: Style
    let title: String
    let message: String?
    let actions: AnyView?

    init(style: Style, title: String, message: String?) {
        self.style = style
        self.title = title
        self.message = message
        actions = nil
    }

    init<Actions: View>(style: Style, title: String, message: String?, @ViewBuilder actions: () -> Actions) {
        self.style = style
        self.title = title
        self.message = message
        self.actions = AnyView(actions())
    }

    var body: some View {
        let tint = style == .info ? Color.accentColor : Color.orange
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: style == .info ? "info.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 12, weight: .semibold))
                    if let message {
                        Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let actions { actions.padding(.leading, 25) }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(tint.opacity(0.8), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(style == .warning ? .isStaticText : [])
    }
}


/// One number of the last run: "148" over "◯ Yellow".
struct AnalyzeStat: View {
    let value: Int
    let title: String
    let swatch: ClassSwatch.Kind?
    let help: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(value)").font(.system(size: 17, weight: .semibold).monospacedDigit())
            HStack(spacing: 4) {
                if let swatch { ClassSwatch(kind: swatch, size: 8) }
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help ?? title)
        .accessibilityElement(children: .combine)
    }
}

/// ⓘ after a parameter: the tooltip names the technical parameter; a click shows the longer help.
struct ParameterHelpButton: View {
    let field: AnalysisParameterField
    /// Opens the methods sheet; nil (no link) before any analysis, when the sheet has nothing to describe.
    let onMethods: (() -> Void)?
    @State private var shown = false
    @Environment(\.l10n) private var l10n

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle").font(.system(size: 11))
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(AnalysisText.help(field, l10n: l10n))
        .accessibilityLabel(AnalysisText.help(field, l10n: l10n))
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(AnalysisText.title(field, l10n: l10n)).font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 4)
                    Text(verbatim: field.technicalName).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                }
                Text(AnalysisText.explanation(field, l10n: l10n))
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(AnalysisText.defaultLine(field, l10n: l10n)).font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let onMethods {
                        Button(l10n["Methods…"]) {
                            shown = false
                            onMethods()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                    }
                }
            }
            .padding(14)
            .frame(width: 290)
            .localized(l10n)
        }
    }
}

// MARK: - Wording

extension AnalysisText {
    static func title(_ field: AnalysisParameterField, l10n: L10n) -> String {
        switch field {
        case .spotSize: return l10n["Spot size"]
        case .sensitivity: return l10n["Spot sensitivity"]
        case .dimCutoff: return l10n["Dim-spot cutoff"]
        case .ratio: return l10n["Red/green threshold"]
        }
    }

    static func unit(_ field: AnalysisParameterField, l10n: L10n) -> String {
        switch field {
        case .spotSize: return "µm"
        case .sensitivity, .dimCutoff: return l10n["SD"]
        case .ratio: return "×"
        }
    }

    /// The ⓘ tooltip.
    static func help(_ field: AnalysisParameterField, l10n: L10n) -> String {
        switch field {
        case .spotSize:
            return l10n["About spot size (spotSize): typical punctum size. Smoothing σ = spot size; background σ = 5 × spot size."]
        case .sensitivity:
            return l10n["About spot sensitivity (peakNstd): how far a spot must stand out, in SDs of the filtered mRFP image. Lower finds more, dimmer spots."]
        case .dimCutoff:
            return l10n["About dim-spot cutoff (redMinimumSD): spots dimmer than the cell’s mean mRFP + this many SDs are rejected (black)."]
        case .ratio:
            return l10n["About red/green threshold (rThresh): a spot is red-only when mRFP > GFP × this value. Depends on acquisition settings; set it once per preset."]
        }
    }

    /// The ⓘ popover's text.
    static func explanation(_ field: AnalysisParameterField, l10n: L10n) -> String {
        switch field {
        case .spotSize:
            return l10n["The typical size of a punctum in µm. The mRFP image is smoothed at this size and its background estimated at five times it; the difference shows spots of about this size."]
        case .sensitivity:
            return l10n["How far a spot must stand out from its surroundings, in standard deviations (SD) of the filtered mRFP image. Lower values find more, dimmer spots; higher values find fewer, brighter ones."]
        case .dimCutoff:
            return l10n["A spot dimmer than the cell’s mean mRFP plus this many standard deviations is rejected and shown as black. Lower values keep more dim spots."]
        case .ratio:
            return l10n["A spot is red-only (autolysosome) when its mRFP is more than this many times its GFP, otherwise yellow (autophagosome). It depends on the acquisition settings, so set it once per preset."]
        }
    }

    static func defaultLine(_ field: AnalysisParameterField, l10n: L10n) -> String {
        switch field {
        case .spotSize: return l10n["Default 0.1 µm · auto-QC counter (spotSize)"]
        case .sensitivity: return l10n["Default 2 SD · auto-QC counter (peakNstd)"]
        case .dimCutoff: return l10n["Default 1 SD · auto-QC counter (redMinimumSD)"]
        case .ratio: return l10n["Default 2 × · auto-QC counter (rThresh)"]
        }
    }

    static func rangeMessage(_ field: AnalysisParameterField, l10n: L10n) -> String {
        switch field {
        case .spotSize: return l10n["Spot size must be a number above 0 and at most 100 µm."]
        case .sensitivity: return l10n["Spot sensitivity must be a number above 0 and at most 1000 SD."]
        case .dimCutoff: return l10n["Dim-spot cutoff must be a number from −1000 to 1000 SD."]
        case .ratio: return l10n["Red/green threshold must be a number above 0."]
        }
    }

    static func roleTitle(_ problem: AnalysisError, l10n: L10n) -> String {
        switch problem {
        case .missingRole(.red): return l10n["Choose the mRFP channel"]
        case .missingRole: return l10n["Choose the GFP channel"]
        case .duplicateRole: return l10n["Two roles use the same channel"]
        default: return l10n["Check the channel roles"]
        }
    }

    static func roleMessage(_ problem: AnalysisError, l10n: L10n) -> String {
        switch problem {
        case .duplicateRole: return l10n["The nuclear, mRFP and GFP channels must be different."]
        case .roleOutOfRange: return l10n["A role names a channel this series doesn’t have."]
        default: return l10n["Counting needs an mRFP and a GFP channel to tell yellow from red-only puncta."]
        }
    }

    /// Why Analyze is disabled (its tooltip).
    static func blockerReason(_ blocker: AnalyzeBlocker, l10n: L10n) -> String {
        switch blocker {
        case .noDocument: return l10n["Open a .lif file first."]
        case .multiSelect: return l10n["Select one series to analyse it."]
        case .unreadable: return l10n["This series can’t be read, so it can’t be analysed."]
        case .maxProjection: return l10n["Analysis runs on a single slice — switch to Slice"]
        case .roles(let problem): return problem == .noNuclearChannel ? l10n["No nuclear channel"] : roleTitle(problem, l10n: l10n)
        case .parameter(let field): return rangeMessage(field, l10n: l10n)
        case .noCells: return l10n["No cells marked yet"]
        }
    }

    /// A run's error in the UI's language.
    static func errorMessage(_ error: AnalysisError, l10n: L10n) -> String {
        switch error {
        case .missingRole, .duplicateRole, .roleOutOfRange: return roleTitle(error, l10n: l10n)
        case .noNuclearChannel: return l10n["Finding cells automatically needs a nuclear channel. Mark the cells by hand instead."]
        case .nonSquarePixels: return l10n["Puncta analysis needs square pixels; this series’ pixels are not square."]
        case .invalidPixelSize: return l10n["This series has no usable pixel size, so spot sizes in µm can’t be used."]
        case .maxProjection: return l10n["Analysis runs on a single slice — switch to Slice"]
        case .unreadableSeries: return l10n["This series can’t be read, so it can’t be analysed."]
        case .noCells: return l10n["There are no cells to count in. Mark cells by hand, or find them from the nuclei."]
        case .staleAnalysis: return l10n["The analysis was made on a slice this file no longer has. Analyze again."]
        default: return l10n.format("The analysis failed: %@", error.message)
        }
    }
}
