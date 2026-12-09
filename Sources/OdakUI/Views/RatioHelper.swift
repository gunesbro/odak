import SwiftUI
import AppKit
import Combine
import LIFKit
import LIFAnalysis
import OdakCore

// v1.1 Task D2: the red/green threshold helper (RatioHelper board). A popover from the Analyze tab's Adjust… glyph:
// a histogram of the detected puncta's mRFP / GFP ratios (log axis 0.1…10) with a draggable threshold, a slider,
// a crop of one cell whose spots recolour live, the counts, and Confirm (stored in the preset, owner decision 2).
// Dragging re-classifies the analysis through `OpenDocument.reclassify` (one "Change Threshold" undo step).

/// The puncta's ratios for the helper (pure; tested). Black (dim) spots are left out: rThresh never changes them.
struct RatioHistogram: Equatable, Sendable {
    static let binCount = 40
    /// The axis: 10^-1 … 10^1.
    static let minimum = 0.1
    static let maximum = 10.0

    /// mRFP and GFP of every yellow or red-only spot.
    let red: [Double]
    let green: [Double]
    /// Spots per bin of the log axis (ratios beyond the axis in the end bins; G = 0 in the last).
    let bins: [Int]
    let black: Int

    init(_ spots: [Spot]) {
        var red: [Double] = [], green: [Double] = [], black = 0
        var bins = [Int](repeating: 0, count: Self.binCount)
        for spot in spots {
            if spot.cls == .black {
                black += 1
                continue
            }
            red.append(Double(spot.red))
            green.append(Double(spot.green))
            bins[Self.bin(Self.ratio(red: Double(spot.red), green: Double(spot.green)))] += 1
        }
        self.red = red
        self.green = green
        self.bins = bins
        self.black = black
    }

    var count: Int { red.count }

    static func ratio(red: Double, green: Double) -> Double { green > 0 ? red / green : .infinity }

    /// 0…1 along the log axis (clamped).
    static func position(_ ratio: Double) -> Double {
        guard ratio > 0 else { return 0 }
        guard ratio.isFinite else { return 1 }
        return min(1, max(0, (log10(ratio) + 1) / 2))
    }

    static func bin(_ ratio: Double) -> Int { min(binCount - 1, max(0, Int((position(ratio) * Double(binCount)).rounded(.down)))) }

    /// The ratio at the middle of bin `k`.
    static func binCenter(_ k: Int) -> Double { pow(10, (Double(k) + 0.5) / Double(binCount) * 2 - 1) }

    /// A threshold as the helper sets it: two decimals, within the axis.
    static func rounded(_ r: Double) -> Double {
        guard r.isFinite else { return maximum }
        return min(maximum, max(minimum, (r * 100).rounded() / 100))
    }

    /// The threshold at `x` (0…1) along the axis.
    static func threshold(atPosition x: Double) -> Double { rounded(pow(10, min(1, max(0, x)) * 2 - 1)) }

    /// Yellow and red-only at threshold `r`, as `Puncta.classify` decides (R > G × r → red-only).
    func counts(threshold r: Double) -> (yellow: Int, red: Int) {
        var n = 0
        for i in red.indices where red[i] > green[i] * r { n += 1 }
        return (red.count - n, n)
    }

    /// Spots whose class differs between thresholds `a` and `b`.
    func changed(from a: Double, to b: Double) -> Int {
        var n = 0
        for i in red.indices where (red[i] > green[i] * a) != (red[i] > green[i] * b) { n += 1 }
        return n
    }
}

