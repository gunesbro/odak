import Foundation
import LIFMCP

// MARK: - Shortcut

/// A keyboard shortcut as data, free of any UI framework (OdakUI maps it to SwiftUI's `KeyboardShortcut`).
public struct CommandShortcut: Hashable, Sendable {
    public enum Key: Hashable, Sendable {
        case character(Character)
        case leftArrow, rightArrow, upArrow, downArrow
    }

    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1)
        public static let shift = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
        public static let control = Modifiers(rawValue: 8)
    }

    public let key: Key
    public let modifiers: Modifiers
    /// A single-key shortcut (M, S, ←, →) that acts only while the viewport has keyboard focus, so it never
    /// steals keys from text fields, sheets or the Open panel.
    public let requiresViewportFocus: Bool

    public init(_ key: Key, modifiers: Modifiers = .command, requiresViewportFocus: Bool = false) {
        self.key = key
        self.modifiers = modifiers
        self.requiresViewportFocus = requiresViewportFocus
    }

    /// ⌘ plus `character` and `extra` modifiers: `.command("e", [.shift])` is ⇧⌘E.
    public static func command(_ character: Character, _ extra: Modifiers = []) -> CommandShortcut {
        CommandShortcut(.character(character), modifiers: extra.union(.command))
    }

    /// A plain key that acts only while the viewport has keyboard focus.
    public static func viewport(_ key: Key) -> CommandShortcut {
        CommandShortcut(key, modifiers: [], requiresViewportFocus: true)
    }

    /// The menu-style notation, modifiers in macOS order (⌃⌥⇧⌘): "⇧⌘E", "⌥⌘0", "M", "←".
    public var display: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        switch key {
        case .character(let c): s += String(c).uppercased()
        case .leftArrow: s += "←"
        case .rightArrow: s += "→"
        case .upArrow: s += "↑"
        case .downArrow: s += "↓"
        }
        return s
    }
}

// MARK: - Arguments

/// The value type of a command argument (from the tool's JSON Schema).
public enum ArgType: Hashable, Sendable {
    case integer
    case number
    case boolean
    case string
    /// One of the listed strings (a JSON Schema `enum`).
    case choice([String])
    /// An integer or one of the listed strings (`auto_contrast`'s channel index or "all").
    case integerOrChoice([String])
}

public struct CommandArgument: Hashable, Sendable {
    public let name: String
    public let type: ArgType
    public let required: Bool
    /// English (the MCP schema's description).
    public let description: String
    /// The palette shows and accepts this integer 1-based, as the UI does (Z slice "3 / 5", channel "Ch1");
    /// MCP stays 0-based. The palette converts.
    public let oneBasedInUI: Bool

    public init(name: String, type: ArgType, required: Bool, description: String, oneBasedInUI: Bool = false) {
        self.name = name
        self.type = type
        self.required = required
        self.description = description
        self.oneBasedInUI = oneBasedInUI
    }

    /// The arguments of a tool's input schema, required ones first in the schema's `required` order, the rest
    /// by name. `document` is left out: the palette and the menus act on their own window's document.
    public static func from(schema: JSONValue, oneBased: Set<String> = []) -> [CommandArgument] {
        let properties = schema["properties"]?.objectValue ?? [:]
        let required = (schema["required"]?.arrayValue ?? []).compactMap(\.stringValue)
        let optional = properties.keys.filter { !required.contains($0) }.sorted()
        return (required + optional).compactMap { name -> CommandArgument? in
            guard name != "document", let property = properties[name] else { return nil }
            return CommandArgument(name: name, type: argType(property), required: required.contains(name),
                                   description: property["description"]?.stringValue ?? "",
                                   oneBasedInUI: oneBased.contains(name))
        }
    }

    static func argType(_ property: JSONValue) -> ArgType {
        if let anyOf = property["anyOf"]?.arrayValue {
            let cases = anyOf.flatMap { $0["enum"]?.arrayValue ?? [] }.compactMap(\.stringValue)
            return .integerOrChoice(cases)
        }
        if let cases = property["enum"]?.arrayValue?.compactMap(\.stringValue) { return .choice(cases) }
        switch property["type"]?.stringValue {
        case "integer": return .integer
        case "number": return .number
        case "boolean": return .boolean
        default: return .string
        }
    }
}

// MARK: - Command

/// Where a command shows up. A command reaches agents only with `.mcp`: UI-only commands (Open…, Zoom In,
/// Command Palette…) are never offered to agents, and agent-only queries (`get_state`, `get_histogram`) do not
/// clutter the palette.
public struct CommandExposure: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// Listed in MCP `tools/list` under the command's id, with its tool schema.
    public static let mcp = CommandExposure(rawValue: 1)
    /// Found by the ⌘K palette.
    public static let palette = CommandExposure(rawValue: 2)
    /// Has a menu-bar item whose title and shortcut come from the registry.
    public static let menu = CommandExposure(rawValue: 4)
}

