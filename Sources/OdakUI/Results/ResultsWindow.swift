import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The results window (ResultsWindow board): the per-cell table of every analysed series of the open documents,
/// grouped by condition with collapsible series and summary rows, the chart and the condition summary on the
/// right, the methods/preset line at the bottom. Toolbar: title and scope, Copy, Methods ⓘ, Export CSV…. The
/// content is AppKit (`ResultsContent`): a far smaller binary than SwiftUI rows, and a native table.
public struct ResultsWindow: View {
    @ObservedObject var center: ResultsCenter
    @ObservedObject var model: ResultsModel
    @Environment(\.l10n) private var l10n

    public init(center: ResultsCenter = .shared) {
        self.center = center
        model = center.model
    }

    public var body: some View {
        ResultsContent(center: center)
            .frame(minWidth: 900, minHeight: 480)
            .navigationTitle(l10n["Results"])
            .toolbar { toolbar }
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
                Picker(l10n["Scope"], selection: $model.scope) {
                    Text(l10n["All analysed series"]).tag(ResultsModel.Scope.all)
                    ForEach(model.analysedFiles, id: \.id) { file in
                        Text(file.name).tag(ResultsModel.Scope.document(file.id))
                    }
                }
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
                center.showMethodsSheet(parent: NSApp.keyWindow)
            } label: {
                Label(l10n["Methods (how these numbers were made)"], systemImage: "info.circle").labelStyle(.iconOnly)
            }
            .help(l10n["Methods (how these numbers were made)"])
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

/// The board's column widths; Image takes what is left.
enum ResultsColumns {
    static func width(_ c: ResultsModel.Column) -> CGFloat {
        switch c {
        case .image: return 120
        case .series: return 92
        case .slice: return 38
        case .cell: return 40
        case .area: return 64
        case .yellow: return 50
        case .red: return 66
        case .black, .total: return 44
        case .ratio: return 70
        case .condition: return 124
        }
    }

    static let gap: CGFloat = 8

    static func isNumeric(_ c: ResultsModel.Column) -> Bool {
        switch c {
        case .image, .series, .condition: return false
        default: return true
        }
    }
}

/// UI numbers in the user's locale (the copy and the CSV always use ".").
struct ResultsFormat {
    let locale: Locale

    func int(_ n: Int) -> String { fixed(Double(n), 0) }
    func area(_ v: Double) -> String { fixed(v, 0) }
    /// Two decimals; "—" when red = 0.
    func ratio(_ v: Double?) -> String { v.map { fixed($0, 2) } ?? "—" }
    /// One decimal; "—" without cells.
    func mean(_ v: Double?) -> String { v.map { fixed($0, 1) } ?? "—" }

    func fixed(_ v: Double, _ digits: Int) -> String {
        v.formatted(.number.precision(.fractionLength(digits)).locale(locale))
    }
}