/// A crop of the image around one cell and its spots, recoloured with the threshold. Built off the main actor from
/// the analysed slice's raw mRFP / GFP (and nuclear) planes and the analysis' own cell record, so it never depends
/// on what the viewer shows (split view, hidden overlay, an overlay not rebuilt yet).
///
/// `@unchecked Sendable`: immutable; `CGImage` and `CGPath` are immutable and thread-safe.
struct RatioPreview: @unchecked Sendable {
    let image: CGImage
    /// The crop in image pixels.
    let rect: CGRect
    let cell: Int
    /// Spot centre (image pixels), mRFP, GFP.
    let spots: [(point: CGPoint, red: Double, green: Double)]
    /// Dim (black) spots, drawn as grey crosses: the threshold never changes them.
    let black: [CGPoint]
    /// The cell's exact outline and number position (image pixels).
    let outline: CGPath
    let label: CGPoint

    /// The `preferred` cell, else the one with most yellow and red-only puncta; nil without a cell or planes.
    static func build(_ a: SeriesAnalysis, file: AnalysisFile, preferred: Int?) -> RatioPreview? {
        HeavyWorkProbe.note("ratio preview")
        guard a.width > 0, a.height > 0, let redChannel = a.roles.red, let greenChannel = a.roles.green else { return nil }
        var puncta: [Int: Int] = [:]
        for spot in a.spots where spot.cls != .black { puncta[spot.cell, default: 0] += 1 }
        let cells = a.cells.filter { !$0.bounds.isEmpty }
        let chosen = preferred.flatMap { id in cells.first { $0.id == id } }
            ?? cells.max { (puncta[$0.id] ?? 0, -$0.id) < (puncta[$1.id] ?? 0, -$1.id) }
        guard let cell = chosen else { return nil }
        let lif = file.file
        func plane(_ channel: Int) -> Image2D<Float>? {
            guard lif.series.indices.contains(a.series), lif.series[a.series].channels.indices.contains(channel),
                  let image = try? AnalysisPlanes.image(lif.plane(series: a.series, channel: channel, z: a.z)),
                  image.width == a.width, image.height == a.height else { return nil }
            return image
        }
        guard let red = plane(redChannel), let green = plane(greenChannel) else { return nil }
        let nuclei = a.roles.nuclei.flatMap(plane)

        let b = cell.bounds
        let side = min(Int((Double(max(b.width, b.height)) * 1.15 + 8).rounded(.up)), min(a.width, a.height))
        let x0 = min(max((b.minX + b.maxX) / 2 - side / 2, 0), a.width - side)
        let y0 = min(max((b.minY + b.maxY) / 2 - side / 2, 0), a.height - side)
        guard side > 0 else { return nil }
        // Each channel stretched between its 1st and 99.5th percentile in the crop.
        func levels(_ image: Image2D<Float>) -> (Float, Float) {
            var values: [Float] = []
            values.reserveCapacity(side * side)
            for y in y0..<(y0 + side) { for x in x0..<(x0 + side) { values.append(image.pixels[y * a.width + x]) } }
            values.sort()
            let lo = values[values.count / 100], hi = values[min(values.count - 1, values.count * 995 / 1000)]
            return (lo, max(hi, lo + 1e-6))
        }
        var channels: [(image: Image2D<Float>, offset: Int, gain: Float)] = [(red, 0, 1), (green, 1, 1)]
        if let nuclei { channels.append((nuclei, 2, 0.8)) }
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        for (image, offset, gain) in channels {
            let (lo, hi) = levels(image)
            for y in 0..<side {
                for x in 0..<side {
                    let v = (image.pixels[(y + y0) * a.width + x + x0] - lo) / (hi - lo) * gain
                    bytes[(y * side + x) * 4 + offset] = UInt8(max(0, min(1, v)) * 255)
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }

        let rect = CGRect(x: x0, y: y0, width: side, height: side)
        let mask = cell.mask(width: a.width, height: a.height)
        var sumX = 0.0, sumY = 0.0, n = 0.0
        let mb = mask.bounds
        for y in mb.minY..<max(mb.minY, mb.maxY) {
            for x in mb.minX..<max(mb.minX, mb.maxX) where mask.contains(x: x, y: y) {
                sumX += Double(x) + 0.5
                sumY += Double(y) + 0.5
                n += 1
            }
        }
        let centroid = n > 0 ? CGPoint(x: sumX / n, y: sumY / n) : CGPoint(x: rect.midX, y: rect.midY)
        var spots: [(point: CGPoint, red: Double, green: Double)] = []
        var black: [CGPoint] = []
        for s in a.spots {
            let p = CGPoint(x: Double(s.x) + 0.5, y: Double(s.y) + 0.5)
            guard rect.contains(p) else { continue }
            if s.cls == .black { black.append(p) } else { spots.append((p, Double(s.red), Double(s.green))) }
        }
        return RatioPreview(image: image, rect: rect, cell: cell.id, spots: spots, black: black,
                            outline: OverlayGeometry.path(OverlayGeometry.pixelEdgeLoops(mask)),
                            label: OverlayGeometry.labelPoint(centroid, mask: mask))
    }
}

@MainActor
final class RatioHelperModel: ObservableObject {
    enum PreviewState: Equatable { case loading, ready, empty }

    @Published var isPresented = false
    @Published private(set) var threshold = 2.0
    @Published private(set) var histogram = RatioHistogram([])
    /// The threshold when the helper opened (Cancel goes back to it, "changed class vs." compares with it).
    private(set) var original = 2.0
    private(set) var series = 0
    private(set) var slice = 0
    private(set) var presetName = ""
    /// The preset's threshold is not confirmed yet (the first-use note shows).
    private(set) var firstUse = false
    private(set) var hasAnalysis = false
    @Published private(set) var preview: RatioPreview?
    @Published private(set) var previewState = PreviewState.empty
    weak var analysis: AnalysisModel?
    /// The document the helper opened on: Cancel reverts there even after the window moved on (UI I3).
    private weak var document: OpenDocument?

    /// The macro's default, for Reset.
    static let defaultThreshold = 2.0

    private var previewTask: Task<Void, Never>?
    private var watch: AnyCancellable?
    /// Another series, slice or projection on screen cancels the helper.
    private var viewWatch: Set<AnyCancellable> = []
    /// The cells and spot count the histogram and preview show (a new run while open rebuilds them).
    private var shownCells: [CellRecord] = []
    private var shownSpots = 0
    /// The document's last undo step when the helper opened, and whether the helper re-classified since.
    private var openUndo: UndoAction?
    private var madeStep = false
    /// Confirm or Cancel closed the helper (otherwise closing it, e.g. by clicking outside, counts as Cancel).
    private var finished = true

    /// Opens the helper on the series on screen (`delayed`: after the inspector has switched to the tab).
    func present(delayed: Bool = false) {
        prepare()
        guard delayed else {
            isPresented = true
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.isPresented = true
        }
    }

    /// Reads the series' current analysis (after a run, the one that just finished) and starts building the preview.
    func prepare() {
        guard let analysis, let doc = analysis.document else { return }
        document = doc
        series = doc.selectedSeries
        let current = doc.analysis(for: series)
        hasAnalysis = current != nil
        original = current?.parameters.rThresh ?? analysis.draftParameters?.rThresh ?? analysis.preset.puncta.rThresh
        threshold = original
        slice = current?.z ?? doc.z
        presetName = analysis.preset.name
        firstUse = !analysis.preset.rThreshConfirmed
        openUndo = doc.undoAction
        madeStep = false
        finished = false
        show(current, doc: doc)
        watch = doc.$analyses.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.analysisChanged() }
        }
        // The helper belongs to the series and slice it opened on: moving away cancels it (reverting its threshold).
        viewWatch = []
        let z = doc.z, projection = doc.projection, opened = series
        doc.$selectedSeries.dropFirst().sink { [weak self] value in
            if value != opened { self?.cancelSoon() }
        }.store(in: &viewWatch)
        doc.$z.dropFirst().sink { [weak self] value in
            if value != z { self?.cancelSoon() }
        }.store(in: &viewWatch)
        doc.$projection.dropFirst().sink { [weak self] value in
            if value != projection { self?.cancelSoon() }
        }.store(in: &viewWatch)
    }

