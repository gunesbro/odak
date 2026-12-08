import SwiftUI
import Accessibility

/// The results window's chart (ResultsWindow board, "Puncta per cell"): per category (condition or series) the
/// yellow and the red-only counts of every cell as dots (deterministic jitter), with the mean as a bar and ± 1 SD
/// as a whisker; or bars of the means with the same whiskers. Drawn with `Canvas` (no Swift Charts: smaller
/// binary). VoiceOver gets a text summary and an audio graph (`AXChartDescriptor`).
struct ResultsChart: View {
    let categories: [ResultsModel.ChartCategory]
    let style: ResultsModel.ChartStyle
    @Environment(\.l10n) private var l10n
    @Environment(\.locale) private var locale

    init(categories: [ResultsModel.ChartCategory], style: ResultsModel.ChartStyle) {
        self.categories = categories
        self.style = style
    }

    static let size = CGSize(width: 348, height: 250)
    static let plot = CGRect(x: 34, y: 14, width: 308, height: 196)

    var body: some View {
        Canvas { context, _ in draw(&context) }
            .frame(width: Self.size.width, height: Self.size.height)
            .accessibilityElement()
            .accessibilityLabel(l10n["Dot plot of yellow and red-only puncta per cell, grouped by condition"])
            .accessibilityValue(summary)
            .accessibilityChartDescriptor(ChartDescriptor(categories: categories, l10n: l10n))
    }

    /// "Control: 22 cells, yellow 12.2 ± 3.1, red-only 17.2 ± 4.0; …"
    var summary: String {
        categories.map { c in
            let y = c.yellowStats, r = c.redStats
            return l10n.format("%@: %lld cells, yellow %@, red-only %@", c.name, c.count,
                               Self.meanText(y, locale), Self.meanText(r, locale))
        }.joined(separator: "; ")
    }

    static func meanText(_ stats: (mean: Double, sd: Double?)?, _ locale: Locale) -> String {
        guard let stats else { return "—" }
        let mean = stats.mean.formatted(.number.precision(.fractionLength(1)).locale(locale))
        guard let sd = stats.sd else { return mean }
        return mean + " ± " + sd.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }

    /// A round axis maximum and its tick step for values up to `value` (about three to five ticks).
    static func axis(max value: Double) -> (max: Double, step: Double) {
        guard value > 0 else { return (1, 1) }
        let raw = value / 3
        let magnitude = pow(10, floor(log10(raw)))
        let step = [1.0, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= raw } ?? 10 * magnitude
        let top = max(step, (value / step).rounded(.up) * step)
        return (top, step)
    }

    /// −1…1, the same for the same cell index every time (stable snapshots, no shuffle on redraw).
    static func jitter(_ index: Int, _ salt: Int) -> Double {
        var x = UInt64(truncatingIfNeeded: index &* 2_654_435_761 &+ salt &* 40_503)
        x ^= x >> 13
        x = x &* 0x5bd1e995
        x ^= x >> 15
        return Double(x % 2001) / 1000 - 1
    }

