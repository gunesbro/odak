import Foundation
import LIFKit
import LIFRender
import OdakCore

/// One series in the batch sheet's list.
public struct BatchSeriesRow: Identifiable, Equatable, Sendable {
    public let file: URL
    public let index: Int
    public let name: String
    public let width: Int
    public let height: Int
    public let depth: Int
    public let channels: Int
    public let readable: Bool

    public var id: String { file.path + "#\(index)" }

    /// "1024 × 1024 · 5 slices · 3 ch", as the sidebar's second line.
    func dims(_ l10n: L10n) -> String {
        var parts = ["\(width) × \(height)"]
        if depth > 1 { parts.append(l10n.format("%lld slices", depth)) }
        parts.append(l10n.format("%lld ch", channels))
        return parts.joined(separator: " · ")
    }
}

/// A .lif file in the batch sheet, with its series.
public struct BatchSourceFile: Identifiable, Equatable, Sendable {
    public let url: URL
    public let rows: [BatchSeriesRow]
    public var id: URL { url }
}

/// The batch export sheet's state: which series of which files, and the choices. Pure apart from `addFiles`
/// (which parses headers off the main actor).
@MainActor
public final class BatchExportModel: ObservableObject {
    @Published public private(set) var sources: [BatchSourceFile]
    @Published public var included: Set<String>
    @Published public var batch: BatchPreferences
    @Published public private(set) var isAdding = false
    /// Names of files that could not be added (not a LIF file, unreadable).
    @Published public private(set) var unreadableFiles: [String] = []

    public let document: OpenDocument
    public let store: ExportSettingsStore

    /// - Parameters:
    ///   - selection: the series of `document` to include.
    ///   - batch: the choices to start from; nil: Settings ▸ Export's defaults with the last batch's Z-stack and
    ///     display-settings choices and the last destination.
    ///   - zMode: overrides the Z-stack choice ("Export Max Projections…").
    public init(document: OpenDocument, selection: Set<Int>, store: ExportSettingsStore,
                batch: BatchPreferences? = nil, zMode: BatchZMode? = nil) {
        self.document = document
        self.store = store
        let source = BatchSourceFile(url: document.file.url, rows: Self.rows(document.file))
        sources = [source]
        included = Set(source.rows.filter { $0.readable && selection.contains($0.index) }.map(\.id))
        var start = batch ?? {
            let last = store.lastBatch
            return BatchPreferences(preferences: store.defaultPreferences, zMode: last?.zMode ?? .maxProjection,
                                    applyCurrent: last?.applyCurrent ?? false, destination: store.lastDestination)
        }()
        if let zMode { start.zMode = zMode }
        if start.preferences.kind == .raw, start.zMode == .maxProjection { start.zMode = .currentSlice }
        self.batch = start
    }

    nonisolated static func rows(_ file: LIFFile) -> [BatchSeriesRow] {
        file.series.enumerated().map { i, s in
            BatchSeriesRow(file: file.url, index: i, name: s.name, width: s.width, height: s.height, depth: s.depth,
                           channels: s.channels.count, readable: file.unreadable[s.id] == nil)
        }
    }

    // MARK: Selection

    public var allRows: [BatchSeriesRow] { sources.flatMap(\.rows) }
    public var selectedRows: [BatchSeriesRow] { allRows.filter { included.contains($0.id) } }
    public var readableRows: [BatchSeriesRow] { allRows.filter(\.readable) }
    public var stackCount: Int { selectedRows.filter { $0.depth > 1 }.count }
    public var allSelected: Bool { !readableRows.isEmpty && readableRows.allSatisfy { included.contains($0.id) } }

    public func setAll(_ on: Bool) {
        included = on ? Set(readableRows.map(\.id)) : []
    }

    public func toggle(_ row: BatchSeriesRow) {
        guard row.readable else { return }
        if included.contains(row.id) { included.remove(row.id) } else { included.insert(row.id) }
    }

    // MARK: Derived

    /// Why the batch cannot start (nil: it can, given at least one series).
    public var blocker: UserFacingError? {
        if batch.preferences.kind == .raw, batch.zMode == .maxProjection, stackCount > 0 { return .rawNeedsSlice }
        if case .applyCurrent(let settings) = settingsSource, !settings.contains(where: \.visible) {
            return .noVisibleChannels
        }
        return nil
    }

    public var canStart: Bool { !selectedRows.isEmpty && blocker == nil }

    public var settingsSource: SettingsSource {
        batch.applyCurrent ? .applyCurrent(document.currentSettings) : .perSeries
    }