    /// The publishers fire before the value is stored: cancel on the next main-actor turn.
    nonisolated private func cancelSoon() {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            self.cancel()
        }
    }

    /// The window closes or loads another file: Cancel if the helper is open, while its document is still known.
    func close() {
        if !finished { cancel() }
        isPresented = false
        viewWatch = []
        watch = nil
    }

    private func show(_ current: SeriesAnalysis?, doc: OpenDocument) {
        histogram = RatioHistogram(current?.spots ?? [])
        shownCells = current?.cells ?? []
        shownSpots = current?.spots.count ?? 0
        previewTask?.cancel()
        guard let current else {
            preview = nil
            previewState = .empty
            return
        }
        previewState = .loading
        let file = AnalysisFile(doc.file)
        let preferred = analysis?.editing.selection.first
        previewTask = Task { @MainActor [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                RatioPreview.build(current, file: file, preferred: preferred)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.preview = built
            self.previewState = built == nil ? .empty : .ready
        }
    }

    /// Another run or a cell edit while the helper is open: show its puncta and cells.
    private func analysisChanged() {
        guard !finished, let doc = document, doc.selectedSeries == series,
              let current = doc.analysis(for: series),
              current.cells != shownCells || current.spots.count != shownSpots else { return }
        show(current, doc: doc)
    }

    /// Sets the threshold and re-classifies the analysis at once (the overlay and counts recolour live).
    func setThreshold(_ r: Double) {
        let value = RatioHistogram.rounded(r)
        guard value != threshold else { return }
        threshold = value
        apply(value)
    }

    func reset() { setThreshold(Self.defaultThreshold) }

    /// Re-classifies the helper's own series (whatever is on screen now); the Analyze tab's field follows, through
    /// live preview only while that series is on screen, so the value is never carried to another series.
    private func apply(_ value: Double) {
        guard let doc = document else { return }
        if let current = doc.analysis(for: series) {
            var p = current.parameters
            p.rThresh = value
            if p != current.parameters { madeStep = true }
            _ = try? doc.reclassify(series: series, parameters: p)
        }
        // The field follows quietly when another series is on screen (live preview must not carry it there).
        analysis?.setValue(value, for: .ratio, live: doc.selectedSeries == series && !doc.isClosed)
    }

    /// Confirm needs puncta to judge the threshold by.
    var canConfirm: Bool { hasAnalysis && histogram.count > 0 }

    /// Confirm: keeps the threshold and stores it, confirmed, in the preset.
    func confirm() {
        guard let analysis, canConfirm else { return }
        finished = true
        watch = nil
        viewWatch = []
        analysis.presetStore.confirmRThreshold(threshold, forPreset: presetName)
        analysis.reloadPresets()
        isPresented = false
    }

    /// Cancel: back to the threshold the helper opened with, without leaving an undo step behind.
    func cancel() {
        finished = true
        watch = nil
        viewWatch = []
        revert()
        isPresented = false
    }

    /// The popover closed (clicking outside it counts as Cancel).
    func dismissed() {
        guard !finished else { return }
        finished = true
        watch = nil
        viewWatch = []
        revert()
    }

    private func revert() {
        guard threshold != original || madeStep else { return }
        threshold = original
        if madeStep, openUndo != .changeThreshold, let doc = document, doc.selectedSeries == series,
           doc.undoAction == .changeThreshold {
            // The helper's own step (re-classifications coalesce into one): undo it.
            _ = doc.undo()
            analysis?.setValue(original, for: .ratio, live: !doc.isClosed)
        } else {
            apply(original)
        }
        madeStep = false
    }
}

