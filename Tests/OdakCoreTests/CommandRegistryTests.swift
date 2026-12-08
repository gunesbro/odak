import XCTest
import LIFKit
import LIFMCP
import LIFRender
@testable import OdakCore

/// Task 15: the command registry shared by the menus, the ⌘K palette and MCP.
final class CommandRegistryTests: XCTestCase {
    private static let toolNames = [
        "list_documents", "open_file", "list_series", "select_series", "get_state", "set_channel", "auto_contrast",
        "set_z", "set_projection", "get_histogram", "get_snapshot", "export_image", "get_metadata",
        "solo_channel", "set_overlay", "apply_palette", "undo", "redo", "set_view_mode", "export_batch", "get_job",
        "cancel_job", "analyze_puncta", "get_analysis", "list_presets", "analyze_batch",
    ]

    private static func noop(_ id: String, title: String, keywords: [String] = [],
                             exposure: CommandExposure = [.palette]) -> Command {
        Command(id: id, title: title, summary: "Test command.", keywords: keywords, exposure: exposure) { _, _ in
            ToolResult(content: [.text(id)])
        }
    }

    // MARK: - Registry

    func testRegistryContainsAllMCPTools() throws {
        let registry = CommandRegistry.shared
        XCTAssertEqual(registry.mcpCommands.map(\.id), Self.toolNames)
        for spec in ToolCatalog.all {
            let command = try XCTUnwrap(registry.command(spec.name), spec.name)
            XCTAssertEqual(command.tool, spec, "\(spec.name): same name, description and schema as the tool")
            XCTAssertTrue(command.exposure.contains(.mcp), spec.name)
            // Arguments come from the schema (document is the window's own in the palette).
            let properties = Set(spec.inputSchema["properties"]?.objectValue?.keys.map { $0 } ?? [])
            XCTAssertEqual(Set(command.arguments.map(\.name)), properties.subtracting(["document"]), spec.name)
            XCTAssertEqual(command.argumentNames, properties, spec.name)
            let required = (spec.inputSchema["required"]?.arrayValue ?? []).compactMap(\.stringValue)
            XCTAssertEqual(command.arguments.filter(\.required).map(\.name), required, spec.name)
            XCTAssertFalse(command.title.isEmpty, spec.name)
            XCTAssertTrue(command.summary.contains("(\(spec.name))"), "\(spec.name): the summary names the tool")
        }
        // Types and numbering of a few arguments.
        let setZ = try XCTUnwrap(registry.command("set_z")?.argument("z"))
        XCTAssertEqual(setZ.type, .integer)
        XCTAssertTrue(setZ.required)
        XCTAssertTrue(setZ.oneBasedInUI)
        XCTAssertEqual(registry.command("set_projection")?.argument("mode")?.type, .choice(["none", "max"]))
        XCTAssertEqual(registry.command("auto_contrast")?.argument("channel")?.type, .integerOrChoice(["all"]))
        XCTAssertEqual(registry.command("set_overlay")?.argument("clipping")?.type, .boolean)
        XCTAssertEqual(registry.command("set_channel")?.argument("gamma")?.type, .number)
        // Queries are for agents; actions are in the palette too.
        XCTAssertFalse(registry.command("get_state")!.exposure.contains(.palette))
        XCTAssertTrue(registry.command("set_z")!.exposure.contains(.palette))
        XCTAssertEqual(registry.command("set_projection")?.shortcut?.display, "M")
        XCTAssertEqual(registry.command("set_projection")?.shortcut?.requiresViewportFocus, true)
        XCTAssertEqual(registry.command("undo")?.shortcut?.display, "⌘Z")
        XCTAssertEqual(registry.command("redo")?.shortcut?.display, "⇧⌘Z")
    }