    private func draw(_ context: inout GraphicsContext) {
        let plot = Self.plot
        let values = categories.flatMap { $0.yellow + $0.red }
        let axis = Self.axis(max: Double(values.max() ?? 0))
        func y(_ v: Double) -> CGFloat { plot.maxY - CGFloat(v / axis.max) * plot.height }

        // Grid and y labels.
        var tick = 0.0
        while tick <= axis.max + axis.step / 1000 {
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: y(tick)))
            line.addLine(to: CGPoint(x: plot.maxX, y: y(tick)))
            context.stroke(line, with: .color(ResultsPalette.separator), lineWidth: 1)
            let label = Text(tick.formatted(.number.precision(.fractionLength(0...1)).locale(locale)))
                .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
            context.draw(label, at: CGPoint(x: plot.minX - 6, y: y(tick)), anchor: .trailing)
            tick += axis.step
        }

        guard !categories.isEmpty else { return }
        let width = plot.width / CGFloat(categories.count)
        for (ci, category) in categories.enumerated() {
            let x0 = plot.minX + CGFloat(ci) * width
            let spread = min(7, width * 0.12)
            for (series, values, fill, rim, centre) in [
                (0, category.yellow, ResultsPalette.yellow, ResultsPalette.yellowRim, x0 + width * 0.32),
                (1, category.red, ResultsPalette.red, ResultsPalette.redRim, x0 + width * 0.68),
            ] {
                let stats = ResultsModel.ChartCategory.stats(values)
                if style == .bars, let stats {
                    let barWidth = min(22, width * 0.28)
                    let rect = CGRect(x: centre - barWidth / 2, y: y(stats.mean), width: barWidth,
                                      height: plot.maxY - y(stats.mean))
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(fill.opacity(0.85)))
                    context.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(rim), lineWidth: 0.6)
                } else {
                    for (i, v) in values.enumerated() {
                        let px = centre + CGFloat(Self.jitter(i, ci * 2 + series)) * spread
                        let dot = Path(ellipseIn: CGRect(x: px - 2.6, y: y(Double(v)) - 2.6, width: 5.2, height: 5.2))
                        context.fill(dot, with: .color(fill.opacity(0.85)))
                        context.stroke(dot, with: .color(rim), lineWidth: 0.6)
                    }
                }
                guard let stats else { continue }
                if let sd = stats.sd, sd > 0 {
                    var whisker = Path()
                    let top = y(min(axis.max, stats.mean + sd)), bottom = y(max(0, stats.mean - sd))
                    whisker.move(to: CGPoint(x: centre, y: top))
                    whisker.addLine(to: CGPoint(x: centre, y: bottom))
                    whisker.move(to: CGPoint(x: centre - 4, y: top))
                    whisker.addLine(to: CGPoint(x: centre + 4, y: top))
                    whisker.move(to: CGPoint(x: centre - 4, y: bottom))
                    whisker.addLine(to: CGPoint(x: centre + 4, y: bottom))
                    context.stroke(whisker, with: .color(.primary.opacity(0.7)), lineWidth: 1)
                }
                if style == .dots {
                    var mean = Path()
                    let half = min(15, width * 0.16)
                    mean.move(to: CGPoint(x: centre - half, y: y(stats.mean)))
                    mean.addLine(to: CGPoint(x: centre + half, y: y(stats.mean)))
                    context.stroke(mean, with: .color(.primary), lineWidth: 2)
                }
            }
            let name = context.resolve(Text(Self.fitted(category.name, width: width - 4))
                .font(.system(size: 11)).foregroundColor(.primary))
            context.draw(name, at: CGPoint(x: x0 + width / 2, y: 226), anchor: .center)
            let n = Text("n = \(category.count)").font(.system(size: 10)).foregroundColor(.secondary)
            context.draw(n, at: CGPoint(x: x0 + width / 2, y: 240), anchor: .center)
        }
        var axisLine = Path()
        axisLine.move(to: CGPoint(x: plot.minX, y: plot.minY - 4))
        axisLine.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        context.stroke(axisLine, with: .color(ResultsPalette.control), lineWidth: 1)
    }

    /// Shortens `name` with "…" to about `width` points of 11-point text (a fast estimate; no layout pass).
    static func fitted(_ name: String, width: CGFloat) -> String {
        let limit = max(3, Int(width / 6.2))
        guard name.count > limit else { return name }
        return String(name.prefix(limit - 1)) + "…"
    }
}

/// The chart as data for VoiceOver's audio graphs: categories on x, puncta per cell on y, one series per class.
struct ChartDescriptor: AXChartDescriptorRepresentable {
    let categories: [ResultsModel.ChartCategory]
    let l10n: L10n

    func makeChartDescriptor() -> AXChartDescriptor {
        let top = Double(categories.flatMap { $0.yellow + $0.red }.max() ?? 1)
        let x = AXCategoricalDataAxisDescriptor(title: l10n["Condition"], categoryOrder: categories.map(\.name))
        let y = AXNumericDataAxisDescriptor(title: l10n["Puncta per cell"], range: 0...max(1, top),
                                            gridlinePositions: []) { value in String(Int(value.rounded())) }
        func points(_ pick: (ResultsModel.ChartCategory) -> [Int]) -> [AXDataPoint] {
            categories.flatMap { c in pick(c).map { AXDataPoint(x: c.name, y: Double($0)) } }
        }
        return AXChartDescriptor(
            title: l10n["Puncta per cell"],
            summary: l10n["Yellow and red-only puncta of every cell, with the mean of each group"],
            xAxis: x, yAxis: y, additionalAxes: [],
            series: [AXDataSeriesDescriptor(name: l10n["Yellow"], isContinuous: false, dataPoints: points(\.yellow)),
                     AXDataSeriesDescriptor(name: l10n["Red-only"], isContinuous: false, dataPoints: points(\.red))])
    }
}