/// The window a command came from (palette, menu). OdakUI's `WindowModel` conforms.
@MainActor
public protocol CommandWindow: AnyObject, Sendable {
    var commandDocument: OpenDocument? { get }
}

/// What a command runs against.
public struct CommandContext: Sendable {
    /// The viewer surface (the same handlers MCP calls use).
    public let host: ViewerMCPHost
    /// The window the command came from; nil for MCP calls.
    public let window: (any CommandWindow)?

    public init(host: ViewerMCPHost, window: (any CommandWindow)? = nil) {
        self.host = host
        self.window = window
    }
}

/// One command of the app: a menu item, a palette entry and/or an MCP tool, under one name.
///
/// `title` and `summary` are English and double as the keys of their translations (OdakUI localises them);
/// the MCP name (`id`) and the tool's description stay English.
public struct Command: Identifiable, Sendable {
    public typealias Handler = @Sendable (CommandContext, ToolArguments) async throws -> ToolResult
    public typealias Availability = @MainActor @Sendable ((any CommandWindow)?) -> Bool
    /// Palette values (1-based where the UI is) for required arguments the user did not type.
    public typealias Defaults = @MainActor @Sendable (OpenDocument) -> [String: JSONValue]
    /// Allowed palette values of integer arguments (in the palette's numbering), checked before running.
    public typealias Ranges = @MainActor @Sendable (OpenDocument) -> [String: ClosedRange<Int>]

    /// The MCP tool name for `.mcp` commands ("set_z"), otherwise a dotted id ("view.zoomIn").
    public let id: String
    public let title: String
    /// An argument for `title` when it is a format ("Solo Ch%lld").
    public let titleArgument: Int?
    /// One line for the palette.
    public let summary: String
    public let keywords: [String]
    public let shortcut: CommandShortcut?
    public let arguments: [CommandArgument]
    public let exposure: CommandExposure
    /// The MCP tool (same name and schema), for `.mcp` commands.
    public let tool: ToolSpec?
    public let isAvailable: Availability
    public let paletteDefaults: Defaults?
    public let paletteRanges: Ranges?
    public let run: Handler

    public init(id: String, title: String, titleArgument: Int? = nil, summary: String, keywords: [String] = [],
                shortcut: CommandShortcut? = nil, arguments: [CommandArgument] = [], exposure: CommandExposure,
                tool: ToolSpec? = nil, isAvailable: @escaping Availability = { _ in true },
                paletteDefaults: Defaults? = nil, paletteRanges: Ranges? = nil, run: @escaping Handler) {
        precondition(!exposure.contains(.mcp) || tool?.name == id, "an MCP command needs its tool, named as its id")
        self.id = id
        self.title = title
        self.titleArgument = titleArgument
        self.summary = summary
        self.keywords = keywords
        self.shortcut = shortcut
        self.arguments = arguments
        self.exposure = exposure
        self.tool = tool
        self.isAvailable = isAvailable
        self.paletteDefaults = paletteDefaults
        self.paletteRanges = paletteRanges
        self.run = run
    }

    /// A command for an MCP tool: id and arguments come from the tool spec (one source of truth).
    public init(tool: ToolSpec, title: String, summary: String, keywords: [String] = [],
                shortcut: CommandShortcut? = nil, exposure: CommandExposure = [.mcp], oneBased: Set<String> = [],
                isAvailable: @escaping Availability = { _ in true }, paletteDefaults: Defaults? = nil,
                paletteRanges: Ranges? = nil,
                handler: @escaping @Sendable (ViewerMCPHost, ToolArguments) async throws -> ToolResult) {
        self.init(id: tool.name, title: title, summary: summary, keywords: keywords, shortcut: shortcut,
                  arguments: CommandArgument.from(schema: tool.inputSchema, oneBased: oneBased),
                  exposure: exposure.union(.mcp), tool: tool, isAvailable: isAvailable,
                  paletteDefaults: paletteDefaults, paletteRanges: paletteRanges,
                  run: { context, args in try await handler(context.host, args) })
    }

    /// The tool's argument names (its schema's properties), for `ToolArguments`' unknown-name check.
    public var argumentNames: Set<String> {
        if let tool { return ToolCatalog.argumentNames(tool) }
        return Set(arguments.map(\.name))
    }

