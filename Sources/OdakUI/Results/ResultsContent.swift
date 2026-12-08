import SwiftUI
import AppKit
import Combine
import LIFKit
import OdakCore

/// The results window's content in AppKit: the table (`ResultsOutlineController`), the sidebar (chart with its
/// grouping and style switches and legend, the by-condition summary, the Y/R note), the status bar (preset,
/// rThresh, Odak version; or a passing notice) and the empty state.
struct ResultsContent: NSViewRepresentable {
    let center: ResultsCenter

    func makeCoordinator() -> ResultsContentController { ResultsContentController(center: center) }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.update(l10n: context.environment.l10n, locale: context.environment.locale)
        return context.coordinator.view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(l10n: context.environment.l10n, locale: context.environment.locale)
    }
}

/// A view filled with a (dynamic) colour, redrawn for the current appearance.
final class ResultsFillView: NSView {
    var fill: NSColor
    var radius: CGFloat = 0

    init(_ fill: NSColor, radius: CGFloat = 0) {
        self.fill = fill
        self.radius = radius
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard radius > 0 else {
            fill.setFill()
            dirtyRect.fill()
            return
        }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}

@MainActor
final class ResultsContentController: NSObject {
    static func dynamic(_ dark: UInt32, _ light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            ResultsPalette.hex(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    static let barColor = dynamic(0x2b2b2d, 0xf6f6f7)
    static let sideColor = dynamic(0x242426, 0xf0f0f2)
    static let raisedColor = dynamic(0x303032, 0xffffff)

    let center: ResultsCenter
    var model: ResultsModel { center.model }
    let view = ResultsFillView(ResultsContentController.raisedColor)
    private let table: ResultsOutlineController
    private let content = NSView()
    private let sidebar = NSStackView()
    private let chartTitle = NSTextField(labelWithString: "")
    private let grouping = NSSegmentedControl()
    private let legend = NSTextField(labelWithString: "")
    private let style = NSSegmentedControl()
    private let chart = NSHostingView(rootView: AnyView(EmptyView()))
    private let summaryTitle = NSTextField(labelWithString: "")
    private let summary = NSGridView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let empty = NSStackView()
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptyBody = NSTextField(wrappingLabelWithString: "")
    private var l10n = L10n(code: "en")
    private var locale = Locale(identifier: "en")
    private var observations: [AnyCancellable] = []
    private var pending = false
    private var built = false
    /// What the chart and summary last showed (redrawn only when the table's data or the chart's options change,
    /// not for a selection or a collapsed group).
    private var shownChart: (revision: Int, grouping: ResultsModel.ChartGrouping, style: ResultsModel.ChartStyle,
                             language: String)?

    init(center: ResultsCenter) {
        self.center = center
        table = ResultsOutlineController(model: center.model)
        super.init()
        observations = [
            center.model.objectWillChange.sink { [weak self] _ in MainActor.assumeIsolated { self?.schedule() } },
            center.objectWillChange.sink { [weak self] _ in MainActor.assumeIsolated { self?.schedule() } },
        ]
    }

    private func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = false
                self?.refresh()
            }
        }
    }

    func update(l10n: L10n, locale: Locale) {
        if !built { build() }
        let changed = l10n != self.l10n || locale != self.locale
        self.l10n = l10n
        self.locale = locale
        table.update(l10n: l10n, locale: locale)
        if changed || !built { relabel() }
        built = true
        refresh()
    }

    // MARK: Building

