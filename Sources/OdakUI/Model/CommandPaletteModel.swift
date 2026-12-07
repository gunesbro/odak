import Foundation
import LIFKit
import LIFMCP
import OdakCore

/// The ⌘K palette's logic (the sheet is `CommandPalette`): fuzzy search over the registry's palette commands
/// that apply to the window, plus the document's series and the recent files; inline values ("set_z 3",
/// "Go to Slice 3"); prompts for required values; ↑↓, ⏎, ⇥ and Esc.
///
/// Numbers are the UI's: Z slices and channels are 1-based as in the Z bar and the channel cards ("Ch1"); the
/// tool call is 0-based (`CommandInvocation.toolArguments`). Values are checked against the document before the
/// palette closes, so mistakes are answered in the user's language. Searching runs on the main actor and takes
/// well under a millisecond; the command itself runs after the sheet has closed, through the same handlers as
/// MCP (`ViewerMCPHost.call`), which do their work off the main actor.
@MainActor
public final class CommandPaletteModel: ObservableObject {
    public struct Row: Identifiable, Equatable {
        public let id: String
        public let title: String
        public let summary: String
        public let shortcut: String?
        /// Title characters that matched the query (bold).
        public let highlights: [Int]
        public let symbol: String
        /// The values typed after the command's name, when the query named it.
        let invocation: CommandInvocation?
        /// In a prompt for a choice: the value this row stands for.
        let choice: String?
    }

    /// Asking for a required value.
    public struct Prompt: Equatable {
        public let title: String
        public let argument: String
        public let hint: String
    }

    @Published public var query = "" {
        didSet { if query != oldValue { refresh() } }
    }
    @Published public private(set) var rows: [Row] = []
    @Published public private(set) var selection = 0
    @Published public private(set) var prompt: Prompt?
    /// A mistake in what was typed, in the UI language.
    @Published public private(set) var message: String?

    public let window: WindowModel
    public let l10n: L10n
    private let commands: [String: Command]
    private let available: [Command]
    private let index: CommandSearchIndex
    private let titles: [String: String]
    private let summaries: [String: String]
    private var pending: (command: Command, invocation: CommandInvocation)?
    private var queryBeforePrompt = ""

    static let resultLimit = 50
    private static let english = L10n(code: "en")

    public init(window: WindowModel, l10n: L10n, registry: CommandRegistry = AppCommands.registry,
                recents: [RecentFile]? = nil) {
        self.window = window
        self.l10n = l10n
        let target = UICommandTarget(window: window, l10n: l10n)
        var list = registry.all.filter { $0.exposure.contains(.palette) && $0.isAvailable(target) }
        var titles: [String: String] = [:]
        var summaries: [String: String] = [:]
        for command in list {
            titles[command.id] = AppCommands.title(command, l10n)
            summaries[command.id] = AppCommands.summary(command, l10n)
        }
        // Several series selected: Export… is "Export N Series…" (owner decision 4).
        if window.isMultiSelect, titles[CommandID.export] != nil {
            titles[CommandID.export] = l10n.format("Export %lld Series…", window.selection.count)
        }
        // The document's series and the recent files, as commands of this palette only.
        if let doc = window.document, !window.isMultiSelect {
            for (i, series) in doc.file.series.enumerated()
            where i != doc.selectedSeries && doc.file.unreadable[series.id] == nil {
                let id = "series.show.\(i)"
                list.append(Self.dynamic(id, keywords: [series.name, "series", "seri"]) { target in
                    target.window?.setSelection([i])
                })
                titles[id] = l10n.format("Show Series “%@”", series.name)
                summaries[id] = ViewerFormat.dims(series, l10n: l10n)
            }
        }
        let openURL = window.document?.file.url.standardizedFileURL
        for recent in (recents ?? window.recents.items) where recent.url.standardizedFileURL != openURL {
            let id = "recent.\(recent.path)"
            let url = recent.url
            list.append(Self.dynamic(id, keywords: [recent.name, "recent", "open", "son"]) { _ in
                OpenCoordinator.shared.open([url])
            })
            titles[id] = l10n.format("Open “%@”", recent.name)
            summaries[id] = (recent.path as NSString).abbreviatingWithTildeInPath
        }
        available = list
        commands = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.titles = titles
        self.summaries = summaries
        index = CommandSearchIndex(list, title: { titles[$0.id] ?? $0.title }, alternateTitles: { command in
            // English names work in every language; so do MCP names (through the id).
            command.titleArgument == nil && titles[command.id] != command.title
                ? [Self.english[command.title]] : []
        })
        refresh()
    }

