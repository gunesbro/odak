import Foundation
import OdakCore

/// Export CSV… of the results window: the per-cell table (and optionally the per-spot table as a second file)
/// from `AnalysisCSV`. Files start with a UTF-8 byte-order mark, so Excel reads µ, ² and Turkish letters correctly
/// (R: `fileEncoding = "UTF-8-BOM"`, pandas: `encoding = "utf-8-sig"`). Both files are first written in full to a
/// temporary folder on the same volume and only then moved over the targets, so a failure leaves the old files as
/// they were and never a cell table without its matching spot table. File system work only: callers run it off the
/// main actor.
public enum ResultsCSVExport {
    /// UserDefaults: whether the per-spot table is saved too (the save panel's checkbox).
    public static let spotsKey = "results.exportSpots"
    /// UserDefaults: the folder of the last CSV export.
    public static let folderKey = "results.exportFolder"
    /// UTF-8 byte-order mark.
    public static let bom = Data([0xEF, 0xBB, 0xBF])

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

    public static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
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
        var files: [(Data, URL)] = [(bom + Data(AnalysisCSV.cells(rows, header: header).utf8), url)]
        if let spotsURL { files.append((bom + Data(AnalysisCSV.spots(items, header: header).utf8), spotsURL)) }
        let fm = FileManager.default
        for (_, target) in files {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path])
            }
        }
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: staging) }
        var staged: [(URL, URL)] = []
        for (index, (data, target)) in files.enumerated() {
            let temp = staging.appendingPathComponent("\(index)-" + target.lastPathComponent)
            try data.write(to: temp)
            staged.append((temp, target))
        }
        for (temp, target) in staged {
            if exists(target) {
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: target)
            }
        }
        return staged.map(\.1)
    }
}
