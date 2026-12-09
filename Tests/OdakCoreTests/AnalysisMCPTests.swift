import XCTest
import LIFKit
import LIFMCP
import LIFAnalysis
@testable import OdakCore

/// Task C: `analyze_puncta`, `get_analysis`, `list_presets` and the `analysis` part of `get_state`.
final class AnalysisMCPTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-analysis-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func texts(_ r: ToolResult) -> [String] {
        r.content.compactMap { c -> String? in if case .text(let s) = c { return s }; return nil }
    }

    private func json(_ r: ToolResult, _ index: Int) throws -> JSONValue {
        let t = texts(r)
        XCTAssertTrue(t.indices.contains(index), "no text content \(index) in \(t)")
        return try JSONValue(parsing: Data(t[index].utf8))
    }

    /// A host with its own preset store and the fixture open (series 0: the LC3 stack, series 1: one channel).
    @MainActor
    private func openHost() async throws -> (ViewerMCPHost, OpenDocument, AnalysisFixture.Written) {
        let w = try AnalysisFixture.write(to: dir.appendingPathComponent("mcp.lif"), extra: [
            SyntheticLIFFile.Series(name: "one channel", width: 32, height: 32, channels: 1, depth: 2, luts: ["Red"],
                                    pixelSizeMicrons: 0.5),
        ])
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let store = AnalysisPresetStore(directory: dir.appendingPathComponent("support"))
        store.save(AnalysisFixture.preset)
        let host = ViewerMCPHost(viewer: viewer, analysisPresets: store)
        let opened = try await host.call(tool: "open_file", arguments: ["path": .string(w.url.path)])
        XCTAssertFalse(opened.isError, texts(opened).joined())
        let doc = try XCTUnwrap(viewer.documents.first)
        doc.analysisService = AnalysisService()
        return (host, doc, w)
    }

    @MainActor
    private func expectInvalidParams(_ host: ViewerMCPHost, _ tool: String, _ args: JSONValue,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let r = try await host.call(tool: tool, arguments: args)
            XCTFail("expected -32602 for \(args), got \(texts(r))", file: file, line: line)
        } catch let e as MCPError {
            XCTAssertEqual(e.code, -32602, e.message, file: file, line: line)
            XCTAssertTrue(e.message.hasPrefix(tool), e.message, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    @MainActor
    private func expectError(_ host: ViewerMCPHost, _ tool: String, _ args: JSONValue, contains needle: String,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let r = try await host.call(tool: tool, arguments: args)
        XCTAssertTrue(r.isError, "expected isError, got \(texts(r))", file: file, line: line)
        let text = texts(r).joined(separator: " ")
        XCTAssertTrue(text.contains(needle), "“\(needle)” not in “\(text)”", file: file, line: line)
        XCTAssertTrue(text.hasSuffix(".") || text.hasSuffix(")."), text, file: file, line: line)
    }

    // MARK: - Tools

    func testToolsAreListedInCatalogOrder() throws {
        XCTAssertEqual(Array(ToolCatalog.all.map(\.name).suffix(4)),
                       ["analyze_puncta", "get_analysis", "list_presets", "analyze_batch"])
        XCTAssertEqual(ToolCatalog.all.count, 26)
        let schema = ToolCatalog.analyzePuncta.inputSchema
        XCTAssertEqual(schema["properties"]?["params"]?["type"], "object")
        XCTAssertEqual(schema["properties"]?["params"]?["additionalProperties"], false)
        XCTAssertEqual(schema["properties"]?["roles"]?["type"], "object")
        XCTAssertEqual(schema["properties"]?["roles"]?["properties"]?["nuclei"]?["type"], ["integer", "null"],
                       "the handler takes null for no nuclear channel")
        XCTAssertTrue(ToolCatalog.analyzePuncta.description.contains("rounded to 4 decimals"))
        XCTAssertTrue(ToolCatalog.getAnalysis.description.contains("rounded to 4 decimals"))
        XCTAssertEqual(schema["properties"]?["cells"]?["enum"], ["nuclei", "existing"])
        XCTAssertEqual(schema["required"], [])
        XCTAssertTrue(ToolCatalog.analyzePuncta.description.contains("max projection"))
        // analyze_batch (D4): every argument optional; series is a list or "all"; slice is a policy, not an index.
        let batch = ToolCatalog.analyzeBatch.inputSchema
        XCTAssertEqual(Set(batch["properties"]?.objectValue.map { Array($0.keys) } ?? []),
                       Set(["document", "series", "slice", "preset", "params", "roles", "cells", "if_analysed"]))
        XCTAssertEqual(batch["properties"]?["if_analysed"]?["enum"], ["reanalyse", "skip"])
        XCTAssertEqual(batch["properties"]?["if_analysed"]?["default"], "reanalyse")
        XCTAssertTrue(ToolCatalog.analyzeBatch.description.contains("One document per call"))
        XCTAssertEqual(batch["required"], [])
        XCTAssertEqual(batch["properties"]?["series"]?["anyOf"]?[0]?["type"], "array")
        XCTAssertEqual(batch["properties"]?["series"]?["anyOf"]?[0]?["items"]?["type"], "integer")
        XCTAssertEqual(batch["properties"]?["series"]?["anyOf"]?[1]?["enum"], ["all"])
        XCTAssertEqual(batch["properties"]?["slice"]?["enum"], ["middle", "current", "best_focus"])
        XCTAssertEqual(batch["properties"]?["slice"]?["default"], "middle")
        XCTAssertEqual(batch["properties"]?["cells"]?["enum"], ["nuclei", "existing"])
        XCTAssertEqual(batch["properties"]?["params"]?["additionalProperties"], false)
        XCTAssertTrue(ToolCatalog.analyzeBatch.description.contains("get_job"))
        XCTAssertTrue(ToolCatalog.analyzeBatch.description.contains("get_analysis"))
        XCTAssertTrue(ToolCatalog.getJob.description.contains("analyze_batch"))
        // UI-only analysis commands never reach agents.
        for spec in AnalysisCommands.specs {
            XCTAssertFalse(spec.exposure.contains(.mcp), spec.id)
            XCTAssertNil(CommandRegistry.shared.mcpCommands.first { $0.id == spec.id })
        }
        XCTAssertEqual(AnalysisCommands.spec(AnalysisCommandID.analyze)?.shortcut?.display, "⌥⌘A")
        XCTAssertEqual(AnalysisCommands.spec(AnalysisCommandID.toggleOverlay)?.shortcut?.display, "A")
        XCTAssertEqual(AnalysisCommands.spec(AnalysisCommandID.toggleOverlay)?.shortcut?.requiresViewportFocus, true)
        let ids = AnalysisCommands.specs.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        let commands = AnalysisCommands.commands(isAvailable: { _ in { _ in true } }, perform: { _, _ in })
        XCTAssertEqual(commands.map(\.id), ids)
        XCTAssertEqual(commands.first?.title, "Analyze Puncta…")
    }

    @MainActor
    func testAnalyzePunctaThenGetAnalysisAndState() async throws {
        let (host, doc, w) = try await openHost()
        let r = try await host.call(tool: "analyze_puncta", arguments: [
            "preset": "Test LC3", "params": ["r_thresh": 2], "cells": "nuclei",
        ])
        XCTAssertFalse(r.isError, texts(r).joined())
        let sentence = texts(r)[0]
        XCTAssertTrue(sentence.hasPrefix("Analysed series 0 (\"rfp gfp lc3 2\"), slice 1 (2 of 3): 4 cells, 12 yellow, "
            + "12 red-only and "), sentence)
        let result = try json(r, 1)
        XCTAssertEqual(result["slice"], 1, "0-based")
        XCTAssertEqual(result["depth"], 3)
        XCTAssertEqual(result["series"], 0)
        XCTAssertEqual(result["preset"], "Test LC3")
        XCTAssertEqual(result["cell_source"], "nuclei")
        XCTAssertEqual(result["condition"], "rfp gfp lc3")
        XCTAssertEqual(result["roles"], ["nuclei": 0, "red": 2, "green": 1])
        // Numbers come back through JSON text: compare them as numbers ("2" and "2.0" are the same value).
        XCTAssertEqual(result["parameters"]?["spot_size_um"]?.doubleValue, 0.5)
        XCTAssertEqual(result["parameters"]?["r_thresh"]?.doubleValue, 2)
        XCTAssertEqual(result["summary"]?["cells"], 4)
        XCTAssertEqual(result["summary"]?["yellow"], 12)
        XCTAssertEqual(result["summary"]?["red"], 12)
        XCTAssertEqual(result["summary"]?["yellow_red_ratio"]?.doubleValue, 1)
        let rows = try XCTUnwrap(result["cells"]?.arrayValue)
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            XCTAssertEqual(row["yellow"], 3)
            XCTAssertEqual(row["red"], 3)
            XCTAssertEqual(row["yellow_red_ratio"]?.doubleValue, 1)
        }
        XCTAssertNil(result["spots"], "spots only on request")
        XCTAssertEqual(doc.analysis(for: 0)?.cells.count, 4, "the same analysis the app shows")

        let state = try json(try await host.call(tool: "get_state", arguments: [:]), 0)
        XCTAssertEqual(state["analysis"]?["cells"], 4)
        XCTAssertEqual(state["analysis"]?["slice"], 1)
        XCTAssertEqual(state["analysis"]?["running"], false)

        let got = try json(try await host.call(tool: "get_analysis", arguments: ["include_spots": true]), 0)
        XCTAssertEqual(got["summary"], result["summary"])
        let spots = try XCTUnwrap(got["spots"]?.arrayValue)
        XCTAssertEqual(spots.count, doc.analysis(for: 0)?.spots.count)
        let first = try XCTUnwrap(spots.first)
        XCTAssertNotNil(first["x_um"]?.doubleValue)
        XCTAssertTrue(["yellow", "red", "black"].contains(first["class"]?.stringValue ?? ""))
        _ = w

        // Count again in the same cells with another threshold: classes change, cells stay.
        let again = try json(try await host.call(tool: "analyze_puncta", arguments: [
            "preset": "Test LC3", "cells": "existing", "params": ["r_thresh": 100],
        ]), 1)
        XCTAssertEqual(again["summary"]?["cells"], 4)
        XCTAssertEqual(again["summary"]?["red"], 0)
        XCTAssertEqual(again["summary"]?["yellow_red_ratio"], .null, "no red-only puncta: null, not NaN")

        // A state without an analysis has no analysis key.
        _ = try await host.call(tool: "select_series", arguments: ["series": 1])
        let other = try json(try await host.call(tool: "get_state", arguments: [:]), 0)
        XCTAssertNil(other["analysis"])
    }

    @MainActor
    func testListPresets() async throws {
        let (host, _, _) = try await openHost()
        let list = try json(try await host.call(tool: "list_presets", arguments: [:]), 0)
        XCTAssertEqual(list["default"], "Tandem LC3 (SP8 40x)")
        let presets = try XCTUnwrap(list["presets"]?.arrayValue)
        XCTAssertEqual(presets.map { $0["name"] }, ["Tandem LC3 (SP8 40x)", "Test LC3"])
        let builtIn = presets[0]
        let parameters = builtIn["parameters"]
        XCTAssertEqual(parameters?["spot_size_um"]?.doubleValue, 0.1)
        XCTAssertEqual(parameters?["peak_nstd"]?.doubleValue, 2)
        XCTAssertEqual(parameters?["red_minimum_sd"]?.doubleValue, 1)
        XCTAssertEqual(parameters?["r_thresh"]?.doubleValue, 2)
        XCTAssertEqual(builtIn["r_thresh_confirmed"], false)
        XCTAssertEqual(builtIn["roles"], .null)
        XCTAssertEqual(builtIn["segmentation"]?["propagation_lambda"]?.doubleValue, 0.05)
    }

    @MainActor
    func testBadArgumentsAreProtocolErrors() async throws {
        let (host, _, _) = try await openHost()
        await expectInvalidParams(host, "analyze_puncta", ["params": 3])
        await expectInvalidParams(host, "analyze_puncta", ["params": ["spot_size": 0.5]])
        await expectInvalidParams(host, "analyze_puncta", ["params": ["spot_size_um": 0]])
        await expectInvalidParams(host, "analyze_puncta", ["params": ["peak_nstd": "high"]])
        await expectInvalidParams(host, "analyze_puncta", ["params": ["r_thresh": -1]])
        await expectInvalidParams(host, "analyze_puncta", ["params": ["red_minimum_sd": 5000]])
        await expectInvalidParams(host, "analyze_puncta", ["roles": ["red": -1]])
        await expectInvalidParams(host, "analyze_puncta", ["roles": ["green": .null]])
        await expectInvalidParams(host, "analyze_puncta", ["roles": ["dapi": 0]])
        await expectInvalidParams(host, "analyze_puncta", ["roles": "red"])
        await expectInvalidParams(host, "analyze_puncta", ["cells": "auto"])
        await expectInvalidParams(host, "analyze_puncta", ["series": -1])
        await expectInvalidParams(host, "analyze_puncta", ["slice": "2"])
        await expectInvalidParams(host, "analyze_puncta", ["z": 1])
        await expectInvalidParams(host, "get_analysis", ["include_spots": "yes"])
        await expectInvalidParams(host, "get_analysis", ["series": 1.5])
        await expectInvalidParams(host, "list_presets", ["name": "x"])
    }

    @MainActor
    func testRuntimeFailuresAreSentences() async throws {
        let (host, doc, _) = try await openHost()
        try await expectError(host, "analyze_puncta", ["preset": "Nope"], contains: "no preset named \"Nope\"")
        try await expectError(host, "analyze_puncta", ["series": 5], contains: "Series 5 doesn't exist")
        try await expectError(host, "analyze_puncta", ["slice": 9], contains: "Slice 9 doesn't exist")
        try await expectError(host, "analyze_puncta", ["series": 1], contains: "No GFP (green) channel is assigned")
        try await expectError(host, "analyze_puncta", ["cells": "existing"], contains: "no cells to count in")
        try await expectError(host, "analyze_puncta", ["roles": ["red": 7]],
                              contains: "The mRFP (red) channel 7 doesn't exist")
        try await expectError(host, "analyze_puncta", ["roles": ["nuclei": .null]],
                              contains: "needs a nuclear channel")
        try await expectError(host, "get_analysis", [:], contains: "has not been analysed yet. Call analyze_puncta")
        doc.setProjection(.max)
        try await expectError(host, "analyze_puncta", [:], contains: "call set_projection with mode \"none\"")
        XCTAssertNil(doc.analysis(for: 0))
    }

    @MainActor
    func testUndoOverMCPRevertsAnAnalysisEdit() async throws {
        let (host, doc, _) = try await openHost()
        _ = try await host.call(tool: "analyze_puncta", arguments: ["preset": "Test LC3"])
        let before = try XCTUnwrap(doc.analysis(for: 0))
        _ = try await doc.editCells(.delete([1]))
        let undone = try await host.call(tool: "undo", arguments: [:])
        XCTAssertFalse(undone.isError)
        XCTAssertEqual(texts(undone).first, "Undid Delete Cell.")
        XCTAssertEqual(doc.analysis(for: 0), before)
    }

    /// Owner ruling M13 / final review core I4: analyze_puncta replacing a hand-edited analysis is the undo step
    /// "Analyze Puncta" and keeps the edits' steps; its JSON is the run's result.
    @MainActor
    func testAnalyzePunctaOverHandEditsIsUndoable() async throws {
        let (host, doc, _) = try await openHost()
        _ = try await host.call(tool: "analyze_puncta", arguments: ["preset": "Test LC3"])
        let edited = try await doc.editCells(.delete([1]))
        let r = try await host.call(tool: "analyze_puncta", arguments: ["preset": "Test LC3"])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertTrue(texts(r)[0].contains("can be restored with undo"), texts(r)[0])
        XCTAssertEqual(try json(r, 1)["summary"]?["cells"], .int(doc.analysis(for: 0)?.cells.count ?? -1))
        XCTAssertEqual(doc.undoAction, .analyzePuncta)
        let undone = try await host.call(tool: "undo", arguments: [:])
        XCTAssertEqual(texts(undone).first, "Undid Analyze Puncta.")
        XCTAssertEqual(doc.analysis(for: 0), edited, "the hand-edited analysis comes back")
        XCTAssertEqual(doc.undoAction, .deleteCell, "the edit's step is still there")
    }
}
