import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The results window (ResultsWindow board): the per-cell table of every analysed series of the open documents,
/// grouped by condition with collapsible series and summary rows, the chart and the condition summary on the
/// right, the methods/preset line at the bottom. Toolbar: scope, Copy, Methods ⓘ, Export CSV….
public struct ResultsWindow: View {
    @ObservedObject var center: ResultsCenter
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n

    public init(center: ResultsCenter = .shared) {
        self.center = center
        model = center.model
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.isEmpty {
                ResultsEmptyState()
            } else {
                HStack(spacing: 0) {
                    ResultsTableView(model: model)
                    Rectangle().fill(ResultsPalette.line).frame(width: 1)
                    ResultsSidebar(model: model)
                }
            }
            ResultsStatusBar(model: model, notice: center.notice)
        }
        .frame(minWidth: 900, minHeight: 480)
        .background(ResultsPalette.window)
        .navigationTitle(l10n["Results"])
        .toolbar { toolbar }
        .sheet(item: Binding(get: { center.methods.map(MethodsSheetItem.init) },
                             set: { if $0 == nil { center.methods = nil } })) { item in
            MethodsSheet(model: item.model) { center.methods = nil }.localized(l10n)
        }
        .onAppear { model.rebuildNow() }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(l10n["Results"]).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Picker(l10n["Scope"], selection: $model.scope) {
                    Text(l10n["All analysed series"]).tag(ResultsModel.Scope.all)
                    ForEach(model.analysedFiles, id: \.id) { file in
                        Text(file.name).tag(ResultsModel.Scope.document(file.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(model.isEmpty)
                .help(l10n["Which series the table, chart and export include"])
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                ResultsCenter.copy(model.tsv(l10n: l10n))
                center.show(notice: l10n["Table copied"])
            } label: {
                Label(l10n["Copy"], systemImage: "doc.on.doc").labelStyle(.titleAndIcon)
            }
            .help(l10n["Copy table as tab-separated text (⌘C)"])
            .disabled(model.isEmpty)
            Button {
                center.showMethodsSheet()
            } label: {
                Label(l10n["Methods"], systemImage: "info.circle").labelStyle(.iconOnly)
            }
            .help(l10n["Methods (how these numbers were made)"])
            .accessibilityLabel(l10n["Methods (how these numbers were made)"])
            .disabled(model.isEmpty)
            Button {
                center.exportCSV(l10n: l10n, parent: NSApp.keyWindow)
            } label: {
                Label(l10n["Export CSV…"], systemImage: "square.and.arrow.down").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .help(l10n["Export per-cell CSV with the methods header"])
            .disabled(model.isEmpty)
        }
    }

    private var subtitle: String {
        let files = model.fileCount
        let head: String
        if files == 1, let name = model.scopedSources.first?.item.file {
            head = name
        } else {
            head = l10n.format("%lld files", files)
        }
        return [head, l10n.format("%lld series", model.seriesCount), l10n.format("%lld cells", model.cellCount)]
            .joined(separator: " · ")
    }
}

private struct MethodsSheetItem: Identifiable {
    let model: MethodsModel
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}

// MARK: - Table

/// The board's column widths; Image takes what is left.
enum ResultsColumns {
    static let widths: [ResultsModel.Column: CGFloat] = [
        .image: 120, .series: 92, .slice: 38, .cell: 40, .area: 64, .yellow: 50, .red: 66, .black: 44, .total: 44,
        .ratio: 70, .condition: 124,
    ]
    static let gap: CGFloat = 8
    static let leading: CGFloat = 34
    static let trailing: CGFloat = 14

    static func isNumeric(_ c: ResultsModel.Column) -> Bool {
        ![.image, .series, .condition].contains(c)
    }
}

/// UI numbers in the user's locale (the copy and the CSV always use ".").
struct ResultsFormat {
    let locale: Locale

    func int(_ n: Int) -> String { n.formatted(.number.locale(locale)) }
    func area(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(0)).locale(locale)) }
    /// Two decimals; "—" when red = 0.
    func ratio(_ v: Double?) -> String {
        v.map { $0.formatted(.number.precision(.fractionLength(2)).locale(locale)) } ?? "—"
    }
    /// One decimal; "—" without cells.
    func mean(_ v: Double?) -> String {
        v.map { $0.formatted(.number.precision(.fractionLength(1)).locale(locale)) } ?? "—"
    }
}

