import AppKit
import Accessibility

/// The results window's chart (ResultsWindow board, "Puncta per cell"): per category (condition or series) the
/// yellow and the red-only counts of every cell as dots (deterministic jitter), with the mean as a bar and ± 1 SD
/// of the cells as a whisker; or bars of the means with the same whiskers. Drawn by AppKit (no Swift Charts, no
/// SwiftUI hosting: a smaller binary). VoiceOver gets a label that names the style and grouping, a text summary and
/// an audio graph (`AXChart`).
final class ResultsChartView: NSView, AXChart {
    static let size = CGSize(width: 348, height: 250)
    /// The plot area in top-down coordinates (the view is flipped).
    static let plot = CGRect(x: 34, y: 14, width: 308, height: 196)

    var categories: [ResultsModel.ChartCategory] = [] { didSet { changed() } }
    var style: ResultsModel.ChartStyle = .dots { didSet { changed() } }
    var grouping: ResultsModel.ChartGrouping = .condition { didSet { changed() } }
    var l10n = L10n(code: "en") { didSet { changed() } }
    var locale = Locale(identifier: "en") { didSet { changed() } }
    nonisolated(unsafe) var accessibilityChartDescriptor: AXChartDescriptor?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { Self.size }

    private func changed() {
        needsDisplay = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(accessibilityTitle)
        setAccessibilityValue(summary)
        accessibilityChartDescriptor = makeDescriptor()
    }

    /// Names what is drawn: dots or bars, by condition or by series.
    var accessibilityTitle: String {
        switch (style, grouping) {
        case (.dots, .condition): return l10n["Dot plot of yellow and red-only puncta per cell, grouped by condition"]
        case (.dots, .series): return l10n["Dot plot of yellow and red-only puncta per cell, by series"]
        case (.bars, .condition): return l10n["Bar chart of mean yellow and red-only puncta per cell, grouped by condition"]
        case (.bars, .series): return l10n["Bar chart of mean yellow and red-only puncta per cell, by series"]
        }
    }

