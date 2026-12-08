import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore

// Batch progress (BatchProgress and BatchDone boards): a progress ring in the toolbar (the Safari downloads
// pattern) with a popover, never a modal. The job runs on whether or not the popover is open, and the ring
// reopens it.

/// The toolbar's progress control for the newest batch of this session; nothing when there is none.
struct ExportProgressControl: View {
    @ObservedObject var window: WindowModel
    @ObservedObject var center: BatchJobCenter

    var body: some View {
        if let record = center.current {
            ExportProgressButton(window: window, record: record)
        }
    }
}

private struct ExportProgressButton: View {
    @ObservedObject var window: WindowModel
    @ObservedObject var record: BatchJobRecord
    @Environment(\.l10n) private var l10n

    var body: some View {
        let label = Self.label(record, l10n: l10n)
        Button { window.showExportProgress.toggle() } label: {
            ProgressRing(fraction: record.fraction, finished: record.isFinished,
                         warning: record.counts.failed > 0 || record.state == .cancelled)
        }
        .help(label)
        .accessibilityLabel(label)
        .popover(isPresented: $window.showExportProgress, arrowEdge: .bottom) {
            BatchProgressView(record: record, viewer: window.viewer) {
                window.showExportProgress = false
            }
            .localized(l10n)
        }
    }

    /// "Export progress — 3 of 6 (⌥⌘E)", "Export finished (⌥⌘E)", "Export finished with 1 failure (⌥⌘E)".
    static func label(_ record: BatchJobRecord, l10n: L10n) -> String {
        let counts = record.counts
        let text: String
        if !record.isFinished {
            text = l10n.format("Export progress — %lld of %lld", counts.finished, counts.total)
        } else if counts.failed == 0 {
            text = l10n["Export finished"]
        } else {
            text = counts.failed == 1 ? l10n["Export finished with 1 failure"]
                : l10n.format("Export finished with %lld failures", counts.failed)
        }
        guard let shortcut = AppCommands.command(CommandID.showExportProgress)?.shortcut else { return text }
        return l10n.format("%@ (%@)", text, shortcut.display)
    }
}

/// A 16 pt ring filling with the finished fraction; a check (or a warning sign after failures) when done. Shared by
/// batch export and batch analysis.
struct ProgressRing: View {
    let fraction: Double
    let finished: Bool
    let warning: Bool

    var body: some View {
        Group {
            if finished {
                Image(systemName: warning ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(warning ? Color.orange : Color.green)
            } else {
                ZStack {
                    Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2.5)
                    Circle().trim(from: 0, to: CGFloat(max(0.04, fraction)))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 14, height: 14)
            }
        }
        .frame(width: 18, height: 18)
    }
}

/// The popover: per-series status, overall progress and time left, Pause/Cancel while running; the result
/// with Show in Finder, Retry Failed and Copy Details when done.
struct BatchProgressView: View {
    @ObservedObject var record: BatchJobRecord
    let viewer: ViewerState
    let close: () -> Void
    @Environment(\.l10n) private var l10n