    /// Whether the tool takes a `document` argument (the palette passes its window's document).
    public var takesDocument: Bool { tool?.inputSchema["properties"]?["document"] != nil }

    public func argument(_ name: String) -> CommandArgument? { arguments.first { $0.name == name } }
}

// MARK: - Registry

/// Every command of the app, in registration order. The MCP tool list is derived from it (the commands with
/// `.mcp`), the palette searches it and the menu bar takes titles and shortcuts from it, so the human and
/// agent surfaces never drift apart. Thread-safe.
public final class CommandRegistry: @unchecked Sendable {
    /// The app's registry: the viewer's MCP tools; OdakUI registers its UI commands at launch.
    public static let shared = CommandRegistry(ViewerMCPHost.standardCommands)

    private let lock = NSLock()
    private var commands: [Command] = []
    private var positions: [String: Int] = [:]
    private var cachedIndex: CommandSearchIndex?

    public init(_ commands: [Command] = []) {
        for command in commands { insert(command) }
    }

    /// Adds `command`; a command with the same id is replaced in place (its position is kept).
    public func register(_ command: Command) {
        lock.lock(); defer { lock.unlock() }
        insert(command)
    }

    public func register(_ commands: [Command]) {
        lock.lock(); defer { lock.unlock() }
        for command in commands { insert(command) }
    }

    private func insert(_ command: Command) {
        if let i = positions[command.id] {
            commands[i] = command
        } else {
            positions[command.id] = commands.count
            commands.append(command)
        }
        cachedIndex = nil
    }

    public var all: [Command] {
        lock.lock(); defer { lock.unlock() }
        return commands
    }

    /// The commands agents see, in `tools/list` order.
    public var mcpCommands: [Command] { all.filter { $0.exposure.contains(.mcp) } }

    public func command(_ id: String) -> Command? {
        lock.lock(); defer { lock.unlock() }
        return positions[id].map { commands[$0] }
    }

    /// Fuzzy search over English titles, ids and keywords (see `CommandSearchIndex`).
    public func search(_ query: String, limit: Int = 12) -> [Command] {
        index.search(query, limit: limit).map(\.command)
    }

    /// Parses inline syntax ("set_z 3") against every command.
    public func parse(_ text: String) throws -> CommandInvocation? {
        try CommandInvocation.parse(text, commands: all)
    }

    private var index: CommandSearchIndex {
        lock.lock(); defer { lock.unlock() }
        if let cachedIndex { return cachedIndex }
        let built = CommandSearchIndex(commands)
        cachedIndex = built
        return built
    }
}

// MARK: - Search

/// One search hit: the command, its score, and the positions (in characters) of the title that matched, for
/// bolding.
public struct CommandMatch: Sendable {
    public let command: Command
    public let score: Int
    public let titleHighlights: [Int]
}

/// A prepared, immutable search index: subsequence matching on the title, the id and the keywords, ranked so
/// that a title that starts with the query comes first, then a word of the title that starts with it, a
/// keyword, a substring, and finally a scattered subsequence (fewer gaps first). Case, diacritics and the
/// Turkish dotless ı are ignored. Searching 200 commands takes well under a millisecond.
public struct CommandSearchIndex: Sendable {
    struct Field: Sendable {
        let text: [Unicode.Scalar]
        /// Score weight in percent: the title counts fully, other fields less.
        let weight: Int
        let isTitle: Bool
    }

    struct Entry: Sendable {
        let command: Command
        let order: Int
        let titleLength: Int
        let fields: [Field]
        /// Whether title positions map 1:1 onto the displayed title's characters (highlighting is skipped
        /// otherwise).
        let highlightable: Bool
    }

    let entries: [Entry]

    /// `title` gives the displayed title (localised in the UI); `alternateTitles` other names that count almost
    /// as much as the title (the UI passes the English title, so English names work in every language).
    public init(_ commands: [Command], title: (Command) -> String = { $0.title },
                alternateTitles: (Command) -> [String] = { _ in [] }) {
        entries = commands.enumerated().map { order, command in
            let shown = title(command)
            let folded = Self.fold(shown)
            var fields = [Field(text: folded, weight: 100, isTitle: true),
                          Field(text: Self.fold(command.id.replacingOccurrences(of: "_", with: " ")), weight: 90,
                                isTitle: false),
                          Field(text: Self.fold(command.id), weight: 90, isTitle: false)]
            for name in alternateTitles(command) {
                fields.append(Field(text: Self.fold(name), weight: 95, isTitle: false))
            }
            for word in command.keywords {
                fields.append(Field(text: Self.fold(word), weight: 80, isTitle: false))
            }
            return Entry(command: command, order: order, titleLength: shown.count, fields: fields,
                         highlightable: folded.count == shown.unicodeScalars.count
                            && shown.unicodeScalars.count == shown.count)
        }
    }