    private static func dynamic(_ id: String, keywords: [String],
                                action: @escaping @MainActor @Sendable (UICommandTarget) -> Void) -> Command {
        Command(id: id, title: id, summary: "", keywords: keywords, exposure: [.palette]) { context, _ in
            let target = context.window
            await MainActor.run {
                if let target = target as? UICommandTarget { action(target) }
            }
            return ToolResult(content: [])
        }
    }

    // MARK: Results

    func refresh() {
        message = nil
        if let pending {
            rows = choiceRows(pending.command)
            selection = 0
            return
        }
        var result: [Row] = []
        do {
            if let invocation = try CommandInvocation.parse(query, commands: available,
                                                           title: { self.titles[$0.id] ?? $0.title }),
               let command = commands[invocation.commandID] {
                result.append(row(command, highlights: [], invocation: invocation))
            }
        } catch let error as CommandParseError {
            message = describe(error)
        } catch {}
        for match in index.search(query, limit: Self.resultLimit) where match.command.id != result.first?.id {
            result.append(row(match.command, highlights: match.titleHighlights, invocation: nil))
        }
        rows = result
        selection = 0
    }

    private func row(_ command: Command, highlights: [Int], invocation: CommandInvocation?) -> Row {
        Row(id: command.id, title: titles[command.id] ?? command.title, summary: summaries[command.id] ?? "",
            shortcut: command.shortcut?.display, highlights: highlights, symbol: Self.symbol(command.id),
            invocation: invocation, choice: nil)
    }

    /// The values to pick from while a choice is asked for, filtered by what is typed.
    private func choiceRows(_ command: Command) -> [Row] {
        guard let prompt, let argument = command.argument(prompt.argument) else { return [] }
        let values: [(value: String, title: String)]
        switch argument.type {
        case .choice(let cases), .integerOrChoice(let cases): values = cases.map { ($0, Self.choiceTitle($0, l10n)) }
        case .boolean: values = [("true", l10n["On"]), ("false", l10n["Off"])]
        default: return []
        }
        let typed = query.trimmingCharacters(in: .whitespaces).lowercased()
        return values
            .filter { typed.isEmpty || $0.value.lowercased().hasPrefix(typed) || $0.title.lowercased().hasPrefix(typed) }
            .map { Row(id: "choice.\($0.value)", title: $0.title, summary: $0.value, shortcut: nil, highlights: [],
                       symbol: Self.symbol(command.id), invocation: nil, choice: $0.value) }
    }

    // MARK: Keys