    var body: some View {
        let counts = record.counts
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title(counts)).font(.system(size: 13, weight: .semibold))
                Text(subtitle(counts)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            if !record.isFinished {
                ProgressView(value: record.fraction)
                HStack {
                    Text(progressLine(counts))
                    Spacer()
                    Text(timeLeft)
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(record.items) { item in BatchItemRow(item: item) }
                }
            }
            .frame(height: min(260, CGFloat(record.items.count) * 34))
            Divider()
            if record.isFinished {
                finishedButtons(counts)
            } else {
                Text(l10n["Keeps running if you close this or switch series."])
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    if record.state == .paused {
                        Button(l10n["Resume"]) { record.resume() }
                    } else {
                        Button(l10n["Pause"]) { record.pause() }
                    }
                    Button(l10n["Cancel"]) { record.cancel() }
                }
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    /// Two rows so no label truncates in either language at the popover's width: the secondary actions
    /// (Retry Failed only after failures, Copy Details) above, Show in Finder and the default Done below.
    @ViewBuilder
    private func finishedButtons(_ counts: BatchCounts) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if counts.failed > 0 {
                    Button(l10n["Retry Failed"]) {
                        viewer.retryFailed(record)
                    }
                    .fixedSize()
                }
                Button(l10n["Copy Details"]) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(details, forType: .string)
                }
                .fixedSize()
            }
            .controlSize(.small)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(l10n["Show in Finder"]) {
                    NSWorkspace.shared.activateFileViewerSelecting(record.items.flatMap(\.written))
                }
                .fixedSize()
                .disabled(counts.files == 0)
                Button(l10n["Done"]) {
                    viewer.jobs.dismiss(record)
                    close()
                }
                .fixedSize()
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Text

    private func title(_ counts: BatchCounts) -> String {
        if !record.isFinished { return l10n.format("Exporting %lld series", counts.total) }
        if record.state == .cancelled { return l10n["Export cancelled"] }
        let exported = counts.done + counts.skipped
        return exported == counts.total ? l10n.format("Exported %lld series", counts.total)
            : l10n.format("Exported %lld of %lld series", exported, counts.total)
    }

    private func subtitle(_ counts: BatchCounts) -> String {
        let folder = Self.folderName(record.spec.destination, l10n: l10n)
        if !record.isFinished {
            return l10n.format("to %@ · %@ · %@", folder, Self.formatName(record.spec.options),
                               Self.zModeName(record.spec.zMode, l10n: l10n))
        }
        var parts: [String] = []
        if counts.failed > 0 { parts.append(l10n.format("%lld failed", counts.failed)) }
        parts.append(counts.files == 1 ? l10n["1 file"] : l10n.format("%lld files", counts.files))
        if counts.bytes > 0 { parts.append(ViewerFormat.fileSize(counts.bytes, locale: l10n.locale)) }
        parts.append(folder)
        return parts.joined(separator: " · ")
    }

    private func progressLine(_ counts: BatchCounts) -> String {
        var text = l10n.format("%lld of %lld", counts.finished, counts.total)
        if counts.failed > 0 { text += " · " + l10n.format("%lld failed", counts.failed) }
        return text
    }

    private var timeLeft: String {
        if record.state == .paused { return l10n["Paused"] }
        guard let seconds = record.secondsLeft() else { return "" }
        if seconds < 60 { return l10n.format("About %lld seconds left", max(1, Int(seconds.rounded()))) }
        return l10n.format("About %lld minutes left", Int((seconds / 60).rounded(.up)))
    }

    /// One line per series, for the clipboard (English status words in the UI language).
    private var details: String {
        record.items.map { item in
            var line = "\(item.file.lastPathComponent) · \(item.seriesName): " + BatchItemRow.statusText(item, l10n: l10n)
            if let failure = item.failure { line += " — " + UserFacingError(batch: failure).message(l10n) }
            for url in item.written { line += "\n  " + url.path }
            return line
        }.joined(separator: "\n")
    }

    static func folderName(_ destination: BatchDestination, l10n: L10n) -> String {
        switch destination {
        case .folder(let url): return url.lastPathComponent
        case .nextToEachFile: return l10n["Same folder as the .lif"]
        }
    }

    static func formatName(_ options: ExportOptions) -> String {
        switch options.format {
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .tiff8: return "TIFF"
        case .tiffRaw: return "Raw TIFF"
        }
    }

    static func zModeName(_ mode: BatchZMode, l10n: L10n) -> String {
        switch mode {
        case .maxProjection: return l10n["Max projection"]
        case .currentSlice: return l10n["Current slice"]
        case .everySlice: return l10n["Every slice"]
        }
    }
}

