import XCTest
import CoreGraphics
import ImageIO
import Metal
import LIFKit
import LIFMCP
import LIFRender
import OdakCore
@testable import OdakUI

/// The UI side of the MCP tools (Task 11): `AppUIBridge` and MCP exports through the sheet's path.
final class MCPUIBridgeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-11-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func sample(_ name: String = "a.lif") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write([SyntheticLIFFile.Series(name: "A", width: 64, height: 48, channels: 2, depth: 5)],
                                   to: url)
        return url
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func texts(_ r: ToolResult) -> [String] {
        r.content.compactMap { c -> String? in if case .text(let s) = c { return s }; return nil }
    }

    @MainActor
    func testAgentOpenedDocumentIsAdoptedByItsWindow() async throws {
        var routed: [URL] = []
        let bridge = AppUIBridge(route: { routed += $0 })
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let host = ViewerMCPHost(viewer: viewer, bridge: bridge)
        let url = try sample()
        let r = try await host.call(tool: "open_file", arguments: ["path": .string(url.path)])
        XCTAssertFalse(r.isError, texts(r).joined())
        XCTAssertEqual(routed.map(\.standardizedFileURL), [url.standardizedFileURL], "a window is requested")
        XCTAssertEqual(viewer.documents.count, 1)

        // The window that receives the URL adopts the open document instead of opening the file again.
        let window = WindowModel(viewer: viewer, recents: RecentFiles(defaults: try XCTUnwrap(UserDefaults(suiteName: "odak-11-\(UUID().uuidString)"))),
                                 bridge: bridge)
        await window.load(url)
        XCTAssertTrue(window.document === viewer.documents.first)
        XCTAssertEqual(viewer.documents.count, 1, "no second copy")
        XCTAssertNil(bridge.claim(url, in: viewer), "claimed once")

        // Registered: bringing it forward routes its URL again; a viewport without a size falls back (nil).
        bridge.bringToFront(document: window.document!.id)
        XCTAssertEqual(routed.count, 2)
        let shot = await bridge.viewportSnapshot(document: window.document!.id, maxPixels: 256)
        XCTAssertNil(shot, "no canvas image or view size yet")
        await window.close()
        bridge.bringToFront(document: DocumentID(raw: 1))
        XCTAssertEqual(routed.count, 2, "unregistered on close")
    }

    /// Task 12: an agent-opened document that no window claims within the claim timeout gets a new window;
    /// one that is claimed in time does not.
    @MainActor
    func testUnclaimedAgentDocumentGetsANewWindow() async throws {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let url = try sample()

        // Nothing claims it (the route request went nowhere): a new window is requested once.
        var routed: [URL] = []
        var opened: [URL] = []
        let bridge = AppUIBridge(route: { routed += $0 }, newWindow: { opened.append($0); return true },
                                 claimTimeout: .milliseconds(100))
        let doc = try await viewer.open(url: url)
        bridge.openWindow(for: doc)
        XCTAssertEqual(routed.count, 1)
        XCTAssertTrue(bridge.isUnclaimed(doc))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(opened.isEmpty, "not before the timeout")
        let fired = await waitUntil(timeout: 2) { opened.count == 1 }
        XCTAssertTrue(fired)
        XCTAssertEqual(opened, [url.standardizedFileURL])
        // The new window still adopts the waiting document instead of opening the file again.
        let claimed = bridge.claim(url, in: viewer)
        XCTAssertTrue(claimed === doc)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(opened.count, 1, "requested once")

        // Claimed in time: no extra window.
        var opened2: [URL] = []
        let bridge2 = AppUIBridge(route: { _ in }, newWindow: { opened2.append($0); return true },
                                  claimTimeout: .milliseconds(100))
        let url2 = try sample("b.lif")
        let doc2 = try await viewer.open(url: url2)
        bridge2.openWindow(for: doc2)
        XCTAssertTrue(bridge2.claim(url2, in: viewer) === doc2)
        XCTAssertFalse(bridge2.isUnclaimed(doc2))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(opened2.isEmpty)

        // The default without a custom handler retries through the route, and the production default
        // timeout is one second.
        XCTAssertEqual(AppUIBridge.defaultClaimTimeout, .seconds(1))
        var routed3: [URL] = []
        let bridge3 = AppUIBridge(route: { routed3 += $0 }, claimTimeout: .milliseconds(50))
        let doc3 = try await viewer.open(url: try sample("c.lif"))
        bridge3.openWindow(for: doc3)
        let retried = await waitUntil(timeout: 2) { routed3.count >= 2 }
        XCTAssertTrue(retried, "routed \(routed3.count) times")
    }

    /// Fix round 1: a document the agent closes while it waits for a window never gets one.
    @MainActor
    func testDocumentClosedWhileWaitingGetsNoWindow() async throws {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        var opened: [URL] = []
        let bridge = AppUIBridge(route: { _ in }, newWindow: { opened.append($0); return true },
                                 claimTimeout: .milliseconds(150))
        bridge.observe(viewer)
        let url = try sample()
        let doc = try await viewer.open(url: url)
        bridge.openWindow(for: doc)
        XCTAssertTrue(bridge.isWaiting(url))
        await viewer.close(doc.id)
        XCTAssertTrue(doc.isClosed)
        XCTAssertFalse(bridge.isWaiting(url), "closing removes the waiting entry")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(opened.isEmpty, "no window for a closed document")
        XCTAssertNil(bridge.claim(url, in: viewer))

        // Without the observer (a bridge that does not watch this viewer), the closed flag alone stops it.
        var opened2: [URL] = []
        let unobserved = AppUIBridge(route: { _ in }, newWindow: { opened2.append($0); return true },
                                     claimTimeout: .milliseconds(100))
        let doc2 = try await viewer.open(url: url)
        unobserved.openWindow(for: doc2)
        await viewer.close(doc2.id)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(opened2.isEmpty)
        XCTAssertFalse(unobserved.isWaiting(url), "the closed document is dropped at the check")
    }

    /// Fix round 1: no second window while the first one requested for the same file is still on its way;
    /// a request that never arrives may be repeated after `windowArrivalTimeout`.
    @MainActor
    func testCoordinatorSkipsAWindowThatIsOnItsWay() {
        let coordinator = OpenCoordinator()
        var opened: [URL] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        coordinator.openOverride = { opened.append($0) }
        coordinator.now = { clock }
        let url = URL(fileURLWithPath: "/tmp/a.lif")

        coordinator.open([url])   // no empty window: a new window is requested
        XCTAssertEqual(opened, [url])
        XCTAssertFalse(coordinator.openNewWindow(for: url), "the requested window is still coming")
        XCTAssertEqual(opened.count, 1)
        clock += 1.5
        XCTAssertFalse(coordinator.openNewWindow(for: url), "SwiftUI may take more than a second")
        clock += 5
        XCTAssertTrue(coordinator.openNewWindow(for: url), "a request that never arrived is repeated")
        XCTAssertEqual(opened.count, 2)

        // Once a window shows the file, a later fallback may open a window again.
        coordinator.registerFile(UUID(), url: url)
        XCTAssertTrue(coordinator.openNewWindow(for: url))
        XCTAssertEqual(opened.count, 3)
        // Another file is independent.
        XCTAssertTrue(coordinator.openNewWindow(for: URL(fileURLWithPath: "/tmp/b.lif")))
    }

    func testViewportSnapshotDrawsTheVisibleRegionAndScaleBar() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [1, 0, 0, 1])))
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
        let image = try XCTUnwrap(context.makeImage())
        let view = CGSize(width: 400, height: 400)
        let fit = ViewportTransform.fit(image: CGSize(width: 100, height: 50), in: view)
        let snapshot = ViewportSnapshot(image: image, viewSize: view, transform: fit, maxPixels: 200,
                                        scaleBarPixelSize: nil)
        XCTAssertEqual(snapshot.pixelsPerPoint, 0.5)
        let out = try XCTUnwrap(snapshot.render()).image
        XCTAssertEqual(out.width, 200)
        XCTAssertEqual(out.height, 200)
        // Fit: the image fills the width and is centred vertically, black above and below.
        let pixels = try rgba(out)
        func pixel(_ x: Int, _ yFromTop: Int) -> [UInt8] { Array(pixels[(yFromTop * 200 + x) * 4..<(yFromTop * 200 + x) * 4 + 3]) }
        let centre = pixel(100, 100)
        XCTAssertTrue(centre[0] > 230 && centre[1] < 50 && centre[2] < 50, "\(centre)")
        XCTAssertEqual(pixel(100, 10), [0, 0, 0])
        XCTAssertEqual(pixel(100, 190), [0, 0, 0])

        let withBar = ViewportSnapshot(image: image, viewSize: view, transform: fit, maxPixels: 200,
                                       scaleBarPixelSize: 0.5)
        let barred = try rgba(try XCTUnwrap(withBar.render()).image)
        XCTAssertNotEqual(barred, pixels, "the scale bar is drawn")
    }

    /// Review fix 1: `get_snapshot` right after a change waits for (or renders) the new revision, never the
    /// frame from before the change. Fix 2: `get_state.zoom` is the window's zoom.
    @MainActor
    func testSnapshotRightAfterAChangeShowsTheNewRevision() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device available.") }
        let suite = "odak-11-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppUIBridge.showScaleBarKey)
        let bridge = AppUIBridge(route: { _ in }, defaults: defaults)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let host = ViewerMCPHost(viewer: viewer, bridge: bridge)
        let window = WindowModel(viewer: viewer, recents: RecentFiles(defaults: defaults), bridge: bridge)
        let view = CGSize(width: 64, height: 48)
        window.viewport.setViewSize(view)
        await window.load(try sample())
        let deadline = Date().addingTimeInterval(5)
        while window.canvas.image == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let doc = try XCTUnwrap(window.document)
        let firstFrame = try XCTUnwrap(window.canvas.image)
        func composed(_ image: CGImage) throws -> [UInt8] {
            let snapshot = ViewportSnapshot(image: image, viewSize: view, transform: window.viewport.transform,
                                            maxPixels: 128, scaleBarPixelSize: nil)
            return try rgba(try XCTUnwrap(snapshot.render()).image)
        }
        let stale = try composed(firstFrame)

        let changed = try await host.call(tool: "set_z", arguments: ["z": 4])
        XCTAssertFalse(changed.isError)
        let r = try await host.call(tool: "get_snapshot", arguments: ["max_px": 128])   // immediately
        XCTAssertFalse(r.isError, texts(r).joined())
        let png = try XCTUnwrap(r.content.compactMap { c -> Data? in if case .image(let d) = c { return d }; return nil }.first)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let got = try rgba(try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        let fresh = try await doc.renderCurrent()
        XCTAssertEqual(got, try composed(fresh.image), "the snapshot shows z = 4")
        XCTAssertNotEqual(got, stale, "not the frame from before set_z")
        XCTAssertTrue(texts(r).joined().contains("Viewport"))

        let state = try await host.call(tool: "get_state", arguments: [:])
        let zoom = try JSONValue(parsing: Data(texts(state)[0].utf8))["zoom"]?.doubleValue
        XCTAssertEqual(zoom, Double(window.viewport.transform.scale))
        XCTAssertEqual(bridge.viewportZoom(document: doc.id), Double(window.viewport.transform.scale))
        await window.close()
        XCTAssertNil(bridge.viewportZoom(document: doc.id))
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try data.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: image.width, height: image.height,
                                                  bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return data
    }

    /// MCP `export_image` into a folder names files as the export sheet does and updates the recent folders.
    @MainActor
    func testMCPExportMatchesTheSheet() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device available.") }
        let suite = "odak-11-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        var prefs = store.defaultPreferences
        prefs.template = NamingTemplate(pattern: "{series} {mode} {date}")
        prefs.separateChannels = true
        store.defaultPreferences = prefs

        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: try sample())
        try doc.setZ(3)
        let ui = dir.appendingPathComponent("ui")
        let mcp = dir.appendingPathComponent("mcp")
        for folder in [ui, mcp] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

        let outcome = await ExportController(store: store).export(doc, preferences: prefs, destination: .folder(ui.path))
        XCTAssertEqual(outcome?.written.count, 2)
        let host = ViewerMCPHost(viewer: viewer, exportSettings: store)
        let r = try await host.call(tool: "export_image", arguments: ["path": .string(mcp.path), "channels": "separate"])
        XCTAssertFalse(r.isError, texts(r).joined())

        func names(_ folder: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
        }
        let written = try names(mcp)
        XCTAssertEqual(written, try names(ui))
        XCTAssertEqual(written.count, 2)
        XCTAssertTrue(written.first?.hasPrefix("A z4 ") == true, "\(written)")
        XCTAssertEqual(store.menu.recent, [DestinationMenuModel.resolved(mcp.path), DestinationMenuModel.resolved(ui.path)])
    }
}