extension WindowModel {
    /// The red/green threshold helper (Adjust…, and the first explicit Analyze with an unconfirmed preset).
    func showRatioHelper() {
        guard document != nil, !isMultiSelect else { return }
        let switching = inspectorTab != .analyze || !showInspector
        inspectorTab = .analyze
        showInspector = true
        analysis.ratioHelper.present(delayed: switching)
    }
}

/// The Analyze tab's Adjust… glyph next to the red/green threshold, with the helper's popover.
struct RatioHelperButton: View {
    @ObservedObject var helper: RatioHelperModel
    let window: WindowModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        Button { window.showRatioHelper() } label: {
            ThresholdHistogramGlyph().frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Color.accentColor)
        .help(l10n["Open the red/green threshold helper"])
        .accessibilityLabel(l10n["Adjust…"])
        .popover(isPresented: $helper.isPresented, arrowEdge: .leading) {
            RatioHelperView(helper: helper).localized(l10n)
                .onDisappear { helper.dismissed() }
        }
    }
}

/// The helper's content (560 points wide).
struct RatioHelperView: View {
    @ObservedObject var helper: RatioHelperModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        let h = helper.histogram
        let r = helper.threshold
        let counts = h.counts(threshold: r)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(l10n["Red/green threshold"]).font(.system(size: 15, weight: .semibold))
                    Text(verbatim: "rThresh").font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                }
                Text(subtitle(h)).analyzeCaption()
            }
            if helper.firstUse {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "info.circle").foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l10n["Set the red/green threshold once for these acquisition settings"])
                            .font(.system(size: 12, weight: .semibold))
                        Text(l10n.format("First analysis with the new preset “%@”. Your choice is saved in the preset and reused for every image taken with the same settings.",
                                         helper.presetName))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 0.5))
            }
            RatioHistogramView(helper: helper, yellow: counts.yellow, red: counts.red)
            HStack(spacing: 10) {
                Text(l10n["Red/green threshold"]).font(.system(size: 12))
                Slider(value: Binding(get: { RatioHistogram.position(helper.threshold) },
                                      set: { helper.setThreshold(RatioHistogram.threshold(atPosition: $0)) }),
                       in: 0...1, step: 0.005)
                    .labelsHidden()
                    .accessibilityLabel(l10n["Red/green threshold"])
                    .accessibilityValue(Self.number(r))
                Text(verbatim: Self.number(r))
                    .font(.system(size: 11).monospacedDigit())
                    .frame(width: 58, height: 22, alignment: .trailing)
                    .padding(.trailing, 4)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
                Text(verbatim: "×").analyzeCaption()
                Button(l10n["Reset to 2.0"]) { helper.reset() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
            Divider()
            HStack(alignment: .top, spacing: 14) {
                RatioPreviewView(helper: helper)
                VStack(alignment: .leading, spacing: 10) {
                    Text(l10n["A punctum is red-only when mRFP > GFP × threshold; otherwise yellow."])
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text(verbatim: "\(h.changed(from: helper.original, to: r))")
                            .font(.system(size: 20, weight: .semibold).monospacedDigit())
                        Text(l10n.format("changed class vs. %@", Self.number(helper.original))).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        AnalyzeStat(value: counts.yellow, title: l10n["Yellow"], swatch: .yellow, help: nil)
                        AnalyzeStat(value: counts.red, title: l10n["Red-only"], swatch: .red, help: nil)
                    }
                    HStack(spacing: 8) {
                        Text(l10n["Yellow / red"]).foregroundStyle(.secondary)
                        Text(AnalysisText.ratio(ResultsTable.ratio(yellow: counts.yellow, red: counts.red), l10n: l10n))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    }
                }
                .font(.system(size: 12))
                .padding(.top, 4)
            }
            Divider()
            HStack(spacing: 8) {
                Text(l10n.format("Saved in “%@”", helper.presetName)).analyzeCaption()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(l10n["Cancel"]) { helper.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(l10n.format("Confirm %@", Self.number(r))) { helper.confirm() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!helper.canConfirm)
            }
            .controlSize(.regular)
        }
        .padding(16)
        .frame(width: 560)
    }

    private func subtitle(_ h: RatioHistogram) -> String {
        guard helper.hasAnalysis else { return l10n["Analyze this slice to see its puncta here."] }
        if h.black == 0 { return l10n.format("%lld puncta on slice %lld", h.count, helper.slice + 1) }
        return l10n.format("%lld puncta on slice %lld · %lld dim (black) spots not shown", h.count, helper.slice + 1,
                           h.black)
    }

    /// Thresholds always show two decimals with a point (as the field and the board: "2.00").
    nonisolated static func number(_ r: Double) -> String { String(format: "%.2f", r) }
}