    func testRegisterReplacesTheSameIDInPlace() {
        let registry = CommandRegistry([Self.noop("a", title: "Alpha"), Self.noop("b", title: "Beta")])
        registry.register(Self.noop("a", title: "Alpha 2"))
        registry.register(Self.noop("c", title: "Gamma"))
        XCTAssertEqual(registry.all.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(registry.command("a")?.title, "Alpha 2")
        XCTAssertEqual(registry.search("alpha").first?.id, "a", "the search index is rebuilt after a change")
        XCTAssertTrue(registry.mcpCommands.isEmpty)
    }

    func testShortcutDisplay() {
        XCTAssertEqual(CommandShortcut.command("e", [.shift]).display, "⇧⌘E")
        XCTAssertEqual(CommandShortcut.command("e", [.shift, .option]).display, "⌥⇧⌘E")
        XCTAssertEqual(CommandShortcut.command("0", [.option]).display, "⌥⌘0")
        XCTAssertEqual(CommandShortcut.command("[").display, "⌘[")
        XCTAssertEqual(CommandShortcut(.character("i"), modifiers: [.control, .command]).display, "⌃⌘I")
        XCTAssertEqual(CommandShortcut.viewport(.leftArrow).display, "←")
        XCTAssertEqual(CommandShortcut.viewport(.character("s")).display, "S")
        XCTAssertTrue(CommandShortcut.viewport(.character("s")).modifiers.isEmpty)
    }

    // MARK: - Search

    func testFuzzySearchRanksPrefixFirst() {
        XCTAssertEqual(CommandRegistry.shared.search("max").first?.id, "set_projection")
        // Against more commands whose titles or keywords contain "max".
        let registry = CommandRegistry(ViewerMCPHost.standardCommands + [
            Self.noop("file.exportMax", title: "Export Max Projection…"),
            Self.noop("x.keyword", title: "Window Levels", keywords: ["max"]),
            Self.noop("x.inside", title: "Climax"),
        ])
        let ids = registry.search("max").map(\.id)
        XCTAssertEqual(ids.first, "set_projection", "\(ids)")
        XCTAssertLessThan(ids.firstIndex(of: "file.exportMax")!, ids.firstIndex(of: "x.inside")!,
                          "a word start before a substring")
        XCTAssertEqual(registry.search("MAX").first?.id, "set_projection", "case-insensitive")
        // Subsequence: scattered letters still find the command.
        XCTAssertEqual(registry.search("mxprj").first?.id, "set_projection")
        XCTAssertEqual(registry.search("clip").first?.id, "set_overlay")
        XCTAssertEqual(registry.search("auto con").first?.id, "auto_contrast")
        XCTAssertEqual(registry.search("set_z").first?.id, "set_z", "MCP names find their command")
        XCTAssertEqual(registry.search("solo").first?.id, "solo_channel")
        XCTAssertTrue(registry.search("qqqq").isEmpty)
        XCTAssertEqual(registry.search("max", limit: 2).count, 2)
        XCTAssertEqual(registry.search("").count, 12, "an empty query lists the first commands")
    }

    func testSearchIgnoresDiacriticsAndUsesTheShownTitle() {
        let commands = [Self.noop("view.clipping", title: "Show Clipping"),
                        Self.noop("view.zoomIn", title: "Zoom In")]
        let turkish = ["view.clipping": "Kırpmayı Göster", "view.zoomIn": "Yakınlaştır"]
        let index = CommandSearchIndex(commands, title: { turkish[$0.id]! }, alternateTitles: { [$0.title] })
        XCTAssertEqual(index.search("kirp").first?.command.id, "view.clipping", "ı matches i")
        XCTAssertEqual(index.search("goster").first?.command.id, "view.clipping", "ö matches o")
        XCTAssertEqual(index.search("zoom").first?.command.id, "view.zoomIn", "the English name still works")
        let hit = index.search("yak").first
        XCTAssertEqual(hit?.command.id, "view.zoomIn")
        XCTAssertEqual(hit?.titleHighlights, [0, 1, 2], "the matched title characters, for bolding")
    }

    /// Results in < 16 ms for 200 commands (one frame), per query, including the first search.
    func testSearchPerformanceWith200Commands() {
        let words = ["Show", "Hide", "Export", "Channel", "Slice", "Projection", "Zoom", "Palette", "Series",
                     "Clipping", "Contrast", "Metadata", "Inspector", "Recent", "Solo", "Gamma"]
        var commands = ViewerMCPHost.standardCommands
        var i = 0
        while commands.count < 200 {
            let title = "\(words[i % words.count]) \(words[(i * 7 + 3) % words.count]) \(i)"
            commands.append(Self.noop("perf.\(i)", title: title, keywords: [words[(i * 5) % words.count], "kw\(i)"]))
            i += 1
        }
        let registry = CommandRegistry(commands)
        XCTAssertEqual(registry.all.count, 200)
        let queries = ["m", "max", "exp ch", "zoom in", "spj", "series 12", "qqqq", "slice", "auto contrast",
                       "pal", "s", "metadata 9"]
        let clock = ContinuousClock()
        // Best of 5 per measurement: a shared CI runner can deschedule the test for tens of milliseconds,
        // which says nothing about the search itself.
        func best(_ body: () -> Void) -> Duration { (0..<5).map { _ in clock.measure(body) }.min()! }
        var worst = Duration.zero
        for query in queries {
            worst = max(worst, best { _ = registry.search(query) })
        }
        // A fresh index per query, too (the palette builds one with localised titles when it opens).
        let build = best {
            let index = CommandSearchIndex(commands)
            _ = index.search("max")
        }
        print("Command search, 200 commands: worst query \(worst), build + search \(build)")
        XCTAssertLessThan(worst, .milliseconds(16))
        XCTAssertLessThan(build, .milliseconds(16))
    }

    // MARK: - Inline syntax

    func testInlineArgumentParsing() throws {
        let registry = CommandRegistry.shared
        let setZ = try XCTUnwrap(registry.parse("set_z 3"))
        XCTAssertEqual(setZ.commandID, "set_z")
        XCTAssertEqual(setZ.arguments, ["z": 3])
        // The palette is 1-based like the Z bar; the tool gets the 0-based index.
        let command = try XCTUnwrap(registry.command("set_z"))
        XCTAssertEqual(setZ.toolArguments(for: command, document: DocumentID(raw: 4)), ["z": 2, "document": 4])
        XCTAssertEqual(setZ.toolArguments(for: command, document: nil), ["z": 2])
        XCTAssertTrue(setZ.missingArguments(of: command).isEmpty)

        // By title, case-insensitively, with or without the ellipsis.
        XCTAssertEqual(try registry.parse("Go to slice 4"), CommandInvocation(commandID: "set_z", arguments: ["z": 4]))
        XCTAssertEqual(try registry.parse("SET_Z"), CommandInvocation(commandID: "set_z"))
        XCTAssertEqual(try registry.parse("set_z")?.missingArguments(of: command).map(\.name), ["z"])

        XCTAssertEqual(try registry.parse("set_projection max")?.arguments, ["mode": "max"])
        XCTAssertEqual(try registry.parse("apply_palette pub")?.arguments, ["palette": "publication_safe"],
                       "a unique prefix of a choice")
        XCTAssertEqual(try registry.parse("set_overlay off")?.arguments, ["clipping": false])
        XCTAssertEqual(try registry.parse("auto_contrast channel=2 high_pct=99,5")?.arguments,
                       ["channel": 2, "high_pct": 99.5])
        XCTAssertEqual(try registry.parse("auto_contrast channel=all")?.arguments, ["channel": "all"])
        let setChannel = try XCTUnwrap(registry.parse("set_channel 2 gamma=0.8 visible=no color=\"#ff00ff\""))
        XCTAssertEqual(setChannel.arguments, ["channel": 2, "gamma": 0.8, "visible": false, "color": "#ff00ff"])
        XCTAssertEqual(setChannel.toolArguments(for: registry.command("set_channel")!, document: nil),
                       ["channel": 1, "gamma": 0.8, "visible": false, "color": "#ff00ff"])

        XCTAssertNil(try registry.parse("zoom"), "no command named")
        XCTAssertNil(try registry.parse("   "))
        XCTAssertThrowsError(try registry.parse("set_z three")) {
            XCTAssertEqual($0 as? CommandParseError, .badValue(argument: "z", value: "three"))
        }
        XCTAssertThrowsError(try registry.parse("set_z 3 4")) {
            XCTAssertEqual($0 as? CommandParseError, .tooManyValues(command: "set_z", value: "4"))
        }
        XCTAssertThrowsError(try registry.parse("set_z depth=3")) {
            XCTAssertEqual($0 as? CommandParseError, .unknownArgument(command: "set_z", name: "depth"))
        }
        XCTAssertThrowsError(try registry.parse("set_projection sideways"))
    }

    // MARK: - MCP

    @MainActor
    func testToolsListDerivedFromRegistry() async throws {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        // The default host lists exactly the shared registry's MCP commands.
        let host = ViewerMCPHost(viewer: viewer)
        XCTAssertEqual(host.tools.count, CommandRegistry.shared.mcpCommands.count)
        XCTAssertEqual(host.tools, CommandRegistry.shared.mcpCommands.compactMap(\.tool))

        // A registry with an extra MCP command and a UI-only one: only the MCP one reaches agents.
        let echo = ToolSpec(name: "echo_title", description: "Echoes.", inputSchema: ToolCatalog.object([
            "text": ToolCatalog.string("Text."),
        ], required: ["text"]))
        let registry = CommandRegistry(ViewerMCPHost.standardCommands)
        registry.register(Command(tool: echo, title: "Echo", summary: "Echo (echo_title)") { _, args in
            ToolResult(content: [.text(try args.requiredString("text"))])
        })
        registry.register(Self.noop("view.zoomIn", title: "Zoom In"))
        let custom = ViewerMCPHost(viewer: viewer, registry: registry)
        XCTAssertEqual(custom.tools.count, registry.mcpCommands.count)
        XCTAssertEqual(custom.tools.map(\.name), Self.toolNames + ["echo_title"])
        let server = MCPServer(host: custom, version: "test")
        let list = await server.handle(body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8),
                                       headers: ["MCP-Protocol-Version": "2025-06-18"])
        let listJSON = try JSONValue(parsing: XCTUnwrap(list.body))
        let listed = try XCTUnwrap(listJSON["result"]?["tools"]?.arrayValue)
        XCTAssertEqual(listed.count, registry.mcpCommands.count)
        XCTAssertEqual(listed.last?["name"], "echo_title")

        let r = try await custom.call(tool: "echo_title", arguments: ["text": "hi"])
        XCTAssertEqual(r.content, [.text("hi")])
        // UI-only commands are unknown tools; arguments are still checked against the schema.
        do {
            _ = try await custom.call(tool: "view.zoomIn", arguments: [:])
            XCTFail("a UI-only command is not a tool")
        } catch let e as MCPError {
            XCTAssertEqual(e.code, -32602)
            XCTAssertEqual(e.message, "Unknown tool: view.zoomIn")
        }
        do {
            _ = try await custom.call(tool: "echo_title", arguments: ["txt": "hi"])
            XCTFail("unknown argument")
        } catch let e as MCPError {
            XCTAssertEqual(e.code, -32602)
        }
    }

