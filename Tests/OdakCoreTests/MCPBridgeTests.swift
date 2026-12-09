import XCTest
import CoreGraphics
import ImageIO
import Metal
import LIFKit
import LIFMCP
import LIFRender
@testable import OdakCore

/// A bridge that records calls and returns a fixed viewport image (or nil: "no window").
@MainActor
private final class FakeBridge: ViewerUIBridge {
    var viewport: CGImage?
    var zoom: Double?
    var snapshotRequests: [(DocumentID, Int)] = []
    var opened: [DocumentID] = []
    var fronted: [DocumentID] = []

    init(viewport: CGImage? = nil) {
        self.viewport = viewport
    }

    func viewportSnapshot(document: DocumentID, maxPixels: Int) async -> CGImage? {
        snapshotRequests.append((document, maxPixels))
        return viewport
    }

    func viewportZoom(document: DocumentID) -> Double? { zoom }
    func bringToFront(document: DocumentID) { fronted.append(document) }
    func openWindow(for document: OpenDocument) { opened.append(document.id) }
}

/// Export settings as the UI's store provides them, recording noted folders.
private final class FakeExportSettings: ExportSettingsProviding, @unchecked Sendable {
    let exportNamingTemplate: NamingTemplate
    let defaultFolder: URL
    private let lock = NSLock()
    private var _noted: [ResolvedFolders] = []

    init(template: NamingTemplate, defaultFolder: URL) {
        self.exportNamingTemplate = template
        self.defaultFolder = defaultFolder
    }

    var noted: [ResolvedFolders] { lock.lock(); defer { lock.unlock() }; return _noted }

    func noteExportFolder(_ paths: ResolvedFolders) -> Bool {
        lock.lock(); defer { lock.unlock() }
        _noted.append(paths)
        return paths.folder != paths.defaultFolder
    }
}

