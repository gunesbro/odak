import Foundation

/// What happens when an export's target file already exists.
public enum ConflictPolicy: String, Codable, CaseIterable, Sendable {
    /// Keep both: "a.jpg" exists → "a 2.jpg" (then "a 3.jpg", …), as the Finder names copies.
    case addNumber
    case replace
    /// Leave the existing file alone and write nothing.
    case skip
}

/// The target for `url` under `policy`: `url` itself when nothing is there (any policy) or for `.replace`;
/// the first free "name N.ext" (N ≥ 2) for `.addNumber`; nil for `.skip` when the file exists.
/// Pure apart from existence checks; it neither creates nor removes files.
public func resolveConflict(_ url: URL, policy: ConflictPolicy, fileManager: FileManager = .default) -> URL? {
    guard entryExists(url) else { return url }
    switch policy {
    case .replace: return url
    case .skip: return nil
    case .addNumber:
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let folder = url.deletingLastPathComponent()
        var n = 2
        while true {
            var candidate = folder.appendingPathComponent("\(stem) \(n)")
            if !ext.isEmpty { candidate = candidate.appendingPathExtension(ext) }
            if !entryExists(candidate) { return candidate }
            n += 1
        }
    }
}

/// Whether any directory entry is at `url`, a dangling symbolic link included (`lstat`, not following links).
func entryExists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
}

/// An export file-name template with the tokens `{series}`, `{channel}`, `{mode}` and `{date}`.
///
/// Expansion rules (owner decision 2):
/// - token values are trimmed of surrounding whitespace;
/// - `/`, `\`, `:` and control characters become `-` (in values and in the literal text), and a leading
///   "." becomes "_" so an export never turns into a hidden file;
/// - a token that expands to nothing takes the separators around it along: "{series}_{mode}" with no mode
///   gives "rfp gfp lc3", "{series}_{channel}_{mode}" with no channel gives "rfp gfp lc3_z3";
/// - `{date}` is the given date as yyyy-MM-dd (local time).
/// The extension is not part of the template.
public struct NamingTemplate: Codable, Equatable, Sendable {
    public static let defaultPattern = "{series}_{mode}"
    public static let tokens = ["{series}", "{channel}", "{mode}", "{date}"]
    /// Characters that separate parts of a name; runs of them collapse around an empty token.
    static let separators: Set<Character> = ["_", "-", " ", "."]

    public var pattern: String

    public init(pattern: String = NamingTemplate.defaultPattern) {
        self.pattern = pattern
    }

    /// `{mode}` for a view: "MIP" for a max projection, "z3" / "z03" (1-based slice, zero-padded to the
    /// digit count of `depth`) for a slice of a stack, "" for a single plane.
    public static func mode(maxProjection: Bool, z: Int, depth: Int) -> String {
        if maxProjection { return "MIP" }
        guard depth > 1 else { return "" }
        let digits = String(depth).count
        let number = String(z + 1)
        return "z" + String(repeating: "0", count: max(0, digits - number.count)) + number
    }

    /// The file name (without extension) for one exported image. Never empty ("export" as a last resort).
    public func expand(series: String, channel: String?, mode: String, date: Date) -> String {
        let values: [String: String] = [
            "series": series,
            "channel": channel ?? "",
            "mode": mode,
            "date": Self.dateString(date),
        ]
        // Split into literal text and token values; an empty value becomes a marker for separator collapsing.
        var pieces: [String] = [""]
        var rest = Substring(pattern)
        while let open = rest.firstIndex(of: "{") {
            pieces[pieces.count - 1] += Self.sanitize(String(rest[..<open]))
            let afterOpen = rest.index(after: open)
            if let close = rest[afterOpen...].firstIndex(of: "}"),
               let value = values[String(rest[afterOpen..<close])] {
                let cleaned = Self.sanitize(value.trimmingCharacters(in: .whitespacesAndNewlines))
                if cleaned.isEmpty {
                    pieces.append("")   // a hole: collapse separators across it
                } else {
                    pieces[pieces.count - 1] += cleaned
                }
                rest = rest[rest.index(after: close)...]
            } else {
                // Not a known token: keep the brace as text.
                pieces[pieces.count - 1] += "{"
                rest = rest[afterOpen...]
            }
        }
        pieces[pieces.count - 1] += Self.sanitize(String(rest))

        var result = pieces[0]
        for (i, right) in pieces.dropFirst().enumerated() {
            let isLast = i == pieces.count - 2
            let leftCore = Self.trimTrailingSeparators(result)
            let leftSep = String(result.dropFirst(leftCore.count))
            let rightCore = Self.trimLeadingSeparators(right)
            let rightSep = String(right.dropLast(rightCore.count))
            if leftCore.isEmpty {
                result = rightCore                       // hole at the start
            } else if rightCore.isEmpty && isLast {
                result = leftCore                        // hole at the end
            } else {
                result = leftCore + (leftSep.isEmpty ? rightSep : leftSep) + rightCore
            }
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix(".") { result = "_" + result.dropFirst() }
        return result.isEmpty ? "export" : result
    }

    // MARK: Helpers

    static func dateString(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        func pad(_ n: Int?, _ width: Int) -> String {
            let s = String(n ?? 0)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return "\(pad(c.year, 4))-\(pad(c.month, 2))-\(pad(c.day, 2))"
    }

    /// `/`, `\`, `:` and control characters → "-".
    public static func sanitize(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> Unicode.Scalar in
            if scalar == "/" || scalar == "\\" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                return "-"
            }
            return scalar
        }))
    }

    static func trimTrailingSeparators(_ s: String) -> String {
        var s = Substring(s)
        while let last = s.last, separators.contains(last) { s = s.dropLast() }
        return String(s)
    }

    static func trimLeadingSeparators(_ s: String) -> String {
        var s = Substring(s)
        while let first = s.first, separators.contains(first) { s = s.dropFirst() }
        return String(s)
    }
}