/// The histogram (bars coloured by the side of the threshold they fall on), the threshold line with its value, and
/// the axis; drag anywhere on it to move the threshold.
private struct RatioHistogramView: View {
    /// The box's width in the 560-point helper.
    static let width: CGFloat = 528
    @ObservedObject var helper: RatioHelperModel
    let yellow: Int
    let red: Int
    @Environment(\.l10n) private var l10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let bins = helper.histogram.bins
        let r = helper.threshold
        let rim = colorScheme == .light ? Color.black.opacity(0.45) : Color.clear
        let label = RatioHelperView.number(r)
        VStack(spacing: 4) {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
                HStack(spacing: 6) {
                    ClassSwatch(kind: .yellow, size: 8)
                    Text(l10n["Yellow"])
                    Text(verbatim: "\(yellow)").fontWeight(.semibold).monospacedDigit()
                    Spacer(minLength: 8)
                    ClassSwatch(kind: .red, size: 8)
                    Text(l10n["Red-only"])
                    Text(verbatim: "\(red)").fontWeight(.semibold).monospacedDigit()
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10)
                .padding(.top, 6)
                Canvas { context, size in
                    // Bars in the box inset by 22 at the top and 10 at the sides (the line and its value above them).
                    let left: CGFloat = 10, w = size.width - 20, top: CGFloat = 22, height = size.height - 28
                    let most = CGFloat(max(bins.max() ?? 0, 1))
                    let gap: CGFloat = 1, bar = (w - gap * CGFloat(bins.count - 1)) / CGFloat(bins.count)
                    for (k, n) in bins.enumerated() where n > 0 {
                        let h = max(2, (CGFloat(n) / most * (height - 6)).rounded())
                        let rect = CGRect(x: left + CGFloat(k) * (bar + gap), y: top + height - h, width: bar, height: h)
                        let color = RatioHistogram.binCenter(k) > r ? AnalysisColors.red : AnalysisColors.yellow
                        context.fill(Path(rect), with: .color(color))
                        context.stroke(Path(rect), with: .color(rim), lineWidth: 0.5)
                    }
                    let x = left + CGFloat(RatioHistogram.position(r)) * w
                    context.fill(Path(CGRect(x: x - 1, y: top - 16, width: 2, height: height + 16)), with: .foreground)
                    let text = context.resolve(Text(verbatim: label).font(.system(size: 11, weight: .semibold).monospaced())
                        .foregroundColor(colorScheme == .dark ? .black : .white))
                    let textSize = text.measure(in: size)
                    // The value stays inside the box at the ends of the axis.
                    let pillWidth = textSize.width + 12
                    let pill = CGRect(x: min(max(x - pillWidth / 2, 0), size.width - pillWidth), y: top - 21,
                                      width: pillWidth, height: 18)
                    context.fill(Path(roundedRect: pill, cornerRadius: 9), with: .foreground)
                    context.draw(text, at: CGPoint(x: pill.midX, y: pill.midY), anchor: .center)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let x = (value.location.x - 10) / (Self.width - 20)
                    helper.setThreshold(RatioHistogram.threshold(atPosition: Double(x)))
                })
                .help(l10n["Drag to set the threshold (← →)"])
            }
            .frame(width: Self.width, height: 132)
            Canvas { context, size in
                let w = size.width - 20
                for tick in [0.1, 0.2, 0.5, 1, 2, 5, 10] {
                    let x = 10 + CGFloat(RatioHistogram.position(tick)) * w
                    context.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: 5)), with: .color(.secondary))
                    context.draw(Text(verbatim: tick < 1 ? String(format: "%.1f", tick) : "\(Int(tick))")
                        .font(.system(size: 10).monospaced()).foregroundColor(.secondary),
                                 at: CGPoint(x: x, y: 7), anchor: .top)
                }
            }
            .frame(width: Self.width, height: 22)
            Text(l10n["mRFP / GFP ratio per punctum (log scale)"]).analyzeCaption()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n["mRFP / GFP ratio per punctum (log scale)"])
        .accessibilityValue(label)
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.01 : -0.01
            helper.setThreshold(helper.threshold + step)
        }
    }
}