    public var count: Int { entries.count }

    public func search(_ query: String, limit: Int = 12) -> [CommandMatch] {
        let q = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        if q.isEmpty {
            return entries.prefix(limit).map { CommandMatch(command: $0.command, score: 0, titleHighlights: []) }
        }
        var scored: [(entry: Entry, score: Int, highlights: [Int])] = []
        scored.reserveCapacity(entries.count)
        for entry in entries {
            var best = Int.min
            var highlights: [Int] = []
            for field in entry.fields {
                guard let (raw, positions) = Self.score(q, in: field.text) else { continue }
                let score = raw * field.weight / 100
                if score > best {
                    best = score
                    highlights = field.isTitle && entry.highlightable ? positions : []
                }
            }
            if best > Int.min { scored.append((entry, best, highlights)) }
        }
        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.entry.titleLength != b.entry.titleLength { return a.entry.titleLength < b.entry.titleLength }
            return a.entry.order < b.entry.order
        }
        return scored.prefix(limit).map { CommandMatch(command: $0.entry.command, score: $0.score,
                                                       titleHighlights: $0.highlights) }
    }

    /// Lower-cased, without diacritics; "ı" folds to "i" (Turkish).
    static func fold(_ s: String) -> [Unicode.Scalar] {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return folded.unicodeScalars.map { $0 == "ı" ? "i" : $0 }
    }

    /// `fold` as a string, without a trailing "…" or "...", for whole-title comparison.
    static func foldedPhrase(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("…") { t.removeLast() } else if t.hasSuffix("...") { t.removeLast(3) }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: fold(t))
        return String(out)
    }

    static func isSeparator(_ u: Unicode.Scalar) -> Bool {
        switch u {
        case " ", "_", "-", ".", "/", "(", ")", "“", "”", "\"", ",", ":": return true
        default: return false
        }
    }

    /// The score of `q` in `t` (nil: no match) and the matched positions.
    static func score(_ q: [Unicode.Scalar], in t: [Unicode.Scalar]) -> (Int, [Int])? {
        let n = q.count, m = t.count
        guard n > 0, n <= m else { return nil }
        // Contiguous occurrences: prefix, word start, anywhere.
        var bestStart: Int?
        var bestIsWord = false
        var i = 0
        while i + n <= m {
            var j = 0
            while j < n, t[i + j] == q[j] { j += 1 }
            if j == n {
                if i == 0 {
                    let score = n == m ? 1000 : 900 - min(m - n, 100)
                    return (score, Array(0..<n))
                }
                let word = isSeparator(t[i - 1])
                if bestStart == nil || (word && !bestIsWord) {
                    bestStart = i
                    bestIsWord = word
                }
                if word { break }
            }
            i += 1
        }
        if let start = bestStart {
            let score = (bestIsWord ? 700 : 500) - min(start, 100)
            return (score, Array(start..<(start + n)))
        }
        // Subsequence, preferring characters at word starts.
        var positions: [Int] = []
        positions.reserveCapacity(n)
        var k = 0
        var wordStarts = 0
        for p in 0..<m where k < n {
            if t[p] == q[k] {
                positions.append(p)
                if p == 0 || isSeparator(t[p - 1]) { wordStarts += 1 }
                k += 1
            }
        }
        guard k == n else { return nil }
        let span = positions[n - 1] - positions[0] + 1
        let gaps = span - n
        return (300 + wordStarts * 10 - min(gaps * 4, 200) - min(positions[0], 50), positions)
    }
}

// MARK: - Inline syntax

/// A command with argument values typed in the palette ("set_z 3", "Go to Slice 3", "set_channel 2 gamma=0.8").
/// Values are in the palette's numbering (1-based where `oneBasedInUI`); `toolArguments` converts.
public struct CommandInvocation: Equatable, Sendable {
    public let commandID: String
    public var arguments: [String: JSONValue]

    public init(commandID: String, arguments: [String: JSONValue] = [:]) {
        self.commandID = commandID
        self.arguments = arguments
    }