    /// The number of files the batch writes (visible channels count as all channels for series without
    /// settings in this session).
    public var fileCount: Int {
        let prefs = batch.preferences
        return selectedRows.reduce(0) { sum, row in
            let planes = row.depth > 1 && batch.zMode == .everySlice ? row.depth : 1
            return sum + planes * (prefs.separateChannels ? visibleChannels(row) : 1)
        }
    }

    private func visibleChannels(_ row: BatchSeriesRow) -> Int {
        let settings: [ChannelSettings]?
        if batch.applyCurrent {
            settings = document.currentSettings
        } else {
            settings = row.file == document.file.url ? document.channelSettings[row.index] : nil
        }
        guard let settings else { return row.channels }
        return max(1, settings.prefix(row.channels).filter(\.visible).count)
    }

    /// The `{mode}` value of a row.
    public func mode(_ row: BatchSeriesRow) -> String {
        guard row.depth > 1 else { return "" }
        switch batch.zMode {
        case .maxProjection: return NamingTemplate.mode(maxProjection: true, z: 0, depth: row.depth)
        case .currentSlice:
            return NamingTemplate.mode(maxProjection: false, z: slice(row) ?? row.depth / 2, depth: row.depth)
        case .everySlice: return NamingTemplate.mode(maxProjection: false, z: 0, depth: row.depth)
        }
    }

    /// The slice the series on screen shows (nil for the others: the middle one).
    func slice(_ row: BatchSeriesRow) -> Int? {
        row.file == document.file.url && row.index == document.selectedSeries ? document.z : nil
    }

    /// The first file names, with extension, for the preview line.
    public func previewNames(limit: Int = 3, date: Date = Date()) -> [String] {
        let prefs = batch.preferences
        let ext = prefs.fileExtension
        return selectedRows.prefix(limit).compactMap { row in
            ExportPlacement.names(template: prefs.template, series: row.name,
                                  channels: (0..<max(row.channels, 1)).map(ExportPlacement.fileChannelName),
                                  separate: prefs.separateChannels, mode: mode(row), date: date,
                                  fileExtension: ext).first.map { $0 + "." + ext }
        }
    }

    /// The job for the selected series.
    public func spec(sessionSettings: [URL: [Int: [ChannelSettings]]]) -> BatchJobSpec {
        let items = selectedRows.map {
            BatchItem(file: $0.file, series: $0.index, seriesName: $0.name, slice: slice($0))
        }
        let destination: BatchDestination
        switch batch.destination {
        case .sameFolder: destination = .nextToEachFile
        default: destination = .folder(store.folderURL(batch.destination, lifURL: document.file.url))
        }
        let prefs = batch.preferences
        return BatchJobSpec(items: items, options: prefs.options, settingsSource: settingsSource,
                            destination: destination, template: prefs.template, conflict: prefs.conflict,
                            zMode: batch.zMode, sessionSettings: sessionSettings)
    }

    // MARK: Other files

    /// Adds .lif files and the .lif files inside folders (headers parsed off the main actor); their readable
    /// series are included. Files already listed are skipped.
    public func addFiles(_ urls: [URL]) async {
        isAdding = true
        defer { isAdding = false }
        let known = Set(sources.map { $0.url.standardizedFileURL })
        let scanned = await Task.detached(priority: .userInitiated) { Self.scan(urls, skipping: known) }.value
        for source in scanned.sources where !sources.contains(where: { $0.url == source.url }) {
            sources.append(source)
            included.formUnion(source.rows.filter(\.readable).map(\.id))
        }
        unreadableFiles = scanned.unreadable
    }

    nonisolated static func scan(_ urls: [URL], skipping known: Set<URL>) -> (sources: [BatchSourceFile], unreadable: [String]) {
        let fm = FileManager.default
        var lifs: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let found = fm.enumerator(at: url, includingPropertiesForKeys: nil,
                                          options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let next = found?.nextObject() as? URL, lifs.count < 500 {
                    if OpenCoordinator.isLIF(next) { lifs.append(next) }
                }
            } else if OpenCoordinator.isLIF(url) {
                lifs.append(url)
            }
        }
        var sources: [BatchSourceFile] = []
        var unreadable: [String] = []
        var seen = known
        let sorted = lifs.map(\.standardizedFileURL)
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        for url in sorted {
            guard seen.insert(url).inserted else { continue }
            if let file = try? LIFFile(url: url), !file.series.isEmpty {
                sources.append(BatchSourceFile(url: url, rows: rows(file)))
            } else {
                unreadable.append(url.lastPathComponent)
            }
        }
        return (sources, unreadable)
    }
}
