import SwiftUI
import AppKit
import LIFKit
import LIFAnalysis
import OdakCore

// Batch analysis (BatchAnalysis and BatchAnalysisDone boards): the Analyze tab in multi-select, the toolbar's
// progress control with its popover, and the selection grid's per-tile status. The job runs in the background (the
// batch export's pattern: a ring in the toolbar and a popover, never a modal).

/// The Analyze tab in multi-select: what is selected, the preset, the slice for each series, how cells are found,
/// "Open Results when done" and "Analyze N Series".
struct BatchAnalyzePanel: View {
    @ObservedObject var window: WindowModel
    @ObservedObject var analysis: AnalysisModel
    @ObservedObject var batch: BatchAnalysisModel
    @ObservedObject var document: OpenDocument
    @ObservedObject var center: BatchJobCenter
    @Environment(\.l10n) private var l10n

    /// "Spot size 0.10 µm · sensitivity 2.0 SD · dim cutoff 1.0 SD · red/green 2.00", marked when it differs from
    /// the preset.
    private func parametersLine(_ p: PunctaParameters, edited: Bool) -> String {
        func text(_ field: AnalysisParameterField) -> String {
            field.text(field.value(in: p)).replacingOccurrences(of: ".", with: l10n.locale.decimalSeparator ?? ".")
        }
        let line = l10n.format("Spot size %@ µm · sensitivity %@ SD · dim cutoff %@ SD · red/green %@",
                               text(.spotSize), text(.sensitivity), text(.dimCutoff), text(.ratio))
        return edited ? line + " " + l10n["(edited)"] : line
    }

