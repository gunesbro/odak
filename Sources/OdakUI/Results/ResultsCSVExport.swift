import Foundation
import OdakCore

/// Export CSV… of the results window: the per-cell table (and optionally the per-spot table as a second file)
/// from `AnalysisCSV`, written atomically (a temporary file renamed over the target, so a reader never sees half
/// a file and a failed write leaves the old file alone). File system work only: callers run it off the main actor.
public enum ResultsCSVExport {
    /// UserDefaults: whether the per-spot table is saved too (the save panel's checkbox).
    public static let spotsKey = "results.exportSpots"
    /// UserDefaults: the folder of the last CSV export.
    public static let folderKey = "results.exportFolder"

    /// "<lif name> results.csv" for one file, "Odak results.csv" for several.
    public static func defaultName(fileURL: URL?, l10n: L10n) -> String {
        let stem = fileURL?.deletingPathExtension().lastPathComponent ?? "Odak"
        return l10n.format("%@ results", stem) + ".csv"
    }

    /// The per-spot file next to `url`: "<name>_spots.csv".
    public static func spotsURL(for url: URL) -> URL {
        let stem = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent().appendingPathComponent(stem + "_spots").appendingPathExtension("csv")
    }

    /// The save panel's starting folder: the last CSV folder while it exists, else the Destination of the image
    /// exports (Settings ▸ Export's default folder, the .lif's folder or the last chosen folder).
    public static func initialFolder(store: ExportSettingsStore, lifURL: URL?) -> URL {
        if let path = store.defaults.string(forKey: folderKey) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return store.folderURL(store.lastDestination, lifURL: lifURL)
    }

    /// Writes the per-cell CSV to `url` and, when `spotsURL` is given, the per-spot CSV there; both share one
    /// header block. Returns the files written.
    public static func write(items: [AnalysedSeries], rows: [CellRow], to url: URL, spotsURL: URL?,
                             exported date: Date = Date()) throws -> [URL] {
        let header = AnalysisCSV.header(for: items, exported: date)
        let cells = Data(AnalysisCSV.cells(rows, header: header).utf8)
        let spots = spotsURL.map { _ in Data(AnalysisCSV.spots(items, header: header).utf8) }
        try cells.write(to: url, options: .atomic)
        var written = [url]
        if let spotsURL, let spots {
            try spots.write(to: spotsURL, options: .atomic)
            written.append(spotsURL)
        }
        return written
    }
}