/// One series in the popover: name, status and, for a failure, why.
private struct BatchItemRow: View {
    let item: BatchItem
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            icon.frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.seriesName).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                if let failure = item.failure {
                    Text(UserFacingError(batch: failure).message(l10n))
                        .font(.system(size: 11)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let mismatch = item.channelMismatch {
                    Text(l10n.format("%lld channels, settings for %lld: unmatched channels use defaults",
                                     mismatch.seriesChannels, mismatch.sourceChannels))
                        .font(.system(size: 11)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Text(trailing).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private var trailing: String {
        if case .done = item.status, item.bytes > 0 { return ViewerFormat.fileSize(item.bytes, locale: l10n.locale) }
        return Self.statusText(item, l10n: l10n)
    }

    private var icon: some View {
        let style = Self.symbol(item.status)
        return Image(systemName: style.name).foregroundStyle(style.color)
    }

    static func symbol(_ status: BatchItem.Status) -> (name: String, color: Color) {
        switch status {
        case .queued: return ("circle.dotted", .secondary)
        case .running: return ("arrow.down.circle", .accentColor)
        case .done: return ("checkmark.circle.fill", .green)
        case .failed: return ("exclamationmark.triangle.fill", .orange)
        case .skipped: return ("arrow.uturn.right.circle", .secondary)
        case .cancelled: return ("xmark.circle", .secondary)
        }
    }

    static func statusText(_ item: BatchItem, l10n: L10n) -> String {
        switch item.status {
        case .queued: return l10n["Queued"]
        case .running: return l10n["Exporting"]
        case .done: return l10n["Done"]
        case .failed: return l10n["Failed"]
        case .skipped: return l10n["Skipped"]
        case .cancelled: return l10n["Cancelled"]
        }
    }
}

extension UserFacingError {
    /// A batch item's failure, worded like the other export errors.
    init(batch failure: BatchFailure) {
        switch failure {
        case .truncated: self = .truncated
        case .damaged: self = .damaged
        case .missingData: self = .missingData
        case .unreadableDescription: self = .unreadableDescription
        case .notInFile: self = .notInFile
        case .noGraphics: self = .noGraphics
        case .graphicsFailed: self = .graphicsFailed
        case .unsupportedData: self = .unsupportedData
        case .saveFailed: self = .saveFailed
        case .fileNotFound: self = .fileNotFound
        case .noPermission: self = .noPermission
        case .folderMissing, .cannotWriteFolder: self = .cannotWriteFolder
        case .diskFull: self = .diskFull
        case .noVisibleChannels: self = .noVisibleChannels
        case .rawNeedsSlice: self = .rawNeedsSlice
        case .unknown: self = .saveFailed
        }
    }
}

// MARK: - Multi-select grid (BatchSelect board)

/// In multi-select the canvas shows the selected series as tiles, each with its own settings; the focused one
/// (whose settings are "current") is ringed. Double-click opens a series.
struct SelectionGrid: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    let thumbnails: ThumbnailStore
    @Environment(\.l10n) private var l10n
    static let side: CGFloat = 180

    var body: some View {
        let selected = model.selection.sorted()
        let analysing = model.inspectorTab == .analyze
        VStack(spacing: 18) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.side, maximum: Self.side), spacing: 16)],
                          spacing: 16) {
                    ForEach(selected, id: \.self) { index in tile(index, analysing: analysing) }
                }
                .padding(24)
            }
            Text(analysing ? l10n["Each tile shows its series at the chosen slice. Double-click to open it."]
                           : l10n["Tiles show each series with its own settings. Double-click a tile to open it."])
                .font(.system(size: 11)).foregroundStyle(Color(white: 0.7))
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .accessibilityLabel(l10n["Selected series"])
    }

    private func tile(_ index: Int, analysing: Bool) -> some View {
        let series = document.file.series[index]
        let focused = index == document.selectedSeries
        return VStack(alignment: .leading, spacing: 7) {
            ObservedThumbnail(thumbnails: thumbnails, index: index, side: Self.side,
                              settings: document.channelSettings[index])
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(focused ? Color.accentColor : Color.white.opacity(0.12), lineWidth: focused ? 2 : 0.5))
                .overlay(alignment: .topLeading) {
                    if series.depth > 1 {
                        Text(verbatim: "Z")
                            .font(.system(size: 10, weight: .semibold).monospaced())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color(white: 0.12).opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(Color(white: 0.93))
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if analysing { status(index, .chip) }
                }
            HStack(spacing: 6) {
                Text(series.name).font(.system(size: 12, weight: .medium)).foregroundStyle(Color(white: 0.93))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if analysing { status(index, .slice) }
            }
            .frame(width: Self.side, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.setSelection([index]) }
        .help(focused ? l10n["Focused — its settings are “current”"] : series.name)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func status(_ index: Int, _ part: BatchAnalysisTileStatus.Part) -> some View {
        BatchAnalysisTileStatus(index: index, part: part, document: document, center: model.jobs,
                                batch: model.batchAnalysis)
    }
}