/// 180 × 180: the cell's crop with its yellow / red-only spots recoloured by the threshold.
private struct RatioPreviewView: View {
    @ObservedObject var helper: RatioHelperModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                if helper.previewState == .ready { Color.black } else { Color(nsColor: .quaternaryLabelColor) }
                if helper.previewState == .loading {
                    ProgressView().controlSize(.small)
                } else if helper.previewState == .empty {
                    Text(l10n["No cell to preview"]).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if helper.previewState == .ready, let preview = helper.preview {
                    let r = helper.threshold
                    Image(decorative: preview.image, scale: 1).resizable().interpolation(.none)
                    Canvas { context, size in
                        let k = size.width / preview.rect.width
                        let toView = CGAffineTransform(scaleX: k, y: k)
                            .translatedBy(x: -preview.rect.minX, y: -preview.rect.minY)
                        context.stroke(Path(preview.outline).applying(toView), with: .color(.white.opacity(0.82)),
                                       lineWidth: 1.5)
                        for p in preview.black.map({ $0.applying(toView) }) {
                            var cross = Path()
                            cross.move(to: CGPoint(x: p.x - 3.5, y: p.y - 3.5))
                            cross.addLine(to: CGPoint(x: p.x + 3.5, y: p.y + 3.5))
                            cross.move(to: CGPoint(x: p.x + 3.5, y: p.y - 3.5))
                            cross.addLine(to: CGPoint(x: p.x - 3.5, y: p.y + 3.5))
                            context.stroke(cross, with: .color(Color(white: 0.78)), lineWidth: 1.5)
                        }
                        for spot in preview.spots {
                            let p = CGPoint(x: (spot.point.x - preview.rect.minX) * k, y: (spot.point.y - preview.rect.minY) * k)
                            let color = spot.red > spot.green * r ? AnalysisColors.red : AnalysisColors.yellow
                            context.stroke(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)),
                                           with: .color(color), lineWidth: 2)
                        }
                        do {
                            let label = preview.label.applying(toView)
                            let pill = Path(roundedRect: AnalysisOverlayGeometry.labelPill(preview.cell, center: label),
                                            cornerRadius: 8.5)
                            context.fill(pill, with: .color(.black.opacity(0.62)))
                            context.stroke(pill, with: .color(.white.opacity(0.55)), lineWidth: 0.8)
                            context.draw(Text(verbatim: "\(preview.cell)").font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white), at: label, anchor: .center)
                        }
                    }
                }
            }
            .frame(width: 180, height: 180)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
            if helper.previewState == .ready, let preview = helper.preview {
                Text(l10n.format("Cell %lld · spots recolour as you drag", preview.cell)).analyzeCaption()
            }
        }
        .frame(width: 180, alignment: .leading)
    }
}
