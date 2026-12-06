import Foundation

/// A run of series that belong to one experiment, e.g. "rfp gfp lc3", "rfp gfp lc3 1", "rfp gfp lc3 2".
public struct SeriesGroup: Equatable, Sendable, Identifiable {
    /// Display name: the experiment prefix of the group's first series (whitespace collapsed).
    public let name: String
    /// Series indices in file order.
    public let members: [Int]

    public var id: String { name }

    public init(name: String, members: [Int]) {
        self.name = name
        self.members = members
    }
}

/// Groups series by experiment prefix: the series name minus a trailing number. Pure and cheap (string work
/// only), so the sidebar can call it on every filter change.
public enum SeriesGrouping {
    /// The experiment prefix of a series name: whitespace is trimmed and collapsed, then a trailing number is
    /// removed when it is a separate token ("lc3 2" → "lc3", "Position_07" → "Position") or a zero-padded
    /// counter of three or more digits glued to the name ("Series003" → "Series"). Digits that are part of a
    /// word stay ("rfp gfp lc3" keeps "lc3", "a549" stays). A name that is only a number is its own prefix.
    public static func prefix(of name: String) -> String {
        let collapsed = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let last = collapsed.last, last.isASCII, last.isNumber else { return collapsed }
        let digits = collapsed.reversed().prefix { $0.isASCII && $0.isNumber }.count
        let stem = collapsed.dropLast(digits)
        guard !stem.isEmpty else { return collapsed }
        let separators: Set<Character> = [" ", "_", "-", "."]
        if let sep = stem.last, separators.contains(sep) {
            var result = String(stem)
            while let c = result.last, separators.contains(c) { result.removeLast() }
            return result.isEmpty ? collapsed : result
        }
        // A glued run counts only as a zero-padded counter ("Series003"), not as part of a name ("a549").
        if digits >= 3, collapsed.suffix(digits).first == "0" { return String(stem) }
        return collapsed
    }

    /// Groups `names` (indexed by series index) by `prefix(of:)`, compared case-insensitively. Groups are
    /// ordered by their first member; members keep file order.
    public static func groups(for names: [String]) -> [SeriesGroup] {
        groups(for: names.enumerated().map { ($0.offset, $0.element) })
    }

    /// As `groups(for:)` for a subset of series, given as (index, name) pairs (e.g. after filtering).
    public static func groups(for series: [(index: Int, name: String)]) -> [SeriesGroup] {
        var order: [String] = []
        var names: [String: String] = [:]
        var members: [String: [Int]] = [:]
        for (index, name) in series {
            let prefix = prefix(of: name)
            let key = prefix.lowercased()
            if members[key] == nil {
                order.append(key)
                names[key] = prefix
            }
            members[key, default: []].append(index)
        }
        return order.map { SeriesGroup(name: names[$0] ?? $0, members: members[$0] ?? []) }
    }
}