    var body: some View {
        let list = batch.series(window)
        let blocker = batch.blocker(window)
        VStack(alignment: .leading, spacing: 12) {
            AnalyzeCard(spacing: 4) {
                Text(l10n.format("%lld series selected", list.count)).font(.system(size: 15, weight: .semibold))
                Text(commonLine(list)).analyzeCaption()
                Text(rolesLine(list)).analyzeCaption().fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityLabel(l10n["Selection"])
            if blocker == .maxProjection {
                AnalyzeBanner(style: .info, title: l10n["Analysis runs on a single slice — switch to Slice"],
                              message: l10n["A max projection merges puncta from different depths, so it is never counted."]) {
                    Button(l10n["Switch to Slice"]) { document.setProjection(.none) }.controlSize(.small)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                AnalyzeHeader(l10n["PRESET"])
                Picker(l10n["Preset"], selection: Binding(get: { analysis.presetName },
                                                          set: { analysis.selectPreset($0) })) {
                    ForEach(analysis.presets) { Text(verbatim: $0.name).tag($0.name) }
                }
                .labelsHidden().pickerStyle(.menu)
                .accessibilityLabel(l10n["Preset"])
                if let field = analysis.parameterProblem {
                    Text(AnalysisText.rangeMessage(field, l10n: l10n)).font(.system(size: 11)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let p = analysis.draftParameters {
                    // Owner ruling R4: the batch runs with exactly these, the window's working parameters.
                    Text(parametersLine(p, edited: p != analysis.preset.puncta))
                        .analyzeCaption()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 2)
            VStack(alignment: .leading, spacing: 8) {
                AnalyzeHeader(l10n["SLICE FOR EACH SERIES"])
                Picker(l10n["Slice for each series"], selection: $batch.policy) {
                    Text(l10n["Current (slice policy)"]).tag(SlicePolicy.current)
                    Text(l10n["Middle"]).tag(SlicePolicy.middle)
                    Text(l10n["Best focus"]).tag(SlicePolicy.bestFocus)
                }
                .labelsHidden().pickerStyle(.segmented)
                .accessibilityLabel(l10n["Slice for each series"])
                ForEach([SlicePolicy.bestFocus, .middle, .current], id: \.self) { policy in
                    Text(hint(policy, list))
                        .font(.system(size: 11))
                        .foregroundStyle(policy == batch.policy ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 2)
            AnalyzeFormRow(l10n["Cells"], width: 64,
                           help: l10n["How cells are found: grown from nuclei (CellProfiler-style), or marked by you"]) {
                Picker(l10n["Cells"], selection: $batch.cells) {
                    Text(l10n["From nuclei (automatic)"]).tag(AnalysisCellSource.nuclei)
                    Text(l10n["Keep each series’ cells"]).tag(AnalysisCellSource.existing)
                }
                .labelsHidden().pickerStyle(.menu)
                .accessibilityLabel(l10n["Cells"])
            }
            .padding(.horizontal, 2)
            Toggle(l10n["Open Results when done"], isOn: $batch.openResultsWhenDone)
                .toggleStyle(.checkbox).font(.system(size: 12))
                .padding(.horizontal, 2)
            if let job = center.runningAnalysis(of: document.id) {
                BatchRunningButton(job: job)
            } else {
                Button { batch.requestStart(window, l10n: l10n) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill").font(.system(size: 10))
                        Text(l10n.format("Analyze %lld Series", list.count))
                        KeyCap("⌥⌘A")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(blocker != nil)
                .help(blocker.map { AnalysisText.blockerReason($0, l10n: l10n) }
                      ?? AppCommands.help(AnalysisCommandID.analyze, l10n))
            }
            Divider().padding(.top, 6)
            Text(l10n["Keeps running if you close this or switch series. One combined results table."])
                .analyzeCaption().fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        .padding(.top, 10)
    }

    /// "1024 × 1024 · 3 channels · 8 slices · 8-bit" when the series share them.
    private func commonLine(_ list: [Int]) -> String {
        let infos = list.map { document.file.series[$0] }
        guard let first = infos.first else { return "" }
        let bits = first.channels.first?.bitDepth ?? 0
        let same = infos.allSatisfy {
            $0.width == first.width && $0.height == first.height && $0.channels.count == first.channels.count
                && $0.depth == first.depth && ($0.channels.first?.bitDepth ?? 0) == bits
        }
        guard same else { return l10n["Sizes, channels or slices differ between series"] }
        var parts = ["\(first.width) × \(first.height)", l10n.format("%lld channels", first.channels.count)]
        if first.depth > 1 { parts.append(l10n.format("%lld slices", first.depth)) }
        if bits > 0 { parts.append(l10n.format("%lld-bit (bit depth)", bits)) }
        return parts.joined(separator: " · ")
    }

    /// "Nuclei Ch1 DAPI · mRFP Ch3 · GFP Ch2 — same in all 6".
    private func rolesLine(_ list: [Int]) -> String {
        let roles = list.map { analysis.roles(for: $0) }
        guard let first = roles.first, let firstSeries = list.first else { return "" }
        guard roles.allSatisfy({ $0 == first }) else {
            return l10n["Channel roles differ between series; each uses its own."]
        }
        let channels = document.file.series[firstSeries].channels
        func name(_ c: Int?, full: Bool) -> String {
            guard let c, channels.indices.contains(c) else { return "—" }
            return full ? AnalyzeTab.channelTitle(c, channels[c], l10n: l10n) : ViewerFormat.channelName(c, l10n: l10n)
        }
        return l10n.format("Nuclei %@ · mRFP %@ · GFP %@ — same in all %@", name(first.nuclei, full: true),
                           name(first.red, full: false), name(first.green, full: false),
                           l10n.count(list.count, .possessiveLocative))
    }

    private func hint(_ policy: SlicePolicy, _ list: [Int]) -> String {
        switch policy {
        case .current:
            let slices = list.prefix(12).map { "\(document.lastViewedSlice($0) + 1)" }
            return l10n.format("Current: the slice each series was last viewed on (%@).",
                               slices.joined(separator: ", ") + (list.count > 12 ? ", …" : ""))
        case .middle:
            let depths = Set(list.map { document.file.series[$0].depth })
            if depths.count == 1, let depth = depths.first {
                return l10n.format("Middle: slice %@ of %lld in every series.",
                                   l10n.count(SlicePolicy.middleSlice(depth: depth) + 1, .ordinalPossessive), depth)
            }
            return l10n["Middle: the middle slice of each series (⌈n/2⌉ of n)."]
        case .bestFocus:
            return l10n["Best focus: the slice with the sharpest mRFP (highest variance of the Laplacian), chosen per series."]
        }
    }
}

/// "Analysing… 3 of 6" (disabled) while the batch runs.
private struct BatchRunningButton: View {
    @ObservedObject var job: BatchAnalysisJob
    @Environment(\.l10n) private var l10n

    var body: some View {
        let c = job.counts
        Button {} label: {
            HStack(spacing: 6) {
                BatchItemRing(fraction: job.fraction, size: 13, lineWidth: 2)
                Text(l10n.format("Analysing… %@ of %@", l10n.count(c.finished, .possessive), l10n.count(c.total, .ablative)))
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered).controlSize(.large)
        .disabled(true)
    }
}

// MARK: - Toolbar

/// The toolbar's progress control for the window document's batch analysis; nothing when there is none.
struct BatchAnalysisProgressControl: View {
    @ObservedObject var window: WindowModel
    @ObservedObject var center: BatchJobCenter

    var body: some View {
        if let doc = window.document, let job = center.currentAnalyses[doc.id] {
            BatchAnalysisProgressButton(window: window, batch: window.batchAnalysis, job: job, document: doc)
        }
    }
}

private struct BatchAnalysisProgressButton: View {
    let window: WindowModel
    @ObservedObject var batch: BatchAnalysisModel
    @ObservedObject var job: BatchAnalysisJob
    let document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        let c = job.counts
        let warn = c.skipped + c.failed + c.warned > 0 || job.state == .cancelled
        let text: String
        if !job.isFinished {
            text = l10n.format("Analysis progress — %@ of %@", l10n.count(c.finished, .possessive),
                               l10n.count(c.total, .ablative))
        } else {
            text = warn ? l10n["Analysis finished with a warning"] : l10n["Analysis finished"]
        }
        let label = l10n.format("%@ (%@)", text, AppCommands.command(AnalysisCommandID.analyze)?.shortcut?.display ?? "⌥⌘A")
        return Button { batch.showProgress.toggle() } label: {
            ProgressRing(fraction: job.fraction, finished: job.isFinished, warning: warn)
        }
        .help(label)
        .accessibilityLabel(label)
        .popover(isPresented: $batch.showProgress, arrowEdge: .bottom) {
            BatchAnalysisPopover(job: job, window: window, document: document) { batch.showProgress = false }
                .localized(l10n)
        }
    }
}

// MARK: - Popover

/// Running: title, progress with time left, one row per series, Pause/Cancel. Finished: the result with Done and
/// Open Results (with a warning or skipped series also Copy Details and Open Series), and Export CSV….
struct BatchAnalysisPopover: View {
    @ObservedObject var job: BatchAnalysisJob
    let window: WindowModel
    let document: OpenDocument
    let close: () -> Void
    @Environment(\.l10n) private var l10n

    var body: some View {
        let c = job.counts
        VStack(alignment: .leading, spacing: job.isFinished ? 10 : 12) {
            header(c)
            VStack(alignment: .leading, spacing: 4) {
                Divider()
                Text(l10n["cells · yellow / red-only / black"]).analyzeCaption()
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 4)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(job.items) { item in
                            BatchAnalysisItemRow(item: item, cells: job.spec.cells,
                                                 roles: document.analysis(for: item.series)?.roles)
                        }
                    }
                }
                .frame(height: min(300, CGFloat(job.items.count) * 36))
            }
            Divider()
            if job.isFinished { finishedButtons(c) } else { runningButtons(c) }
        }
        .padding(14)
        .frame(width: 396)
    }

    @ViewBuilder
    private func header(_ c: BatchAnalysisCounts) -> some View {
        if job.isFinished {
            let warn = c.skipped + c.failed + c.warned > 0 || job.state == .cancelled
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: warn ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 18)).foregroundStyle(warn ? Color.orange : Color.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(c)).font(.system(size: 13, weight: .semibold))
                    Text(subtitle(c)).analyzeCaption().fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.format("Analysing %lld series", c.total)).font(.system(size: 13, weight: .semibold))
                Text(verbatim: job.spec.preset.name + " · " + Self.policyName(job.spec.policy, l10n)).analyzeCaption()
            }
            VStack(alignment: .leading, spacing: 5) {
                ProgressView(value: job.fraction).accessibilityLabel(l10n.format("Analysing %lld series", c.total))
                HStack {
                    Text(l10n.format("%@ of %@ (series)", l10n.count(c.finished, .possessive), l10n.count(c.total, .ablative)))
                    Spacer()
                    Text(timeLeft)
                }
                .analyzeCaption()
            }
        }
    }

    private func runningButtons(_ c: BatchAnalysisCounts) -> some View {
        HStack(spacing: 8) {
            Text(l10n.format("Results · %lld / %lld", c.finished, c.total)).analyzeCaption()
            Spacer()
            if job.state == .paused {
                Button(l10n["Resume"]) { job.resume() }
            } else {
                Button(l10n["Pause"]) { job.pause() }
            }
            Button(l10n["Cancel"]) { job.cancel() }
        }
        .controlSize(.small)
    }

    /// BatchAnalysisDone board. All analysed: Done and Open Results. With a warning, a skipped or failed series or after
    /// a cancel: Copy Details on the left, Open Series (the first such series) and Open Results; no Done (the result
    /// stays in the toolbar until the next batch). Export CSV… (not on the board) sits on the left in both.
    private func finishedButtons(_ c: BatchAnalysisCounts) -> some View {
        let problem = job.items.first { $0.status == .skipped || $0.status == .failed || $0.isFlagged }
        let flagged = problem != nil || job.state == .cancelled
        let leading = HStack(spacing: 8) {
            if flagged {
                Button(l10n["Copy Details"]) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(details, forType: .string)
                }
                .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
            }
            Button(l10n["Export CSV…"]) { window.batchAnalysis.exportCSV(window, document: document, l10n: l10n) }
                .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
                .disabled(c.done == 0)
        }
        let trailing = HStack(spacing: 8) {
            if !flagged {
                Button(l10n["Done (batch analysis)"]) {
                    window.jobs.dismiss(job)
                    close()
                }
            }
            if let problem {
                Button(l10n["Open Series"]) {
                    window.setSelection([problem.series])
                    close()
                }
            }
            Button(l10n["Open Results"]) {
                window.showResultsWindow()
                close()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(c.done == 0)
        }
        // One row as on the board; two when the words don't fit (Turkish).
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { leading; Spacer(minLength: 4); trailing }
            VStack(alignment: .trailing, spacing: 8) {
                leading.frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
        }
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Text

    private func title(_ c: BatchAnalysisCounts) -> String {
        if job.state == .cancelled { return l10n["Analysis cancelled"] }
        if c.done == c.total { return l10n.format("Analysed %lld series", c.total) }
        return l10n.format("Analysed %@ of %@ series", l10n.count(c.done, .possessive), "\(c.total)")
    }

    private func subtitle(_ c: BatchAnalysisCounts) -> String {
        let n: (Int) -> String = { $0.formatted(.number.locale(l10n.locale)) }
        if c.done == c.total, job.state != .cancelled {
            return l10n.format("%@ cells · %@ yellow · %@ red-only · %@ black · Y/R %@", n(c.cells), n(c.yellow),
                               n(c.red), n(c.black),
                               AnalysisText.ratio(ResultsTable.ratio(yellow: c.yellow, red: c.red), l10n: l10n))
        }
        var parts: [String] = []
        if job.state == .cancelled, c.done < c.total {
            parts.append(l10n.format("Analysed %@ of %@ series", l10n.count(c.done, .possessive), "\(c.total)"))
        }
        if c.skipped > 0 { parts.append(l10n.format("%lld skipped", c.skipped)) }
        if c.kept > 0 { parts.append(l10n.format("%lld already analysed", c.kept)) }
        if c.failed > 0 { parts.append(l10n.format("%lld failed", c.failed)) }
        if c.warned > 0 { parts.append(c.warned == 1 ? l10n["1 warning"] : l10n.format("%lld warnings", c.warned)) }
        parts.append(l10n.format("%@ cells", n(c.cells)))
        return parts.joined(separator: " · ")
    }

    private var timeLeft: String {
        if job.state == .paused { return l10n["Paused"] }
        guard let seconds = job.secondsLeft() else { return "" }
        if seconds < 60 { return l10n.format("About %lld seconds left", max(1, Int(seconds.rounded()))) }
        return l10n.format("About %lld minutes left", Int((seconds / 60).rounded(.up)))
    }

    /// One line per series, for the clipboard.
    private var details: String {
        job.items.map { item in
            var line = item.seriesName + ": " + BatchAnalysisItemRow.statusText(item, l10n: l10n)
            if item.status == .done { line += " · " + BatchAnalysisItemRow.countsText(item) }
            if let reason = BatchAnalysisItemRow.reason(item, cells: job.spec.cells,
                                                        roles: document.analysis(for: item.series)?.roles, l10n: l10n) {
                line += " — " + reason
            }
            return line
        }.joined(separator: "\n")
    }

    static func policyName(_ policy: SlicePolicy, _ l10n: L10n) -> String {
        switch policy {
        case .current: return l10n["current slice"]
        case .middle: return l10n["middle slice"]
        case .bestFocus: return l10n["best-focus slice"]
        }
    }
}

/// One series in the popover: status icon, name, counts (or stage / status) and, for a warning or skip, why.
struct BatchAnalysisItemRow: View {
    let item: BatchAnalysisItem
    let cells: AnalysisCellSource
    let roles: ChannelRoles?
    @Environment(\.l10n) private var l10n

    var body: some View {
        let style = Self.symbol(item)
        let reason = Self.reason(item, cells: cells, roles: roles, l10n: l10n)
        let red = item.status == .skipped || item.status == .failed
        HStack(alignment: .top, spacing: 9) {
            Group {
                if item.status == .running {
                    BatchItemRing(fraction: item.progress?.fraction ?? 0, size: 12.4, lineWidth: 2.2)
                } else {
                    Image(systemName: style.name).foregroundStyle(style.color)
                }
            }
            .frame(width: 16, height: 16)
            .accessibilityLabel(Self.statusText(item, l10n: l10n))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(item.seriesName).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(trailing).font(.system(size: 11).monospaced())
                        .foregroundStyle(red ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                }
                if item.status == .running {
                    ProgressView(value: item.progress?.fraction ?? 0).progressViewStyle(.linear).controlSize(.mini)
                }
                if let reason {
                    Text(reason).font(.system(size: 11))
                        .foregroundStyle(red ? Color.red : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if item.keptHandEditedCells, item.status == .done {
                    Text(l10n["Hand-edited cells kept; puncta recounted in them."]).analyzeCaption()
                }
            }
        }
        .padding(EdgeInsets(top: 3, leading: 4, bottom: 3, trailing: 4))
        .frame(minHeight: 30)
        .accessibilityElement(children: .combine)
    }

    private var trailing: String {
        switch item.status {
        case .done: return Self.countsText(item)
        case .running: return Self.stageText(item, l10n: l10n, percent: true)
        default: return Self.statusText(item, l10n: l10n)
        }
    }

    /// "12 · 148 / 203 / 9".
    static func countsText(_ item: BatchAnalysisItem) -> String {
        "\(item.cells) · \(item.yellow) / \(item.red) / \(item.black)"
    }

    /// "Finding cells 45%" (or "Finding cells…" without the percentage).
    static func stageText(_ item: BatchAnalysisItem, l10n: L10n, percent: Bool) -> String {
        let stage: String
        switch item.progress?.stage {
        case nil: stage = item.slice == nil ? l10n["Choosing the slice"] : l10n["Reading planes"]
        case .readingPlanes?: stage = l10n["Reading planes"]
        case .findingNuclei?: stage = l10n["Finding nuclei"]
        case .growingCells?: stage = l10n["Finding cells"]
        case .detectingPuncta?: stage = l10n["Finding puncta"]
        case .measuring?: stage = l10n["Measuring"]
        }
        guard percent else { return stage + "…" }
        return l10n.format("%@ %lld%% (stage)", stage, Int(((item.progress?.fraction ?? 0) * 100).rounded()))
    }

    static func statusText(_ item: BatchAnalysisItem, l10n: L10n) -> String {
        switch item.status {
        case .queued: return l10n["Queued"]
        case .running: return l10n["Analysing"]
        case .done: return item.isFlagged ? l10n["Done with a warning"] : l10n["Done (status)"]
        case .skipped: return l10n["Skipped"]
        case .failed: return l10n["Failed"]
        case .cancelled: return l10n["Cancelled"]
        case .kept: return l10n["Already analysed"]
        }
    }

    static func symbol(_ item: BatchAnalysisItem) -> (name: String, color: Color) {
        switch item.status {
        case .queued: return ("circle.dashed", .secondary)
        case .running: return ("circle.dashed", .accentColor)
        case .done: return item.isFlagged ? ("exclamationmark.triangle", .orange) : ("checkmark.circle", .green)
        case .skipped, .failed: return ("xmark.circle", .red)
        case .cancelled: return ("xmark.circle", .secondary)
        case .kept: return ("minus.circle", .secondary)
        }
    }

    /// The first warning of a done series, or why a series was skipped or failed.
    static func reason(_ item: BatchAnalysisItem, cells: AnalysisCellSource, roles: ChannelRoles?,
                       l10n: L10n) -> String? {
        switch item.status {
        case .done:
            // Every warning (owner ruling: a saturated channel and an out-of-focus slice are both flagged).
            let lines = item.warnings.compactMap { warning -> String? in
                switch warning {
                case let .saturated(channel, percent):
                    let name = AnalysisText.channelRoleName(channel, roles: roles ?? ChannelRoles(), l10n: l10n)
                    return l10n.format("%@ %@ saturated — counts may be underestimated", name,
                                       AnalysisText.percent(percent, l10n: l10n))
                case .outOfFocus:
                    return l10n.format("Slice %lld looks out of focus", (item.slice ?? 0) + 1)
                case .noPuncta:
                    return l10n.format("No puncta found on slice %lld", (item.slice ?? 0) + 1)
                case .noCells:
                    return nil
                }
            } + (item.note == .parametersChanged
                 ? [l10n["Its threshold changed while the batch ran: parameters differ from the batch."]] : [])
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        case .skipped where item.note == .analysedSeparately:
            return l10n["Analysed or edited separately while the batch ran; not part of this batch."]
        case .skipped:
            let action = l10n["Open it and mark cells by click or drawing."]
            if item.error == .noNuclearChannel { return l10n["No nuclear channel."] + " " + action }
            if cells == .existing { return l10n["No cells marked yet."] + " " + action }
            return l10n.format("No nuclei found on slice %@.", l10n.count((item.slice ?? 0) + 1, .locative)) + " " + action
        case .failed:
            if let error = item.error { return AnalysisText.errorMessage(error, l10n: l10n) }
            return item.message
        default:
            return nil
        }
    }
}

// MARK: - Selection grid

/// A tile's analysis status in the selection grid (Analyze tab in multi-select): the HUD chip (done counts, the
/// running stage, "Queued", skipped) over the thumbnail, or the slice the series is (to be) analysed on.
struct BatchAnalysisTileStatus: View {
    enum Part { case chip, slice }
    let index: Int
    let part: Part
    @ObservedObject var document: OpenDocument
    @ObservedObject var center: BatchJobCenter
    @ObservedObject var batch: BatchAnalysisModel

    var body: some View {
        if let job = center.currentAnalyses[document.id] ?? center.runningAnalysis(of: document.id),
           job.item(for: index) != nil {
            TileJobStatus(index: index, part: part, job: job, document: document)
        } else {
            TileBadge(part: part, item: nil, analysis: document.analysis(for: index),
                      slice: document.plannedSlice(batch.policy, series: index))
        }
    }
}

private struct TileJobStatus: View {
    let index: Int
    let part: BatchAnalysisTileStatus.Part
    @ObservedObject var job: BatchAnalysisJob
    let document: OpenDocument

    var body: some View {
        let item = job.item(for: index)
        // A finished batch shows the slices it used; a running one too (best focus: once chosen).
        TileBadge(part: part, item: item, analysis: document.analysis(for: index), slice: item?.slice)
    }
}

/// One chip: an optional ring or symbol and a text, computed in `chip` (one view type for every state).
private struct TileBadge: View {
    let part: BatchAnalysisTileStatus.Part
    let item: BatchAnalysisItem?
    let analysis: SeriesAnalysis?
    let slice: Int?
    @Environment(\.l10n) private var l10n

    private struct Chip {
        var ring: Double?
        var symbol: String?
        var tint: Color = .clear
        var text: String
        var dim = false
        var mono = false
    }

    private func chip() -> Chip? {
        if let item, item.status == .running {
            return Chip(ring: item.progress?.fraction ?? 0,
                        text: BatchAnalysisItemRow.stageText(item, l10n: l10n, percent: false))
        }
        if let item, item.status == .queued { return Chip(text: l10n["Queued"], dim: true) }
        if let item, item.status == .skipped || item.status == .failed {
            return Chip(symbol: "xmark.circle.fill", tint: Color(red: 1, green: 0.41, blue: 0.38),
                        text: BatchAnalysisItemRow.statusText(item, l10n: l10n))
        }
        guard let analysis, item?.status != .cancelled else { return nil }
        let c = analysis.counts()
        let flagged = item.map(\.isFlagged) ?? !analysis.warnings.isEmpty
        return Chip(symbol: flagged ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    tint: flagged ? Color.orange : Color(red: 0.19, green: 0.82, blue: 0.35),
                    text: "\(analysis.cells.count) · \(c.yellow)/\(c.red)/\(c.black)", mono: true)
    }

    var body: some View {
        switch part {
        case .slice:
            if let slice {
                Text(l10n.format("Slice %lld", slice + 1)).font(.system(size: 11)).foregroundStyle(Color(white: 0.71))
            }
        case .chip:
            if let chip = chip() {
                HStack(spacing: 5) {
                    if let ring = chip.ring { BatchItemRing(fraction: ring, size: 11, lineWidth: 1.8) }
                    if let symbol = chip.symbol { Image(systemName: symbol).foregroundStyle(chip.tint) }
                    Text(verbatim: chip.text)
                        .font(.system(size: 11, design: chip.mono ? .monospaced : .default))
                        .foregroundStyle(Color(white: chip.dim ? 0.71 : 0.93))
                }
                .font(.system(size: 11))
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(8)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The board's small progress ring (a running series, the disabled "Analysing…" button).
struct BatchItemRing: View {
    let fraction: Double
    let size: CGFloat
    let lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.35), lineWidth: lineWidth)
            Circle().trim(from: 0, to: CGFloat(min(1, max(0.04, fraction))))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