    /// A palette run goes through the same handler as MCP: 1-based values in, the tool's 0-based call out.
    @MainActor
    func testPaletteInvocationRunsTheToolHandler() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-cmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cmd.lif")
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "Stack", width: 16, height: 16, channels: 2, depth: 5, luts: ["Green", "Red"]),
        ], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: url)
        let host = ViewerMCPHost(viewer: viewer)
        let registry = CommandRegistry.shared

        let invocation = try XCTUnwrap(registry.parse("set_z 3"))
        let command = try XCTUnwrap(registry.command(invocation.commandID))
        let r = try await host.call(tool: command.id, arguments: invocation.toolArguments(for: command, document: doc.id))
        XCTAssertFalse(r.isError)
        XCTAssertEqual(doc.z, 2, "slice 3 of 5 in the UI is z = 2")

        // Palette defaults: a toggle when no value is typed.
        let projection = try XCTUnwrap(registry.command("set_projection"))
        XCTAssertEqual(projection.paletteDefaults?(doc), ["mode": "max"])
        XCTAssertEqual(registry.command("set_overlay")?.paletteDefaults?(doc), ["clipping": true])
        XCTAssertEqual(registry.command("set_z")?.paletteRanges?(doc), ["z": 1...5])
        XCTAssertEqual(registry.command("solo_channel")?.paletteRanges?(doc), ["channel": 1...2])
        XCTAssertFalse(registry.command("undo")!.isAvailable(nil), "no window, no document")
    }
}