    /// The command named at the start of `text` (by id, case-insensitively, or by its whole title), with the
    /// values after it: `name=value` pairs, and bare values for the required arguments in order. Nil when
    /// `text` names no command.
    public static func parse(_ text: String, commands: [Command],
                             title: (Command) -> String = { $0.title }) throws -> CommandInvocation? {
        let tokens = tokenize(text)
        guard let head = tokens.first else { return nil }
        var command: Command?
        var consumed = 1
        let foldedHead = CommandSearchIndex.foldedPhrase(head)
        command = commands.first { CommandSearchIndex.foldedPhrase($0.id) == foldedHead }
        if command == nil {
            // The longest run of leading words that is a whole title ("go to slice 3").
            for length in stride(from: tokens.count, through: 1, by: -1) {
                let phrase = CommandSearchIndex.foldedPhrase(tokens.prefix(length).joined(separator: " "))
                if let match = commands.first(where: {
                    CommandSearchIndex.foldedPhrase(title($0)) == phrase
                        || CommandSearchIndex.foldedPhrase($0.title) == phrase
                }) {
                    command = match
                    consumed = length
                    break
                }
            }
        }
        guard let command else { return nil }
        var values: [String: JSONValue] = [:]
        var positional = command.arguments.filter(\.required).makeIterator()
        for token in tokens.dropFirst(consumed) {
            let argument: CommandArgument
            let raw: String
            if let eq = token.firstIndex(of: "="), eq != token.startIndex {
                let name = String(token[..<eq])
                guard let named = command.argument(name) else {
                    throw CommandParseError.unknownArgument(command: command.id, name: name)
                }
                argument = named
                raw = String(token[token.index(after: eq)...])
            } else {
                var next = positional.next()
                while let candidate = next, values[candidate.name] != nil { next = positional.next() }
                guard let candidate = next else { throw CommandParseError.tooManyValues(command: command.id, value: token) }
                argument = candidate
                raw = token
            }
            values[argument.name] = try value(raw, for: argument)
        }
        return CommandInvocation(commandID: command.id, arguments: values)
    }

    /// `raw` as a JSON value of the argument's type.
    public static func value(_ raw: String, for argument: CommandArgument) throws -> JSONValue {
        let s = raw.trimmingCharacters(in: .whitespaces)
        let bad = CommandParseError.badValue(argument: argument.name, value: raw)
        func choice(_ cases: [String]) -> String? {
            let folded = CommandSearchIndex.foldedPhrase(s)
            if let exact = cases.first(where: { CommandSearchIndex.foldedPhrase($0) == folded }) { return exact }
            let prefixed = cases.filter { CommandSearchIndex.foldedPhrase($0).hasPrefix(folded) }
            return prefixed.count == 1 && !folded.isEmpty ? prefixed[0] : nil
        }
        switch argument.type {
        case .integer:
            guard let i = Int(s) else { throw bad }
            return .int(i)
        case .number:
            guard let d = Double(s.replacingOccurrences(of: ",", with: ".")), d.isFinite else { throw bad }
            return .double(d)
        case .boolean:
            switch CommandSearchIndex.foldedPhrase(s) {
            case "true", "yes", "on", "1", "evet", "acik": return .bool(true)
            case "false", "no", "off", "0", "hayir", "kapali": return .bool(false)
            default: throw bad
            }
        case .string:
            guard !s.isEmpty else { throw bad }
            return .string(s)
        case .choice(let cases):
            guard let c = choice(cases) else { throw bad }
            return .string(c)
        case .integerOrChoice(let cases):
            if let i = Int(s) { return .int(i) }
            guard let c = choice(cases) else { throw bad }
            return .string(c)
        }
    }

    /// Words separated by spaces; "double quotes" keep spaces inside one value.
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quoted = false
        var started = false
        for c in text {
            if c == "\"" || c == "“" || c == "”" {
                quoted.toggle()
                started = true
            } else if c.isWhitespace, !quoted {
                if started { tokens.append(current) }
                current = ""
                started = false
            } else {
                current.append(c)
                started = true
            }
        }
        if started { tokens.append(current) }
        return tokens
    }

    /// The `arguments` object for the tool: 1-based palette values converted to 0-based, plus `document`
    /// when the tool takes one.
    public func toolArguments(for command: Command, document: DocumentID?) -> JSONValue {
        var out: [String: JSONValue] = [:]
        for (name, value) in arguments {
            if let argument = command.argument(name), argument.oneBasedInUI, let i = value.intValue,
               case .int = value {
                out[name] = .int(i - 1)
            } else {
                out[name] = value
            }
        }
        if let document, command.takesDocument { out["document"] = .int(document.raw) }
        return .object(out)
    }

    /// Required arguments without a value.
    public func missingArguments(of command: Command) -> [CommandArgument] {
        command.arguments.filter { $0.required && arguments[$0.name] == nil }
    }
}

public enum CommandParseError: Error, Equatable, Sendable {
    case unknownArgument(command: String, name: String)
    case badValue(argument: String, value: String)
    case tooManyValues(command: String, value: String)
}