final class MCPBridgeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Helpers

    private typealias S = SyntheticLIFFile.Series

    private static let specNames = [
        "list_documents", "open_file", "list_series", "select_series", "get_state", "set_channel", "auto_contrast",
        "set_z", "set_projection", "get_histogram", "get_snapshot", "export_image", "get_metadata",
        "solo_channel", "set_overlay", "apply_palette", "undo", "redo", "set_view_mode", "export_batch", "get_job",
        "cancel_job", "analyze_puncta", "get_analysis", "list_presets", "analyze_batch",
    ]

    /// Series 0 "Stack": 64x48, 2 channels (Green, Red), depth 5. Series 1 "Plane": 32x32, 1 channel, depth 1.
    private func sampleFile(name: String = "sample.lif") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write([
            S(name: "Stack", width: 64, height: 48, channels: 2, depth: 5, luts: ["Green", "Red"]),
            S(name: "Plane", width: 32, height: 32, channels: 1, depth: 1, luts: ["Blue"]),
        ], to: url)
        return url
    }

    @MainActor
    private func makeHost(bridge: (any ViewerUIBridge)? = nil,
                          exportSettings: (any ExportSettingsProviding)? = nil) -> (ViewerMCPHost, ViewerState) {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        return (ViewerMCPHost(viewer: viewer, bridge: bridge, exportSettings: exportSettings), viewer)
    }

    @MainActor
    private func openSample(_ host: ViewerMCPHost, url: URL? = nil) async throws -> ToolResult {
        let path = try url ?? sampleFile()
        let r = try await host.call(tool: "open_file", arguments: ["path": .string(path.path)])
        XCTAssertFalse(r.isError, texts(r).joined())
        return r
    }

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available on this machine; rendering tests need a GPU.")
        }
    }

    private func texts(_ r: ToolResult) -> [String] {
        r.content.compactMap { c -> String? in if case .text(let s) = c { return s }; return nil }
    }

    private func json(_ r: ToolResult, _ index: Int) throws -> JSONValue {
        let t = texts(r)
        XCTAssertTrue(t.indices.contains(index), "no text content \(index) in \(t)")
        return try JSONValue(parsing: Data(t[index].utf8))
    }

    private func errorText(_ r: ToolResult, file: StaticString = #filePath, line: UInt = #line) -> String {
        XCTAssertTrue(r.isError, "expected isError, got \(texts(r))", file: file, line: line)
        return texts(r).joined(separator: " ")
    }

    @MainActor
    private func state(_ host: ViewerMCPHost, document: Int? = nil) async throws -> JSONValue {
        let args: JSONValue = document.map { ["document": .int($0)] } ?? [:]
        let r = try await host.call(tool: "get_state", arguments: args)
        XCTAssertFalse(r.isError, texts(r).joined())
        return try json(r, 0)
    }

    @MainActor
    private func expectInvalidParams(_ body: () async throws -> ToolResult,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let r = try await body()
            XCTFail("expected -32602, got \(texts(r))", file: file, line: line)
        } catch let e as MCPError {
            XCTAssertEqual(e.code, -32602, e.message, file: file, line: line)
            XCTAssertFalse(e.message.isEmpty, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    private func solidImage(width: Int, height: Int) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func pngSize(_ data: Data) throws -> (Int, Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (props[kCGImagePropertyPixelWidth] as? Int ?? -1, props[kCGImagePropertyPixelHeight] as? Int ?? -1)
    }

    private func pngData(_ r: ToolResult) throws -> Data {
        try XCTUnwrap(r.content.compactMap { c -> Data? in if case .image(let d) = c { return d }; return nil }.first)
    }

    // MARK: - Surface

    @MainActor
    func testToolsListMatchesSpecNames() {
        let (host, _) = makeHost()
        XCTAssertEqual(host.tools.map(\.name), Self.specNames)
        XCTAssertEqual(Set(host.tools.map(\.name)).count, 26)
        XCTAssertEqual(ToolCatalog.all.map(\.name), Self.specNames)
    }

    func testEverySchemaIsAnObjectSchemaWithARequiredList() throws {
        for spec in ToolCatalog.all {
            let schema = spec.inputSchema
            XCTAssertEqual(schema["type"], "object", spec.name)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue, spec.name)
            let required = try XCTUnwrap(schema["required"]?.arrayValue, spec.name)
            XCTAssertEqual(schema["additionalProperties"], false, spec.name)
            for name in required {
                let key = try XCTUnwrap(name.stringValue, spec.name)
                XCTAssertNotNil(properties[key], "\(spec.name): required \(key) is not a property")
            }
            for (key, property) in properties {
                XCTAssertNotNil(property["description"]?.stringValue, "\(spec.name).\(key) has no description")
                XCTAssertTrue(property["type"] != nil || property["anyOf"] != nil, "\(spec.name).\(key) has no type")
                XCTAssertEqual(key, key.lowercased(), "snake_case")
                XCTAssertFalse(key.contains("-"), "snake_case")
            }
            XCTAssertGreaterThan(spec.description.count, 40, spec.name)
            if properties["document"] != nil { XCTAssertFalse(required.contains("document"), "document is optional") }
        }
        XCTAssertEqual(ToolCatalog.setZ.inputSchema["required"], ["z"])
        XCTAssertTrue(ToolCatalog.setZ.description.contains("0-based"))
        XCTAssertEqual(ToolCatalog.exportImage.inputSchema["required"], ["path"])
        XCTAssertEqual(ToolCatalog.exportImage.inputSchema["properties"]?["format"]?["enum"],
                       ["jpeg", "png", "tiff", "tiff_raw"])
    }

    // MARK: - Documents and series

    @MainActor
    func testOpenFileThenListSeries() async throws {
        let bridge = FakeBridge()
        let (host, viewer) = makeHost(bridge: bridge)
        let opened = try await openSample(host)
        let info = try json(opened, 0)
        XCTAssertEqual(info["document"], 1)
        XCTAssertEqual(info["series"]?.arrayValue?.count, 2)
        XCTAssertEqual(bridge.opened, [DocumentID(raw: 1)], "a window is asked for")
        XCTAssertEqual(viewer.frontmost, DocumentID(raw: 1))

        let list = try await host.call(tool: "list_series", arguments: [:])
        XCTAssertFalse(list.isError)
        let series = try XCTUnwrap(try json(list, 0)["series"]?.arrayValue)
        XCTAssertEqual(series.count, 2)
        XCTAssertEqual(series[0]["name"], "Stack")
        XCTAssertEqual(series[0]["width"], 64)
        XCTAssertEqual(series[0]["height"], 48)
        XCTAssertEqual(series[0]["depth"], 5)
        XCTAssertEqual(series[0]["channels"]?.arrayValue?.count, 2)
        XCTAssertEqual(series[0]["channels"]?[0]?["lut"], "green")
        XCTAssertEqual(series[0]["channels"]?[0]?["bit_depth"], 8)
        XCTAssertNotNil(series[0]["pixel_size_um"]?["x"]?.doubleValue)
        XCTAssertEqual(series[1]["depth"], 1)
        XCTAssertEqual(series[1]["readable"], true)

        let docs = try json(try await host.call(tool: "list_documents", arguments: [:]), 0)
        XCTAssertEqual(docs["documents"]?[0]?["id"], 1)
        XCTAssertEqual(docs["documents"]?[0]?["frontmost"], true)
        XCTAssertEqual(docs["documents"]?[0]?["series_count"], 2)

        // Opening the same file again returns the open document instead of a second copy.
        let again = try await openSample(host, url: dir.appendingPathComponent("sample.lif"))
        XCTAssertEqual(try json(again, 0)["document"], 1)
        XCTAssertEqual(try json(again, 0)["already_open"], true)
        XCTAssertEqual(viewer.documents.count, 1)
        XCTAssertEqual(bridge.fronted, [DocumentID(raw: 1)])
    }

    @MainActor
    func testOpenNonLIFIsError() async throws {
        let (host, viewer) = makeHost()
        let txt = dir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: txt)
        let wrongType = errorText(try await host.call(tool: "open_file", arguments: ["path": .string(txt.path)]))
        XCTAssertTrue(wrongType.contains("not a .lif file"), wrongType)

        let fake = dir.appendingPathComponent("fake.lif")
        try Data("definitely not a Leica file".utf8).write(to: fake)
        let notLIF = errorText(try await host.call(tool: "open_file", arguments: ["path": .string(fake.path)]))
        XCTAssertTrue(notLIF.contains("isn't a Leica LIF file"), notLIF)

        let missing = errorText(try await host.call(tool: "open_file",
                                                    arguments: ["path": .string(dir.appendingPathComponent("none.lif").path)]))
        XCTAssertTrue(missing.contains("No file exists"), missing)
        XCTAssertTrue(viewer.documents.isEmpty, "the app keeps running with nothing opened")
    }

    @MainActor
    func testNoDocumentAndUnknownDocumentAreErrors() async throws {
        let (host, _) = makeHost()
        for tool in ["get_state", "list_series", "get_metadata"] {
            let text = errorText(try await host.call(tool: tool, arguments: [:]))
            XCTAssertEqual(text, "No file is open. Call open_file first.")
        }
        _ = try await openSample(host)
        let unknown = errorText(try await host.call(tool: "set_z", arguments: ["document": 9, "z": 0]))
        XCTAssertTrue(unknown.contains("no open document with id 9"), unknown)
    }

    @MainActor
    func testSeriesAddressedByIndexNotName() async throws {
        let url = dir.appendingPathComponent("twins.lif")
        try SyntheticLIFFile.write([
            S(name: "rfp gfp lc3 ", width: 16, height: 16, channels: 1, depth: 3),
            S(name: "rfp gfp lc3 ", width: 24, height: 24, channels: 2, depth: 4),
        ], to: url)
        let (host, viewer) = makeHost()
        _ = try await openSample(host, url: url)
        let r = try await host.call(tool: "select_series", arguments: ["series": 1])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertEqual(try viewer.document().selectedSeries, 1)
        XCTAssertEqual(try json(r, 1)["series"], 1)
        XCTAssertEqual(try json(r, 1)["depth"], 4)

        let bad = errorText(try await host.call(tool: "select_series", arguments: ["series": 5]))
        XCTAssertTrue(bad.contains("Series 5 doesn't exist"), bad)
        XCTAssertEqual(try viewer.document().selectedSeries, 1)
    }

    @MainActor
    func testUnreadableSeriesIsError() async throws {
        let url = dir.appendingPathComponent("broken.lif")
        try SyntheticLIFFile.write([
            S(name: "Good", width: 16, height: 16, channels: 1, depth: 2),
            S(name: "Bad", width: 16, height: 16, channels: 1, depth: 2, missingBlock: true),
        ], to: url)
        let (host, _) = makeHost()
        _ = try await openSample(host, url: url)
        let text = errorText(try await host.call(tool: "select_series", arguments: ["series": 1]))
        XCTAssertTrue(text.hasPrefix("Series 1 (\"Bad\") can't be read"), text)
    }

    // MARK: - Power UX tools (Task 14)

    @MainActor
    func testSoloChannelOverlayPaletteUndoRedo() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let doc = try viewer.document()
        var s = try await state(host)
        XCTAssertEqual(s["clipping_overlay"], false)
        XCTAssertEqual(s["solo_channel"], JSONValue.null)
        XCTAssertEqual(s["can_undo"], false)
        XCTAssertEqual(s["can_redo"], false)

        var r = try await host.call(tool: "solo_channel", arguments: ["channel": 1])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertTrue(texts(r)[0].contains("alone"), texts(r)[0])
        s = try json(r, 1)
        XCTAssertEqual(s["solo_channel"], 1)
        XCTAssertEqual(s["channels"]?[0]?["visible"], false)
        XCTAssertEqual(s["channels"]?[1]?["visible"], true)
        r = try await host.call(tool: "solo_channel", arguments: ["channel": 1])
        s = try json(r, 1)
        XCTAssertEqual(s["solo_channel"], JSONValue.null)
        XCTAssertEqual(s["channels"]?[0]?["visible"], true, "solo again restores")

        r = try await host.call(tool: "set_overlay", arguments: ["clipping": true])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertEqual(try json(r, 1)["clipping_overlay"], true)
        XCTAssertTrue(doc.clippingOverlay)

        r = try await host.call(tool: "apply_palette", arguments: ["palette": "publication_safe"])
        XCTAssertFalse(r.isError, texts(r).joined())
        s = try json(r, 1)
        XCTAssertEqual(s["channels"]?[0]?["color"], "magenta")
        XCTAssertEqual(s["channels"]?[1]?["color"], "green")

        r = try await host.call(tool: "undo", arguments: [:])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertEqual(texts(r)[0], "Undid Palette.")
        s = try json(r, 1)
        XCTAssertEqual(s["channels"]?[0]?["color"], "green")
        XCTAssertEqual(s["can_redo"], true)
        r = try await host.call(tool: "redo", arguments: [:])
        XCTAssertEqual(texts(r)[0], "Redid Palette.")
        XCTAssertEqual(try json(r, 1)["channels"]?[0]?["color"], "magenta")

        // Undo back to the start, then there is nothing left: an English isError sentence, not a protocol error.
        while doc.canUndo { _ = try await host.call(tool: "undo", arguments: [:]) }
        let none = errorText(try await host.call(tool: "undo", arguments: [:]))
        XCTAssertTrue(none.hasPrefix("There is nothing to undo"), none)
        _ = try await host.call(tool: "set_channel", arguments: ["channel": 0, "gamma": 2])
        let noRedo = errorText(try await host.call(tool: "redo", arguments: [:]))
        XCTAssertTrue(noRedo.hasPrefix("There is nothing to redo"), noRedo)
    }

    @MainActor
    func testPowerUXToolsRejectBadArguments() async throws {
        let (host, _) = makeHost()
        _ = try await openSample(host)
        await expectInvalidParams { try await host.call(tool: "solo_channel", arguments: [:]) }
        await expectInvalidParams { try await host.call(tool: "solo_channel", arguments: ["channel": -1]) }
        await expectInvalidParams { try await host.call(tool: "set_overlay", arguments: [:]) }
        await expectInvalidParams { try await host.call(tool: "set_overlay", arguments: ["clipping": "yes"]) }
        await expectInvalidParams { try await host.call(tool: "apply_palette", arguments: ["palette": "viridis"]) }
        await expectInvalidParams { try await host.call(tool: "undo", arguments: ["steps": 2]) }
        let missing = errorText(try await host.call(tool: "solo_channel", arguments: ["channel": 7]))
        XCTAssertTrue(missing.hasPrefix("Channel 7 doesn't exist"), missing)
        let unknown = errorText(try await host.call(tool: "undo", arguments: ["document": 99]))
        XCTAssertTrue(unknown.contains("no open document with id 99"), unknown)
    }

    // MARK: - State changes

    @MainActor
    func testSetChannelChangesState() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let r = try await host.call(tool: "set_channel",
                                    arguments: ["channel": 1, "visible": false, "color": "#ff8000", "min": 10,
                                                "max": 999, "gamma": 1.5])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertTrue(texts(r)[0].contains("max was clamped to 255"), texts(r)[0])
        let s = try await state(host)
        XCTAssertEqual(s["channels"]?[1]?["visible"], false)
        XCTAssertEqual(s["channels"]?[1]?["color"], "#ff8000")
        XCTAssertEqual(s["channels"]?[1]?["min"], 10)
        XCTAssertEqual(s["channels"]?[1]?["max"], 255)
        XCTAssertEqual(s["channels"]?[1]?["gamma"], 1.5)
        XCTAssertEqual(s["channels"]?[0]?["visible"], true)
        let doc = try viewer.document()
        XCTAssertFalse(doc.currentSettings[1].visible)

        _ = try await host.call(tool: "set_channel", arguments: ["channel": 1, "color": "Magenta"])
        XCTAssertEqual(doc.currentSettings[1].lut, .magenta)
        XCTAssertNil(doc.currentSettings[1].customColor, "a preset clears the custom colour")

        let missing = errorText(try await host.call(tool: "set_channel", arguments: ["channel": 7, "visible": true]))
        XCTAssertTrue(missing.contains("Channel 7 doesn't exist"), missing)
        await expectInvalidParams { try await host.call(tool: "set_channel", arguments: ["channel": 0, "color": "plaid"]) }
        await expectInvalidParams { try await host.call(tool: "set_channel", arguments: ["channel": 0]) }
        await expectInvalidParams { try await host.call(tool: "set_channel", arguments: ["channel": 0, "min": 9, "max": 3]) }
    }

    @MainActor
    func testSetZOutOfRangeIsError() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        _ = try await host.call(tool: "select_series", arguments: ["series": 1])   // depth 1
        let text = errorText(try await host.call(tool: "set_z", arguments: ["z": 1]))
        XCTAssertTrue(text.contains("depth"), text)
        XCTAssertTrue(text.contains("z must be 0"), text)
        XCTAssertEqual(try viewer.document().z, 0)

        _ = try await host.call(tool: "select_series", arguments: ["series": 0])
        let ok = try await host.call(tool: "set_z", arguments: ["z": 4])
        XCTAssertFalse(ok.isError)
        XCTAssertEqual(try viewer.document().z, 4, "0-based: 4 is the last of 5 planes")
        let past = errorText(try await host.call(tool: "set_z", arguments: ["z": 5]))
        XCTAssertTrue(past.contains("between 0 and 4"), past)
        await expectInvalidParams { try await host.call(tool: "set_z", arguments: ["z": -1]) }
        await expectInvalidParams { try await host.call(tool: "set_z", arguments: ["z": "two"]) }
        await expectInvalidParams { try await host.call(tool: "set_z", arguments: [:]) }
        await expectInvalidParams { try await host.call(tool: "set_z", arguments: ["z": 1, "slice": 2]) }
    }

    @MainActor
    func testSetProjection() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let r = try await host.call(tool: "set_projection", arguments: ["mode": "max"])
        XCTAssertFalse(r.isError)
        XCTAssertEqual(try viewer.document().projection, .max)
        XCTAssertEqual(try json(r, 1)["projection"], "max")
        await expectInvalidParams { try await host.call(tool: "set_projection", arguments: ["mode": "mean"]) }
        _ = try await host.call(tool: "select_series", arguments: ["series": 1])
        let single = errorText(try await host.call(tool: "set_projection", arguments: ["mode": "max"]))
        XCTAssertTrue(single.contains("single Z plane"), single)
    }

    @MainActor
    func testAutoContrastAll() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let r = try await host.call(tool: "auto_contrast", arguments: [:])
        XCTAssertFalse(r.isError, texts(r).joined())
        let doc = try viewer.document()
        // Every channel was stretched: the synthetic ramp never reaches 0…255 in full on one plane.
        let file = doc.file
        for c in 0..<2 {
            let expected = try file.autoContrast(series: 0, channel: c, z: doc.z)
            XCTAssertEqual(doc.currentSettings[c].min, expected.min)
            XCTAssertEqual(doc.currentSettings[c].max, expected.max)
        }
        XCTAssertEqual(try json(r, 1)["channels"]?[0]?["max"], .int(doc.currentSettings[0].max))

        let one = try await host.call(tool: "auto_contrast", arguments: ["channel": 1, "low_pct": 5, "high_pct": 95])
        XCTAssertFalse(one.isError)
        let expected = try file.autoContrast(series: 0, channel: 1, z: doc.z, lowPercentile: 5, highPercentile: 95)
        XCTAssertEqual(doc.currentSettings[1].min, expected.min)
        await expectInvalidParams { try await host.call(tool: "auto_contrast", arguments: ["low_pct": 50, "high_pct": 10]) }
        await expectInvalidParams { try await host.call(tool: "auto_contrast", arguments: ["channel": "some"]) }
    }

    @MainActor
    func testStateChangingToolsReturnState() async throws {
        let (host, _) = makeHost()
        let opened = try await openSample(host)
        let calls: [(String, JSONValue)] = [
            ("select_series", ["series": 0]),
            ("set_channel", ["channel": 0, "gamma": 2]),
            ("auto_contrast", ["channel": "all"]),
            ("set_z", ["z": 3]),
            ("set_projection", ["mode": "none"]),
        ]
        var results = [("open_file", opened)]
        for (tool, args) in calls {
            results.append((tool, try await host.call(tool: tool, arguments: args)))
        }
        for (tool, r) in results {
            XCTAssertFalse(r.isError, tool)
            XCTAssertEqual(r.content.count, 2, tool)
            let state = try json(r, 1)
            XCTAssertEqual(state["document"], 1, tool)
            XCTAssertNotNil(state["z"]?.intValue, tool)
            XCTAssertNotNil(state["channels"]?.arrayValue, tool)
            XCTAssertNotNil(state["projection"]?.stringValue, tool)
        }
        let last = try json(results.last!.1, 1)
        XCTAssertEqual(last["z"], 3)
        XCTAssertEqual(last["channels"]?[0]?["gamma"]?.doubleValue, 2)
    }

    // MARK: - Histogram

    @MainActor
    func testHistogramIs256BinsAndFollowsProjection() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let doc = try viewer.document()
        let plane = try json(try await host.call(tool: "get_histogram", arguments: ["channel": 1]), 0)
        let bins = try XCTUnwrap(plane["bins"]?.arrayValue?.compactMap(\.intValue))
        XCTAssertEqual(bins.count, 256)
        XCTAssertEqual(bins, try doc.file.histogram(series: 0, channel: 1, z: doc.z))
        XCTAssertEqual(plane["projection"], "none")

        _ = try await host.call(tool: "set_projection", arguments: ["mode": "max"])
        let mip = try json(try await host.call(tool: "get_histogram", arguments: ["channel": 1]), 0)
        XCTAssertEqual(mip["projection"], "max")
        XCTAssertEqual(mip["bins"]?.arrayValue?.compactMap(\.intValue),
                       try Histograms.maxProjection(doc.file, series: 0, channel: 1))
        let missing = errorText(try await host.call(tool: "get_histogram", arguments: ["channel": 2]))
        XCTAssertTrue(missing.contains("Channel 2 doesn't exist"), missing)
    }

    // MARK: - Snapshot

    @MainActor
    func testSnapshotIsPNG() async throws {
        try requireMetal()
        let (host, _) = makeHost()
        _ = try await openSample(host)
        let r = try await host.call(tool: "get_snapshot", arguments: [:])
        XCTAssertFalse(r.isError, texts(r).joined())
        let png = try pngData(r)
        XCTAssertEqual(Array(png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let (w, h) = try pngSize(png)
        XCTAssertEqual(w, 64)
        XCTAssertEqual(h, 48)
    }

    @MainActor
    func testSnapshotFallsBackWithoutBridge() async throws {
        try requireMetal()
        // No bridge: the whole plane, downscaled to max_px.
        let (plain, _) = makeHost()
        _ = try await openSample(plain)
        let fallback = try await plain.call(tool: "get_snapshot", arguments: ["max_px": 64])
        XCTAssertEqual(try pngSize(try pngData(fallback)).0, 64)
        XCTAssertTrue(texts(fallback).joined().contains("Whole plane"))

        // A bridge without a window for the document (nil): the same fallback.
        let empty = FakeBridge()
        let (hostA, _) = makeHost(bridge: empty)
        _ = try await openSample(hostA, url: try sampleFile(name: "a.lif"))
        let a = try await hostA.call(tool: "get_snapshot", arguments: ["max_px": 100])
        XCTAssertFalse(a.isError)
        XCTAssertEqual(try pngSize(try pngData(a)).0, 64, "64 px wide plane fits in 100")
        XCTAssertEqual(empty.snapshotRequests.map { $0.1 }, [100])

        // A bridge with a window: its viewport image, downscaled to max_px.
        let windowed = FakeBridge(viewport: try solidImage(width: 400, height: 200))
        let (hostB, _) = makeHost(bridge: windowed)
        _ = try await openSample(hostB, url: try sampleFile(name: "b.lif"))
        let b = try await hostB.call(tool: "get_snapshot", arguments: ["max_px": 200])
        let (w, h) = try pngSize(try pngData(b))
        XCTAssertEqual(w, 200)
        XCTAssertEqual(h, 100)
        XCTAssertTrue(texts(b).joined().contains("Viewport"))
        await expectInvalidParams { try await hostB.call(tool: "get_snapshot", arguments: ["max_px": 10]) }
    }

    // MARK: - Export

    @MainActor
    func testExportWritesJPEG() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("big.lif")
        try SyntheticLIFFile.write([S(name: "Big", width: 256, height: 256, channels: 2, depth: 3, luts: ["Green", "Red"])],
                                   to: url)
        let (host, _) = makeHost()
        _ = try await openSample(host, url: url)
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let r = try await host.call(tool: "export_image", arguments: ["path": .string(out.path)])
        XCTAssertFalse(r.isError, texts(r).joined())
        let result = try json(r, 1)
        let files = try XCTUnwrap(result["files"]?.arrayValue?.compactMap(\.stringValue))
        XCTAssertEqual(files.count, 1)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: files[0])[.size] as? Int)
        XCTAssertGreaterThan(size, 1024)
        XCTAssertEqual(result["bytes"], .int(size))
        XCTAssertEqual(URL(fileURLWithPath: files[0]).lastPathComponent, "Big_z2.jpg")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: files[0]) as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")

        // A file path: exactly that name; separate channels get _Ch1, _Ch2; PNG at 2×.
        let file = out.appendingPathComponent("figure.png")
        let png = try await host.call(tool: "export_image",
                                      arguments: ["path": .string(file.path), "format": "png", "scale": 2,
                                                  "channels": "separate"])
        XCTAssertFalse(png.isError, texts(png).joined())
        XCTAssertEqual(try json(png, 1)["files"]?.arrayValue?.compactMap(\.stringValue).map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["figure_Ch1.png", "figure_Ch2.png"])

        // if_exists: add_number, then skip.
        let again = try json(try await host.call(tool: "export_image", arguments: ["path": .string(out.path)]), 1)
        XCTAssertEqual(again["files"]?[0]?.stringValue.map { URL(fileURLWithPath: $0).lastPathComponent }, "Big_z2 2.jpg")
        let skipped = try json(try await host.call(tool: "export_image",
                                                   arguments: ["path": .string(out.path), "if_exists": "skip"]), 1)
        XCTAssertEqual(skipped["files"], [])
        XCTAssertEqual(skipped["skipped"], 1)
    }

    @MainActor
    func testExportToUnwritableDirIsError() async throws {
        let (host, _) = makeHost()
        _ = try await openSample(host)
        _ = try await host.call(tool: "set_z", arguments: ["z": 1])
        let before = try await state(host)
        let text = errorText(try await host.call(tool: "export_image", arguments: ["path": "/nonexistent/x.jpg"]))
        XCTAssertTrue(text.contains("/nonexistent"), text)
        XCTAssertTrue(text.contains("doesn't exist"), text)
        let missingFolder = errorText(try await host.call(tool: "export_image", arguments: ["path": "/nonexistent/"]))
        XCTAssertTrue(missingFolder.contains("doesn't exist"), missingFolder)
        let after = try await state(host)
        XCTAssertEqual(before, after, "app state unchanged")

        // A read-only folder.
        let locked = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let denied = errorText(try await host.call(tool: "export_image", arguments: ["path": .string(locked.path)]))
        XCTAssertTrue(denied.contains("can't write"), denied)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: locked.path), [])
    }

    @MainActor
    func testExportArgumentChecks() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let mismatch = errorText(try await host.call(tool: "export_image",
                                                     arguments: ["path": .string(dir.appendingPathComponent("x.png").path)]))
        XCTAssertTrue(mismatch.contains("doesn't match format \"jpeg\""), mismatch)
        let relative = errorText(try await host.call(tool: "export_image", arguments: ["path": "out/x.jpg"]))
        XCTAssertTrue(relative.contains("absolute path"), relative)
        await expectInvalidParams { try await host.call(tool: "export_image", arguments: ["path": .string(self.dir.path), "format": "gif"]) }
        await expectInvalidParams { try await host.call(tool: "export_image", arguments: ["path": .string(self.dir.path), "scale": 3]) }
        await expectInvalidParams { try await host.call(tool: "export_image", arguments: [:]) }

        let doc = try viewer.document()
        doc.setProjection(.max)
        let raw = errorText(try await host.call(tool: "export_image",
                                                arguments: ["path": .string(dir.path), "format": "tiff_raw"]))
        XCTAssertTrue(raw.contains("per Z plane"), raw)
        doc.setProjection(.none)
        try doc.setChannel(0, visible: false)
        try doc.setChannel(1, visible: false)
        let hidden = errorText(try await host.call(tool: "export_image", arguments: ["path": .string(dir.path)]))
        XCTAssertTrue(hidden.contains("Every channel is hidden"), hidden)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".") }, [],
                       "no staging folder left behind")
    }

    @MainActor
    func testExportMatchesUIPath() async throws {
        try requireMetal()
        let template = NamingTemplate(pattern: "{series}-{mode}_{date}")
        let settings = FakeExportSettings(template: template, defaultFolder: dir.appendingPathComponent("Default"))
        let (host, viewer) = makeHost(exportSettings: settings)
        _ = try await openSample(host)
        _ = try await host.call(tool: "set_z", arguments: ["z": 3])
        let out = dir.appendingPathComponent("ui-path")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let doc = try viewer.document()
        let date = Date()
        // What the export sheet names this view (ExportController uses the same function and snapshot).
        let expected = ExportPlacement.names(for: doc.exportSnapshot(), template: template, separate: true,
                                             date: date, fileExtension: "jpg")
        XCTAssertEqual(expected.first?.hasPrefix("Stack-z4_"), true, "\(expected)")

        let r = try await host.call(tool: "export_image", arguments: ["path": .string(out.path), "channels": "separate"])
        XCTAssertFalse(r.isError, texts(r).joined())
        let names = try XCTUnwrap(try json(r, 1)["files"]?.arrayValue?.compactMap(\.stringValue))
            .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        XCTAssertEqual(names, expected)
        // The folder is recorded as a UI export records it (resolved paths).
        XCTAssertEqual(settings.noted, [ResolvedFolders(folder: FolderPath.resolved(out.path),
                                                        defaultFolder: FolderPath.resolved(settings.defaultFolder.path))])
        // Without settings, the default template.
        let (plain, _) = makeHost()
        _ = try await openSample(plain, url: try sampleFile(name: "plain.lif"))
        let p = try await plain.call(tool: "export_image", arguments: ["path": .string(out.path)])
        XCTAssertEqual(try json(p, 1)["files"]?[0]?.stringValue.map { URL(fileURLWithPath: $0).lastPathComponent },
                       "Stack_z3.jpg")
    }

    // MARK: - Metadata and resources

    @MainActor
    func testMetadataAndResources() async throws {
        let (host, _) = makeHost()
        _ = try await openSample(host)
        let meta = try json(try await host.call(tool: "get_metadata", arguments: ["series": 1]), 0)
        XCTAssertEqual(meta["name"], "Plane")
        XCTAssertEqual(meta["depth"], 1)
        XCTAssertNotNil(meta["pixel_size_um"]?["x"]?.doubleValue)
        XCTAssertEqual(meta["z_step_um"], .null)
        XCTAssertNotNil(meta["lasers"]?.arrayValue)
        let current = try json(try await host.call(tool: "get_metadata", arguments: [:]), 0)
        XCTAssertEqual(current["series"], 0)
        let missing = errorText(try await host.call(tool: "get_metadata", arguments: ["series": 4]))
        XCTAssertTrue(missing.contains("Series 4 doesn't exist"), missing)

        let resources = await host.listResources()
        XCTAssertEqual(resources.map(\.uri), ["lif://1/0/metadata", "lif://1/1/metadata"])
        XCTAssertTrue(resources.allSatisfy { $0.mimeType == "application/json" })
        let text = try await host.readResource(uri: "lif://1/1/metadata")
        XCTAssertEqual(try JSONValue(parsing: Data(text.utf8))["name"], "Plane")
        for bad in ["lif://1/9/metadata", "lif://7/0/metadata", "lif://x/0/metadata", "file:///etc/passwd"] {
            do {
                _ = try await host.readResource(uri: bad)
                XCTFail("expected resource not found for \(bad)")
            } catch let e as MCPError {
                XCTAssertEqual(e.code, -32002, bad)
            }
        }
    }

    // MARK: - Error wording

    @MainActor
    func testErrorsAreReadableSentences() async throws {
        let (host, _) = makeHost()
        var messages: [String] = []
        messages.append(errorText(try await host.call(tool: "get_state", arguments: [:])))
        let fake = dir.appendingPathComponent("fake.lif")
        try Data("nope".utf8).write(to: fake)
        messages.append(errorText(try await host.call(tool: "open_file", arguments: ["path": .string(fake.path)])))
        messages.append(errorText(try await host.call(tool: "open_file", arguments: ["path": "/nonexistent/a.lif"])))
        let broken = dir.appendingPathComponent("broken.lif")
        try SyntheticLIFFile.write([
            S(name: "Good", width: 16, height: 16, channels: 1, depth: 1),
            S(name: "Bad", width: 16, height: 16, channels: 1, depth: 2, missingBlock: true),
        ], to: broken)
        _ = try await openSample(host, url: broken)
        messages.append(errorText(try await host.call(tool: "set_z", arguments: ["z": 1])))
        messages.append(errorText(try await host.call(tool: "select_series", arguments: ["series": 1])))
        messages.append(errorText(try await host.call(tool: "select_series", arguments: ["series": 8])))
        messages.append(errorText(try await host.call(tool: "set_channel", arguments: ["channel": 3, "visible": true])))
        messages.append(errorText(try await host.call(tool: "set_projection", arguments: ["mode": "max"])))
        messages.append(errorText(try await host.call(tool: "get_state", arguments: ["document": 42])))
        messages.append(errorText(try await host.call(tool: "export_image", arguments: ["path": "/nonexistent/x.jpg"])))
        messages.append(errorText(try await host.call(tool: "get_histogram", arguments: ["channel": 3])))
        for m in messages {
            for internalName in ["LIFError", "outOfRange(", "ViewerError", "ToolFailure", "CocoaError", "NSError",
                             "Optional(", "DocumentID(", "Error Domain", "notALIF", "missingBlock("] {
                XCTAssertFalse(m.contains(internalName), "\"\(m)\" contains \(internalName)")
            }
            XCTAssertTrue(m.first?.isUppercase == true || m.first == "z" || m.hasPrefix("/"), "\"\(m)\" starts like a sentence")
            XCTAssertTrue(m.hasSuffix("."), "\"\(m)\" ends with a full stop")
        }
        XCTAssertEqual(ToolErrorText.sentence(for: LIFError.outOfRange("z 9 not in 0..<1")),
                       "The requested image isn't in this file.")
        XCTAssertEqual(ToolErrorText.sentence(for: LIFRenderError.pipelineFailed("x")),
                       "The graphics processor couldn't draw this image.")
    }

    // MARK: - Fix round 1

    @MainActor
    func testZoomComesFromTheWindowOrIsNull() async throws {
        let (plain, _) = makeHost()
        _ = try await openSample(plain)
        let noBridge = try await state(plain)
        XCTAssertEqual(noBridge["zoom"], .null, "no bridge: no made-up zoom")

        let bridge = FakeBridge()
        let (host, _) = makeHost(bridge: bridge)
        _ = try await openSample(host, url: try sampleFile(name: "z.lif"))
        let noWindow = try await state(host)
        XCTAssertEqual(noWindow["zoom"], .null, "no window")
        bridge.zoom = 2.5
        let windowed = try await state(host)
        XCTAssertEqual(windowed["zoom"], 2.5)
        let changed = try await host.call(tool: "set_z", arguments: ["z": 1])
        XCTAssertEqual(try json(changed, 1)["zoom"], 2.5)
        XCTAssertTrue(ToolCatalog.getState.description.contains("null"))
        XCTAssertTrue(ToolCatalog.selectSeries.description.contains("already shown changes nothing"))
    }

    @MainActor
    func testWholePlaneSnapshotIsRenderedSmallAndHugePlanesAreRefused() async throws {
        try requireMetal()
        let big = dir.appendingPathComponent("square.lif")
        try SyntheticLIFFile.write([S(name: "Square", width: 512, height: 256, channels: 2, depth: 2)], to: big)
        let (host, viewer) = makeHost()
        _ = try await openSample(host, url: big)
        let r = try await host.call(tool: "get_snapshot", arguments: ["max_px": 64])
        XCTAssertFalse(r.isError, texts(r).joined())
        let (w, h) = try pngSize(try pngData(r))
        XCTAssertEqual(w, 64)
        XCTAssertEqual(h, 32)
        let preview = try await viewer.document().renderPreview(maxPixels: 64)
        XCTAssertEqual(preview.image.width, 64, "composited at the snapshot size, not at 512 px")
        XCTAssertEqual(preview.image.height, 32)

        let huge = dir.appendingPathComponent("huge.lif")
        try SyntheticLIFFile.write([S(name: "Strip", width: 16_385, height: 2, channels: 1, depth: 1)], to: huge)
        _ = try await openSample(host, url: huge)
        let refused = errorText(try await host.call(tool: "get_snapshot", arguments: [:]))
        XCTAssertEqual(refused, "This image is too large to show (16385 × 2; the limit is 16384 px per side).")
    }

    @MainActor
    func testExportReplaceOverwritesInPlace() async throws {
        try requireMetal()
        let (host, _) = makeHost()
        _ = try await openSample(host)
        let out = dir.appendingPathComponent("replace")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let target = out.appendingPathComponent("fig.png")
        let first = try await host.call(tool: "export_image", arguments: ["path": .string(target.path), "format": "png"])
        XCTAssertFalse(first.isError, texts(first).joined())
        let before = try Data(contentsOf: target)
        _ = try await host.call(tool: "set_channel", arguments: ["channel": 0, "visible": false])
        let second = try await host.call(tool: "export_image",
                                         arguments: ["path": .string(target.path), "format": "png", "if_exists": "replace"])
        XCTAssertFalse(second.isError, texts(second).joined())
        XCTAssertEqual(try json(second, 1)["files"]?.arrayValue?.compactMap(\.stringValue).map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["fig.png"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).filter { !$0.hasPrefix(".") }, ["fig.png"])
        XCTAssertNotEqual(try Data(contentsOf: target), before, "the new content replaced the old file")
    }

    @MainActor
    func testCancellingAnExportLeavesNoFiles() async throws {
        try requireMetal()
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let out = dir.appendingPathComponent("cancel")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let (entered, signal) = AsyncStream.makeStream(of: Void.self)
        let doc = try viewer.document()
        doc.exportWriteHook = {
            signal.yield()
            try? await Task.sleep(nanoseconds: 10_000_000_000)   // until cancelled
        }
        let path = out.path
        let task = Task { try await host.call(tool: "export_image", arguments: ["path": .string(path), "channels": "separate"]) }
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()   // the export is in its writing phase
        task.cancel()
        let result = try await task.value
        XCTAssertTrue(result.isError)
        XCTAssertTrue(texts(result).joined().contains("cancelled"), texts(result).joined())
        // Nothing placed; the staging folder is removed shortly after (detached).
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !(try FileManager.default.contentsOfDirectory(atPath: path).isEmpty) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path), [])
    }

    @MainActor
    func testFileModeNamesFitAndPathErrorsAreAccurate() async throws {
        let long = String(repeating: "a", count: 300)
        let names = ViewerMCPHost.fileNames(stem: long, suffixes: ["_Ch1", "_Ch2"], fileExtension: "jpg")
        XCTAssertTrue(names.allSatisfy { $0.utf8.count + 4 == 255 }, "\(names.map(\.utf8.count))")
        XCTAssertEqual(names.map { String($0.suffix(4)) }, ["_Ch1", "_Ch2"])
        XCTAssertEqual(ViewerMCPHost.fileNames(stem: "a/b", suffixes: [""], fileExtension: "png"), ["a-b"])

        let (host, _) = makeHost()
        _ = try await openSample(host)
        let plain = dir.appendingPathComponent("README")
        try Data("x".utf8).write(to: plain)
        let text = errorText(try await host.call(tool: "export_image", arguments: ["path": .string(plain.path)]))
        XCTAssertTrue(text.contains("existing file without an extension"), text)
        XCTAssertFalse(text.contains("folder \(plain.path) doesn't exist"), text)

        let tooLong = NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        XCTAssertEqual(ToolErrorText.sentence(for: tooLong),
                       "The file name or path is too long for the disk. Use a shorter name or a folder closer to the top.")
        let wrapped = CocoaError(.fileWriteInvalidFileName, userInfo: [NSUnderlyingErrorKey: tooLong])
        XCTAssertTrue(ToolErrorText.sentence(for: wrapped).hasPrefix("The file name or path is too long"))
    }

    // MARK: - End to end over HTTP

    @MainActor
    func testModernToolsCallOverHTTPChangesTheDocument() async throws {
        let (host, viewer) = makeHost()
        _ = try await openSample(host)
        let doc = try viewer.document()
        XCTAssertEqual(doc.z, 2)
        let http = HTTPServer(port: 0, server: MCPServer(host: host, version: "1.0"))
        try await http.start()
        defer { http.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(http.boundPort)/mcp"))

        let version = "2026-07-28"
        let body = JSONValue.object([
            "jsonrpc": "2.0",
            "id": 7,
            "method": "tools/call",
            "params": [
                "name": "set_z",
                "arguments": ["z": 3],
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": .string(version),
                    "io.modelcontextprotocol/clientInfo": ["name": "test", "version": "1"],
                    "io.modelcontextprotocol/clientCapabilities": [:],
                ],
            ],
        ]).serialized()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue("tools/call", forHTTPHeaderField: "Mcp-Method")
        request.setValue("set_z", forHTTPHeaderField: "Mcp-Name")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let json = try JSONValue(parsing: data)
        XCTAssertEqual(json["id"], 7)
        XCTAssertEqual(json["result"]?["isError"], false, "\(json)")
        XCTAssertEqual(json["result"]?["resultType"], "complete")
        let stateText = try XCTUnwrap(json["result"]?["content"]?[1]?["text"]?.stringValue)
        XCTAssertEqual(try JSONValue(parsing: Data(stateText.utf8))["z"], 3)
        XCTAssertEqual(doc.z, 3, "the document (and so the window) changed")

        // tools/list over the same endpoint lists the 25 tools.
        var list = request
        list.httpBody = JSONValue.object([
            "jsonrpc": "2.0", "id": 8, "method": "tools/list",
            "params": ["_meta": [
                "io.modelcontextprotocol/protocolVersion": .string(version),
                "io.modelcontextprotocol/clientInfo": ["name": "test", "version": "1"],
                "io.modelcontextprotocol/clientCapabilities": [:],
            ]],
        ]).serialized()
        list.setValue("tools/list", forHTTPHeaderField: "Mcp-Method")
        list.setValue(nil, forHTTPHeaderField: "Mcp-Name")
        let (listData, _) = try await session.data(for: list)
        let names = try JSONValue(parsing: listData)["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        XCTAssertEqual(names, Self.specNames)
    }
}