// MARK: - Sidebar, status, empty state

struct ResultsSidebar: View {
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n
    @Environment(\.locale) private var locale

    init(model: ResultsModel) {
        self.model = model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(l10n["Puncta per cell"]).font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Picker(l10n["Puncta per cell"], selection: $model.chartGrouping) {
                    Text(l10n["By condition"]).tag(ResultsModel.ChartGrouping.condition)
                    Text(l10n["By series"]).tag(ResultsModel.ChartGrouping.series)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            }
            HStack(spacing: 12) {
                legend(ResultsPalette.yellow, ResultsPalette.yellowRim, l10n["Yellow"])
                legend(ResultsPalette.red, ResultsPalette.redRim, l10n["Red-only"])
                HStack(spacing: 5) {
                    Rectangle().fill(Color.primary).frame(width: 14, height: 2)
                    Text(l10n["mean ± SD"])
                }
                Spacer(minLength: 0)
                Picker(l10n["Chart style"], selection: $model.chartStyle) {
                    Text(l10n["Dots"]).tag(ResultsModel.ChartStyle.dots)
                    Text(l10n["Bars"]).tag(ResultsModel.ChartStyle.bars)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.mini)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            ResultsChart(categories: model.chartCategories, style: model.chartStyle)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 9).fill(ResultsPalette.raised))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ResultsPalette.line, lineWidth: 0.5))
            summaryTable
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 380)
        .background(ResultsPalette.side)
    }

    private func legend(_ fill: Color, _ rim: Color, _ title: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(fill).overlay(Circle().strokeBorder(rim, lineWidth: 0.6)).frame(width: 8, height: 8)
            Text(title)
        }
    }

    private var summaryTable: some View {
        let f = ResultsFormat(locale: locale)
        return VStack(alignment: .leading, spacing: 6) {
            Text(l10n["BY CONDITION"]).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text(l10n["Condition"]).gridColumnAlignment(.leading)
                    Text(l10n["Cells"])
                    Text(l10n["Yellow / cell"])
                    Text(l10n["Red / cell"])
                    Text(l10n["Y/R"])
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                ForEach(model.sections) { section in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text(section.condition).fontWeight(.medium).lineLimit(1)
                        Text(f.int(section.cells))
                        Text(f.mean(section.meanYellowPerCell))
                        Text(f.mean(section.meanRedPerCell))
                        Text(f.ratio(section.ratio)).fontWeight(.semibold)
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityElement(children: .combine)
                }
            }
            Text(l10n["Y/R of a group = total yellow ÷ total red-only. No statistics — export the CSV to your stats software."])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }
}

struct ResultsStatusBar: View {
    @ObservedObject var model: ResultsModel
    let notice: String?
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack {
            Text(notice ?? status).lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(ResultsPalette.bar)
        .overlay(alignment: .top) { Rectangle().fill(ResultsPalette.line).frame(height: 1) }
    }

    /// "Preset Tandem LC3 · rThresh 2.00 · Odak 1.1.0 · each CSV starts with this methods header".
    private var status: String {
        let analyses = model.scopedSources.map(\.item.analysis)
        guard !analyses.isEmpty else { return l10n.format("Odak %@", LIFKit.version) }
        let presets = Set(analyses.map(\.presetName))
        let thresholds = Set(analyses.map { MethodsText.decimal($0.parameters.rThresh, 2) })
        let versions = Set(analyses.map(\.odakVersion))
        return [
            presets.count == 1 ? l10n.format("Preset %@", presets.first ?? "") : l10n["Presets vary"],
            thresholds.count == 1 ? "rThresh " + (thresholds.first ?? "") : l10n["rThresh varies"],
            versions.count == 1 ? "Odak " + (versions.first ?? "") : "Odak " + versions.sorted().joined(separator: ", "),
            l10n["each CSV starts with this methods header"],
        ].joined(separator: " · ")
    }
}

struct ResultsEmptyState: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "tablecells").font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
            Text(l10n["No results yet"]).font(.system(size: 15, weight: .semibold))
            Text(l10n["Analyse a series in the inspector’s Analyze tab (⌥⌘A); its cells appear here, grouped by condition."])
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ResultsPalette.raised)
    }
}