    /// "Control: 22 cells, yellow 12.2 ± 3.1, red-only 17.2 ± 4.0; …"
    var summary: String {
        categories.map { c in
            l10n.format("%@: %lld cells, yellow %@, red-only %@", c.name, c.count,
                        Self.meanText(c.yellowStats, locale), Self.meanText(c.redStats, locale))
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

    /// Shortens `name` with "…" to about `width` points of 11-point text.
    static func fitted(_ name: String, width: CGFloat) -> String {
        let limit = width.isFinite ? max(3, Int(max(0, width) / 6.2)) : 3
        guard name.count > limit else { return name }
        return String(name.prefix(limit - 1)) + "…"
    }

    private func draw(_ string: String, size: CGFloat, color: NSColor, mono: Bool = false, at point: CGPoint,
                      alignment: NSTextAlignment) {
        let font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
        let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        let width = text.size().width, height = text.size().height
        let x: CGFloat
        switch alignment {
        case .right: x = point.x - width
        case .center: x = point.x - width / 2
        default: x = point.x
        }
        text.draw(at: CGPoint(x: x, y: point.y - height / 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        let plot = Self.plot
        let values = categories.flatMap { $0.yellow + $0.red }
        let axis = Self.axis(max: Double(values.max() ?? 0))
        func y(_ v: Double) -> CGFloat { plot.maxY - CGFloat(v / axis.max) * plot.height }

        var tick = 0.0
        while tick <= axis.max + axis.step / 1000 {
            NSColor.separatorColor.setFill()
            NSRect(x: plot.minX, y: y(tick), width: plot.width, height: 1).fill()
            draw(tick.formatted(.number.precision(.fractionLength(0...1)).locale(locale)), size: 10,
                 color: .secondaryLabelColor, mono: true, at: CGPoint(x: plot.minX - 6, y: y(tick)), alignment: .right)
            tick += axis.step
        }
        NSColor.tertiaryLabelColor.setFill()
        NSRect(x: plot.minX, y: plot.minY - 4, width: 1, height: plot.height + 4).fill()
        guard !categories.isEmpty else { return }

        let width = plot.width / CGFloat(categories.count)
        for (ci, category) in categories.enumerated() {
            let x0 = plot.minX + CGFloat(ci) * width
            let spread = min(7, width * 0.12)
            let series: [(Int, [Int], NSColor, NSColor, CGFloat)] = [
                (0, category.yellow, ResultsPalette.yellow, ResultsPalette.yellowRim, x0 + width * 0.32),
                (1, category.red, ResultsPalette.red, ResultsPalette.redRim, x0 + width * 0.68),
            ]
            for (index, values, fill, rim, centre) in series {
                let stats = ResultsModel.ChartCategory.stats(values)
                if style == .bars, let stats {
                    let barWidth = min(22, width * 0.28)
                    let bar = NSBezierPath(roundedRect: NSRect(x: centre - barWidth / 2, y: y(stats.mean),
                                                               width: barWidth, height: plot.maxY - y(stats.mean)),
                                           xRadius: 2, yRadius: 2)
                    fill.withAlphaComponent(0.85).setFill()
                    bar.fill()
                    rim.setStroke()
                    bar.lineWidth = 0.6
                    bar.stroke()
                } else {
                    fill.withAlphaComponent(0.85).setFill()
                    rim.setStroke()
                    for (i, v) in values.enumerated() {
                        let px = centre + CGFloat(Self.jitter(i, ci * 2 + index)) * spread
                        let dot = NSBezierPath(ovalIn: NSRect(x: px - 2.6, y: y(Double(v)) - 2.6, width: 5.2, height: 5.2))
                        dot.lineWidth = 0.6
                        dot.fill()
                        dot.stroke()
                    }
                }
                guard let stats else { continue }
                NSColor.labelColor.withAlphaComponent(0.7).setStroke()
                if let sd = stats.sd, sd > 0 {
                    let top = y(min(axis.max, stats.mean + sd)), bottom = y(max(0, stats.mean - sd))
                    let whisker = NSBezierPath()
                    whisker.move(to: CGPoint(x: centre, y: top))
                    whisker.line(to: CGPoint(x: centre, y: bottom))
                    for end in [top, bottom] {
                        whisker.move(to: CGPoint(x: centre - 4, y: end))
                        whisker.line(to: CGPoint(x: centre + 4, y: end))
                    }
                    whisker.lineWidth = 1
                    whisker.stroke()
                }
                if style == .dots {
                    let half = min(15, width * 0.16)
                    NSColor.labelColor.setFill()
                    NSRect(x: centre - half, y: y(stats.mean) - 1, width: half * 2, height: 2).fill()
                }
            }
            draw(Self.fitted(category.name, width: width - 4), size: 11, color: .labelColor,
                 at: CGPoint(x: x0 + width / 2, y: 226), alignment: .center)
            draw("n = \(category.count)", size: 10, color: .secondaryLabelColor,
                 at: CGPoint(x: x0 + width / 2, y: 240), alignment: .center)
        }
    }

    /// The chart as data for VoiceOver's audio graphs: categories on x, puncta per cell on y, one series per class.
    private func makeDescriptor() -> AXChartDescriptor {
        let top = Double(categories.flatMap { $0.yellow + $0.red }.max() ?? 1)
        let x = AXCategoricalDataAxisDescriptor(title: grouping == .series ? l10n["Series"] : l10n["Condition"],
                                                categoryOrder: categories.map(\.name))
        let y = AXNumericDataAxisDescriptor(title: l10n["Puncta per cell"], range: 0...max(1, top),
                                            gridlinePositions: []) { value in value.isFinite ? String(format: "%.0f", value) : "" }
        func points(_ pick: (ResultsModel.ChartCategory) -> [Int]) -> [AXDataPoint] {
            categories.flatMap { c in pick(c).map { AXDataPoint(x: c.name, y: Double($0)) } }
        }
        return AXChartDescriptor(
            title: accessibilityTitle,
            summary: l10n["Yellow and red-only puncta of every cell, with the mean of each group"],
            xAxis: x, yAxis: y, additionalAxes: [],
            series: [AXDataSeriesDescriptor(name: l10n["Yellow"], isContinuous: false, dataPoints: points(\.yellow)),
                     AXDataSeriesDescriptor(name: l10n["Red-only"], isContinuous: false, dataPoints: points(\.red))])
    }
}