    private func build() {
        let side = ResultsFillView(Self.sideColor)
        let bar = ResultsFillView(Self.barColor)
        let divider = ResultsFillView(.separatorColor)
        let barLine = ResultsFillView(.separatorColor)

        chartTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        grouping.segmentCount = 2
        grouping.trackingMode = .selectOne
        grouping.controlSize = .small
        grouping.target = self
        grouping.action = #selector(groupingChanged(_:))
        style.segmentCount = 2
        style.trackingMode = .selectOne
        style.controlSize = .mini
        style.target = self
        style.action = #selector(styleChanged(_:))
        for control in [chartTitle, legend] {
            control.setContentHuggingPriority(.defaultLow, for: .horizontal)
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let titleRow = NSStackView(views: [chartTitle, grouping])
        let legendRow = NSStackView(views: [legend, style])
        for row in [titleRow, legendRow] {
            row.distribution = .fill
            row.spacing = 8
        }
        let chartBox = ResultsFillView(Self.raisedColor, radius: 9)
        chart.translatesAutoresizingMaskIntoConstraints = false
        chartBox.addSubview(chart)
        summaryTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        summaryTitle.textColor = .secondaryLabelColor
        summary.rowSpacing = 4
        summary.columnSpacing = 10
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 348
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 12
        sidebar.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        for v in [titleRow, legendRow, chartBox, summaryTitle, summary, note] as [NSView] {
            sidebar.addArrangedSubview(v)
        }
        sidebar.setCustomSpacing(6, after: summaryTitle)
        for row in [titleRow, legendRow, chartBox] {
            row.widthAnchor.constraint(equalToConstant: 348).isActive = true
        }

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let icon = NSImageView(image: NSImage(systemSymbolName: "tablecells", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 36, weight: .light)
        icon.contentTintColor = .secondaryLabelColor
        emptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyBody.font = .systemFont(ofSize: 12)
        emptyBody.textColor = .secondaryLabelColor
        emptyBody.alignment = .center
        emptyBody.preferredMaxLayoutWidth = 380
        empty.orientation = .vertical
        empty.spacing = 10
        for v in [icon, emptyTitle, emptyBody] as [NSView] { empty.addArrangedSubview(v) }

        let tableView = table.scroll
        for v in [tableView, divider, side, empty] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        side.addSubview(sidebar)
        status.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(status)
        for v in [content, bar, barLine] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 28),
            barLine.topAnchor.constraint(equalTo: bar.topAnchor),
            barLine.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            barLine.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            barLine.heightAnchor.constraint(equalToConstant: 1),
            status.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            status.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -14),
            status.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            tableView.topAnchor.constraint(equalTo: content.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            tableView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            tableView.trailingAnchor.constraint(equalTo: divider.leadingAnchor),
            divider.topAnchor.constraint(equalTo: content.topAnchor),
            divider.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.trailingAnchor.constraint(equalTo: side.leadingAnchor),
            side.topAnchor.constraint(equalTo: content.topAnchor),
            side.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            side.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            side.widthAnchor.constraint(equalToConstant: 380),
            sidebar.topAnchor.constraint(equalTo: side.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: side.leadingAnchor),
            sidebar.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            chart.widthAnchor.constraint(equalToConstant: ResultsChart.size.width),
            chart.heightAnchor.constraint(equalToConstant: ResultsChart.size.height),
            chart.centerXAnchor.constraint(equalTo: chartBox.centerXAnchor),
            chart.centerYAnchor.constraint(equalTo: chartBox.centerYAnchor),
            chartBox.heightAnchor.constraint(equalToConstant: ResultsChart.size.height + 16),
            empty.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        content.setAccessibilityElement(false)
    }

    private func relabel() {
        chartTitle.stringValue = l10n["Puncta per cell"]
        grouping.setLabel(l10n["By condition"], forSegment: 0)
        grouping.setLabel(l10n["By series"], forSegment: 1)
        grouping.setAccessibilityLabel(l10n["Puncta per cell"])
        style.setLabel(l10n["Dots"], forSegment: 0)
        style.setLabel(l10n["Bars"], forSegment: 1)
        style.setAccessibilityLabel(l10n["Chart style"])
        legend.attributedStringValue = legendText()
        summaryTitle.stringValue = l10n["BY CONDITION"]
        note.stringValue = l10n["Y/R of a group = total yellow ÷ total red-only. No statistics — export the CSV to your stats software."]
        emptyTitle.stringValue = l10n["No results yet"]
        emptyBody.stringValue = l10n["Analyse a series in the inspector’s Analyze tab (⌥⌘A); its cells appear here, grouped by condition."]
    }

    /// "● Yellow  ● Red-only  ▬ mean ± SD".
    private func legendText() -> NSAttributedString {
        let out = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 11)
        func add(_ s: String, _ color: NSColor) {
            out.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color]))
        }
        add("● ", ResultsPalette.hex(0xffd60a))
        add(l10n["Yellow"] + "   ", .secondaryLabelColor)
        add("● ", ResultsPalette.hex(0xff453a))
        add(l10n["Red-only"] + "   ", .secondaryLabelColor)
        add("▬ ", .labelColor)
        add(l10n["mean ± SD"], .secondaryLabelColor)
        return out
    }

    // MARK: Refreshing

    private func refresh() {
        guard built else { return }
        let isEmpty = model.isEmpty
        empty.isHidden = !isEmpty
        table.scroll.isHidden = isEmpty
        sidebar.isHidden = isEmpty
        grouping.selectedSegment = model.chartGrouping == .series ? 1 : 0
        style.selectedSegment = model.chartStyle == .bars ? 1 : 0
        let state = (revision: model.revision, grouping: model.chartGrouping, style: model.chartStyle,
                     language: l10n.languageCode)
        if shownChart?.revision != state.revision || shownChart?.grouping != state.grouping
            || shownChart?.style != state.style || shownChart?.language != state.language {
            shownChart = state
            chart.rootView = AnyView(ResultsChart(categories: model.chartCategories, style: model.chartStyle)
                .environment(\.l10n, l10n).environment(\.locale, locale))
            rebuildSummary()
        }
        status.stringValue = center.notice ?? statusText()
    }

    private func rebuildSummary() {
        while summary.numberOfRows > 0 { summary.removeRow(at: 0) }
        let format = ResultsFormat(locale: locale)
        func cell(_ s: String, bold: Bool = false, header: Bool = false) -> NSTextField {
            let field = NSTextField(labelWithString: s)
            field.font = header ? NSFont.systemFont(ofSize: 11, weight: .semibold)
                : NSFont.monospacedDigitSystemFont(ofSize: 12, weight: bold ? .semibold : .regular)
            field.textColor = header ? NSColor.secondaryLabelColor : NSColor.labelColor
            field.lineBreakMode = .byTruncatingTail
            return field
        }
        summary.addRow(with: [l10n["Condition"], l10n["Cells"], l10n["Yellow / cell"], l10n["Red / cell"], l10n["Y/R"]]
            .map { cell($0, header: true) })
        for section in model.sections {
            let name = cell(section.condition)
            name.font = .systemFont(ofSize: 12, weight: .medium)
            summary.addRow(with: [name, cell(format.int(section.cells)), cell(format.mean(section.meanYellowPerCell)),
                                  cell(format.mean(section.meanRedPerCell)), cell(format.ratio(section.ratio), bold: true)])
        }
        if summary.numberOfColumns == 5 {
            for c in 1..<5 { summary.column(at: c).xPlacement = .trailing }
            summary.column(at: 0).width = 110
        }
    }

    /// "Preset Tandem LC3 · rThresh 2.00 · Odak 1.1.0 · each CSV starts with this methods header".
    private func statusText() -> String {
        let analyses = model.scopedSources.map(\.item.analysis)
        guard !analyses.isEmpty else { return "Odak " + LIFKit.version }
        let presets = Set(analyses.map(\.presetName))
        let thresholds = Set(analyses.map { MethodsText.decimal($0.parameters.rThresh, 2) })
        let versions = Set(analyses.map(\.odakVersion))
        return [
            presets.count == 1 ? l10n.format("Preset %@", presets.first ?? "") : l10n["Presets vary"],
            thresholds.count == 1 ? "rThresh " + (thresholds.first ?? "") : l10n["rThresh varies"],
            "Odak " + versions.sorted().joined(separator: ", "),
            l10n["each CSV starts with this methods header"],
        ].joined(separator: " · ")
    }

    // MARK: Actions

    @objc private func groupingChanged(_ sender: NSSegmentedControl) {
        model.chartGrouping = sender.selectedSegment == 1 ? .series : .condition
    }

    @objc private func styleChanged(_ sender: NSSegmentedControl) {
        model.chartStyle = sender.selectedSegment == 1 ? .bars : .dots
    }
}