    public func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        selection = min(max(selection + delta, 0), rows.count - 1)
    }

    public func select(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        selection = index
    }

    /// ⏎: runs the selected command, or asks for a missing value. True when the palette should close (the
    /// command then runs from `WindowModel.runPendingPaletteCommand`).
    public func submit() -> Bool {
        if let pending { return submitValue(pending) }
        guard rows.indices.contains(selection), let command = commands[rows[selection].id] else { return false }
        return proceed(command, rows[selection].invocation ?? CommandInvocation(commandID: command.id))
    }

    /// ⇥: completes the selected command's name (ready for values), or the selected choice.
    public func complete() {
        guard rows.indices.contains(selection) else { return }
        let row = rows[selection]
        if pending != nil {
            if let choice = row.choice { query = choice }
            return
        }
        guard let command = commands[row.id] else { return }
        var name = row.title
        if name.hasSuffix("…") { name.removeLast() }
        query = command.arguments.isEmpty ? name : name + " "
    }

    /// Esc: leaves a prompt, otherwise closes (true).
    public func cancel() -> Bool {
        guard pending != nil else { return true }
        pending = nil
        prompt = nil
        query = queryBeforePrompt
        refresh()
        return false
    }

    // MARK: Running

    private func proceed(_ command: Command, _ typed: CommandInvocation) -> Bool {
        var invocation = typed
        if invocation.arguments.isEmpty, let doc = window.document, let defaults = command.paletteDefaults {
            invocation.arguments = defaults(doc)
        }
        if let missing = invocation.missingArguments(of: command).first {
            ask(missing, for: command, invocation)
            return false
        }
        if let problem = check(command, invocation) {
            message = problem
            return false
        }
        let window = self.window, l10n = self.l10n
        window.pendingPaletteRun = { await Self.execute(command, invocation, window: window, l10n: l10n) }
        return true
    }

    private func ask(_ argument: CommandArgument, for command: Command, _ invocation: CommandInvocation) {
        if pending == nil { queryBeforePrompt = query }
        pending = (command, invocation)
        let label = Self.argumentLabel(argument.name, l10n)
        var hint = label
        if let doc = window.document, let range = command.paletteRanges?(doc)[argument.name] {
            hint = l10n.format("%@ (%lld–%lld)", label, range.lowerBound, range.upperBound)
        }
        prompt = Prompt(title: titles[command.id] ?? command.title, argument: argument.name, hint: hint)
        if query.isEmpty { refresh() } else { query = "" }
    }

    private func submitValue(_ state: (command: Command, invocation: CommandInvocation)) -> Bool {
        guard let name = prompt?.argument, let argument = state.command.argument(name) else { return false }
        let raw: String
        if !rows.isEmpty {
            guard rows.indices.contains(selection), let choice = rows[selection].choice else { return false }
            raw = choice
        } else {
            raw = query
        }
        let value: JSONValue
        do {
            value = try CommandInvocation.value(raw, for: argument)
        } catch let error as CommandParseError {
            message = describe(error)
            return false
        } catch {
            return false
        }
        var invocation = state.invocation
        invocation.arguments[name] = value
        pending = nil
        prompt = nil
        return proceed(state.command, invocation)
    }

    /// Values outside what the document has (slice 9 of 5), in the UI language.
    private func check(_ command: Command, _ invocation: CommandInvocation) -> String? {
        guard let doc = window.document, let ranges = command.paletteRanges?(doc) else { return nil }
        for (name, range) in ranges.sorted(by: { $0.key < $1.key }) {
            guard case .int(let value)? = invocation.arguments[name], !range.contains(value) else { continue }
            return l10n.format("%@ must be from %lld to %lld.", Self.argumentLabel(name, l10n),
                               range.lowerBound, range.upperBound)
        }
        return nil
    }

    /// Runs `command`: tools through the MCP handler (one code path for people and agents), UI commands
    /// directly. A failure appears as a toast over the canvas.
    static func execute(_ command: Command, _ invocation: CommandInvocation, window: WindowModel,
                        l10n: L10n) async {
        let host = ViewerMCPHost(viewer: window.viewer, bridge: window.bridge, exportSettings: window.exporter.store)
        var failure: String?
        do {
            if command.tool != nil {
                let arguments = invocation.toolArguments(for: command, document: window.document?.id)
                let result = try await host.call(tool: command.id, arguments: arguments)
                if result.isError {
                    failure = result.content.compactMap { content -> String? in
                        if case .text(let text) = content { return text }
                        return nil
                    }.joined(separator: " ")
                }
            } else {
                let arguments = try ToolArguments(tool: command.id, arguments: .object(invocation.arguments),
                                                  allowed: command.argumentNames)
                _ = try await command.run(CommandContext(host: host, window: UICommandTarget(window: window, l10n: l10n)),
                                          arguments)
            }
        } catch let error as MCPError {
            failure = error.message
        } catch {
            failure = String(describing: error)
        }
        if let failure { window.toasts.show(failure) }
    }

    // MARK: Wording

    private func describe(_ error: CommandParseError) -> String {
        switch error {
        case .badValue(let argument, let value):
            return l10n.format("“%@” is not a valid value for %@.", value, Self.argumentLabel(argument, l10n))
        case .unknownArgument(let command, let name):
            return l10n.format("%@ has no value named “%@”.", titles[command] ?? command, name)
        case .tooManyValues(_, let value):
            return l10n.format("Too many values: “%@”.", value)
        }
    }

    static func argumentLabel(_ name: String, _ l10n: L10n) -> String {
        switch name {
        case "z": return l10n["Slice"]
        case "channel": return l10n["Channel"]
        case "mode": return l10n["View"]
        case "clipping": return l10n["Show Clipping"]
        case "palette": return l10n["Palette"]
        case "gamma": return l10n["Gamma"]
        case "min": return l10n["Min"]
        case "max": return l10n["Max"]
        case "color": return l10n["Colour"]
        case "visible": return l10n["Visible"]
        case "low_pct": return l10n["Low percentile"]
        case "grayscale": return l10n["Grayscale"]
        case "merge": return l10n["Merge"]
        case "high_pct": return l10n["High percentile"]
        default: return name
        }
    }

    static func choiceTitle(_ value: String, _ l10n: L10n) -> String {
        switch value {
        case "none": return l10n["Slice"]
        case "max": return l10n["Max projection"]
        case "composite": return l10n["Composite"]
        case "split": return l10n["Split"]
        case "rgb": return l10n["RGB Palette"]
        case "publication_safe": return l10n["Publication-Safe Palette"]
        case "grey": return l10n["Greyscale Palette"]
        case "all": return l10n["All channels"]
        default: return value
        }
    }

    /// The SF Symbol of a row.
    static func symbol(_ id: String) -> String {
        if id.hasPrefix("series.show.") { return "photo.stack" }
        if id.hasPrefix("recent.") { return "clock" }
        if id.hasPrefix("view.channel.") { return "eye" }
        if id.hasPrefix("view.solo.") { return "circle.righthalf.filled" }
        if id.hasPrefix("view.palette.") { return "paintpalette" }
        switch id {
        case "set_projection": return "square.stack.3d.up"
        case "set_overlay": return "square.split.diagonal"
        case "set_view_mode": return "square.grid.2x2"
        case CommandID.splitGrayscale: return "circle.lefthalf.filled"
        case CommandID.splitMerge: return "camera.filters"
        case CommandID.splitLabels: return "tag"
        case "auto_contrast": return "circle.lefthalf.filled"
        case "set_z": return "square.3.layers.3d"
        case "set_channel": return "slider.horizontal.3"
        case "solo_channel": return "circle.righthalf.filled"
        case "apply_palette": return "paintpalette"
        case "undo": return "arrow.uturn.backward"
        case "redo": return "arrow.uturn.forward"
        case CommandID.open: return "folder"
        case CommandID.export, CommandID.exportMaxProjection, CommandID.exportAgain: return "square.and.arrow.down"
        case CommandID.showInFinder: return "folder.badge.gearshape"
        case CommandID.previousSlice: return "chevron.left"
        case CommandID.nextSlice: return "chevron.right"
        case CommandID.exitSolo: return "xmark.circle"
        case CommandID.showScaleBar: return "ruler"
        case CommandID.zoomIn: return "plus.magnifyingglass"
        case CommandID.zoomOut: return "minus.magnifyingglass"
        case CommandID.zoomToFit: return "arrow.up.left.and.arrow.down.right"
        case CommandID.actualSize: return "1.magnifyingglass"
        case CommandID.showMetadata: return "info.circle"
        case CommandID.toggleInspector: return "sidebar.right"
        case CommandID.toggleSidebar: return "sidebar.left"
        case CommandID.back: return "chevron.backward"
        case CommandID.forward: return "chevron.forward"
        default: return "command"
        }
    }
}
