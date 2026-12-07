import XCTest
import Metal
import LIFKit
import LIFRender
@testable import OdakCore

/// Task 8 review carry-overs (latest-wins by identity, `lastRenderError`, synchronous flush on close) and
/// the sidebar's series grouping.
final class RenderLoopAndGroupingTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ name: String, width: Int = 64, height: Int = 64, channels: Int = 2, depth: Int = 4) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "A", width: width, height: height, channels: channels, depth: depth,
                                    luts: ["Green", "Red", "Blue"]),
        ], to: url)
        return url
    }

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available on this machine; rendering tests need a GPU.")
        }
    }

    // MARK: (a) superseded by identity

    @MainActor
    func testSupersededRequestReturnsNilAndIsNotAnError() async throws {
        try requireMetal()
        let doc = try await ViewerState(renderService: RenderService())
            .open(url: try file("supersede.lif", width: 1024, height: 1024, channels: 3))
        // Both tasks run on the main actor in FIFO order: `first` suspends inside the render, then `second`
        // replaces it as the document's latest request before `first` can resume.
        let first = Task { @MainActor in await doc.requestRender() }
        try doc.setZ(0)
        let second = Task { @MainActor in await doc.requestRender() }
        let a = await first.value
        let b = await second.value
        XCTAssertNil(a, "a request replaced by a newer one is superseded")
        XCTAssertEqual(b?.revision, doc.revision)
        XCTAssertNil(doc.lastRenderError, "superseding is not a failure")
    }

    // MARK: (b) failure vs supersede

    @MainActor
    func testGenuineFailureSetsLastRenderErrorAndSuccessClearsIt() async throws {
        try requireMetal()
        let doc = try await ViewerState(renderService: RenderService()).open(url: try file("failure.lif"))
        XCTAssertNil(doc.lastRenderError)
        let failed = await doc.requestRender(scale: 3)   // scale must be 1 or 2: a genuine error
        XCTAssertNil(failed)
        let message = try XCTUnwrap(doc.lastRenderError)
        XCTAssertTrue(message.contains("outOfRange"), message)

        let cancelled = Task { @MainActor in await doc.requestRender() }
        cancelled.cancel()
        _ = await cancelled.value
        XCTAssertEqual(doc.lastRenderError, message, "a cancelled request leaves the last error alone")

        let ok = await doc.requestRender()
        XCTAssertNotNil(ok)
        XCTAssertNil(doc.lastRenderError, "a successful render clears the error")
    }

    // MARK: (c) close flushes synchronously

    @MainActor
    func testCloseWritesPendingSidecarBeforeItsFirstSuspension() async throws {
        let url = try file("close.lif")
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: url)
        try doc.setChannel(1, gamma: 2.5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Sidecar.url(for: url).path), "still debounced")

        let closing = Task { @MainActor in await state.close(doc.id) }
        // One yield lets `close` run on the main actor up to its first `await` (the cache eviction).
        await Task.yield()
        XCTAssertTrue(state.documents.isEmpty)
        XCTAssertEqual(Sidecar.load(for: url, series: doc.file.series)?[0]?[1].gamma, 2.5,
                       "the pending save is written synchronously by close")
        await closing.value
    }

    // MARK: Series grouping

    func testPrefixStripsTrailingNumberOnly() {
        XCTAssertEqual(SeriesGrouping.prefix(of: "rfp gfp lc3"), "rfp gfp lc3")
        XCTAssertEqual(SeriesGrouping.prefix(of: "rfp gfp lc3 1"), "rfp gfp lc3")
        XCTAssertEqual(SeriesGrouping.prefix(of: "rfp gfp lc3  12 "), "rfp gfp lc3")
        XCTAssertEqual(SeriesGrouping.prefix(of: "Position_07"), "Position")
        XCTAssertEqual(SeriesGrouping.prefix(of: "Series003"), "Series")
        XCTAssertEqual(SeriesGrouping.prefix(of: "LLC2 ki67 map3"), "LLC2 ki67 map3")
        XCTAssertEqual(SeriesGrouping.prefix(of: "map12"), "map12", "two glued digits are part of the word")
        XCTAssertEqual(SeriesGrouping.prefix(of: "wt a549"), "wt a549", "a glued number without a leading zero stays")
        XCTAssertEqual(SeriesGrouping.prefix(of: "42"), "42")
        XCTAssertEqual(SeriesGrouping.prefix(of: ""), "")
    }

    func testGroupsKeepFileOrderAndIgnoreCase() {
        let names = ["rfp gfp lc3", "rfp gfp lc3 1", "LLC2 ki67 map3", "rfp gfp lc3 2", "llc2 KI67 map3 1", "wt a549"]
        let groups = SeriesGrouping.groups(for: names)
        XCTAssertEqual(groups, [
            SeriesGroup(name: "rfp gfp lc3", members: [0, 1, 3]),
            SeriesGroup(name: "LLC2 ki67 map3", members: [2, 4]),
            SeriesGroup(name: "wt a549", members: [5]),
        ])
        let filtered = SeriesGrouping.groups(for: [(index: 3, name: "rfp gfp lc3 2"), (index: 5, name: "wt a549")])
        XCTAssertEqual(filtered.map(\.members), [[3], [5]])
    }
}
