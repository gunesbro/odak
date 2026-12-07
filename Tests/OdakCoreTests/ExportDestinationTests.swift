import XCTest
import Metal
import LIFKit
import LIFRender
@testable import OdakCore

/// File-name templates, conflict policy, the sidecar switch and the GPU budget setter (Task 9b).
final class ExportDestinationTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-dest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private let date = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 6,
                                      hour: 12).date!

    // MARK: NamingTemplate

    func testTemplateExpansionAndSanitising() {
        let t = NamingTemplate(pattern: "{series}_{channel}")
        XCTAssertEqual(t.expand(series: "rfp gfp lc3 ", channel: "Ch1/DAPI", mode: "", date: date),
                       "rfp gfp lc3_Ch1-DAPI")
        XCTAssertEqual(NamingTemplate(pattern: "a:b/{series}").expand(series: "x\ty", channel: nil, mode: "", date: date),
                       "a-b-x-y")
        XCTAssertEqual(NamingTemplate(pattern: "{date} {series}").expand(series: "s", channel: nil, mode: "", date: date),
                       "2026-12-06 s")
        XCTAssertEqual(NamingTemplate(pattern: "{series}").expand(series: ".hidden", channel: nil, mode: "", date: date),
                       "_hidden")
        XCTAssertEqual(NamingTemplate(pattern: "{nope}_{series}").expand(series: "s", channel: nil, mode: "", date: date),
                       "{nope}_s")
    }

    func testModeTokenFollowsOwnerDecision2() {
        XCTAssertEqual(NamingTemplate.mode(maxProjection: true, z: 2, depth: 5), "MIP")
        XCTAssertEqual(NamingTemplate.mode(maxProjection: false, z: 2, depth: 5), "z3")
        XCTAssertEqual(NamingTemplate.mode(maxProjection: false, z: 2, depth: 12), "z03")
        XCTAssertEqual(NamingTemplate.mode(maxProjection: false, z: 99, depth: 120), "z100")
        XCTAssertEqual(NamingTemplate.mode(maxProjection: false, z: 0, depth: 1), "")
    }

    func testEmptyTokensCollapseAdjacentSeparators() {
        let t = NamingTemplate()   // {series}_{mode}
        XCTAssertEqual(t.expand(series: "rfp gfp lc3", channel: nil, mode: "MIP", date: date), "rfp gfp lc3_MIP")
        XCTAssertEqual(t.expand(series: "rfp gfp lc3", channel: nil, mode: "", date: date), "rfp gfp lc3")
        let three = NamingTemplate(pattern: "{series}_{channel}_{mode}")
        XCTAssertEqual(three.expand(series: "s", channel: nil, mode: "z03", date: date), "s_z03")
        XCTAssertEqual(three.expand(series: "s", channel: nil, mode: "", date: date), "s")
        XCTAssertEqual(NamingTemplate(pattern: "{mode}-{series}").expand(series: "s", channel: nil, mode: "", date: date),
                       "s")
        XCTAssertEqual(NamingTemplate(pattern: "{mode}").expand(series: "s", channel: nil, mode: "", date: date),
                       "export")
    }

    // MARK: ConflictPolicy

    func testConflictAddNumber() throws {
        let a = dir.appendingPathComponent("a.jpg")
        XCTAssertEqual(resolveConflict(a, policy: .addNumber), a, "free name stays")
        try Data([1]).write(to: a)
        XCTAssertEqual(resolveConflict(a, policy: .addNumber)?.lastPathComponent, "a 2.jpg")
        try Data([1]).write(to: dir.appendingPathComponent("a 2.jpg"))
        XCTAssertEqual(resolveConflict(a, policy: .addNumber)?.lastPathComponent, "a 3.jpg")
    }

    func testConflictReplaceAndSkip() throws {
        let a = dir.appendingPathComponent("a.jpg")
        XCTAssertEqual(resolveConflict(a, policy: .skip), a)
        try Data([1]).write(to: a)
        XCTAssertEqual(resolveConflict(a, policy: .replace), a)
        XCTAssertNil(resolveConflict(a, policy: .skip))
    }

    // MARK: Sidecar switch

    @MainActor
    func testSidecarDisabledWritesNothing() async throws {
        let url = dir.appendingPathComponent("off.lif")
        try SyntheticLIFFile.write([SyntheticLIFFile.Series(name: "A", width: 8, height: 8, channels: 2, depth: 1)],
                                   to: url)
        let sidecar = Sidecar.url(for: url)

        // A saved sidecar from an earlier session (switch on).
        let first = ViewerState(renderService: RenderService())
        let saver = try await first.open(url: url)
        try saver.setChannel(0, gamma: 2.5)
        await saver.flushSidecar()
        await first.close(saver.id)
        let saved = try Data(contentsOf: sidecar)

        // Opened with the switch off: the sidecar is not read and edits are not written.
        let state = ViewerState(renderService: RenderService())
        state.sidecarEnabled = false
        let doc = try await state.open(url: url)
        XCTAssertFalse(doc.sidecarEnabled)
        XCTAssertEqual(doc.currentSettings[0].gamma, 1, "not read")
        try doc.setChannel(0, gamma: 2)
        await doc.flushSidecar()
        try await Task.sleep(nanoseconds: 700_000_000)   // past the 500 ms debounce
        XCTAssertEqual(try Data(contentsOf: sidecar), saved)

        // Turning the switch back on does not affect this document: its edits never replace the saved file.
        state.sidecarEnabled = true
        XCTAssertFalse(doc.sidecarEnabled)
        try doc.setChannel(0, gamma: 3)
        await doc.flushSidecar()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(try Data(contentsOf: sidecar), saved, "the saved sidecar's bytes are unchanged")
        await state.close(doc.id)
        XCTAssertEqual(try Data(contentsOf: sidecar), saved, "closing does not write either")

        // Files opened after the switch is on read it again.
        let reopened = try await state.open(url: url)
        XCTAssertTrue(reopened.sidecarEnabled)
        XCTAssertEqual(reopened.currentSettings[0].gamma, 2.5)
    }

    // MARK: GPU budget

    func testByteCostLRUSetBudgetTrims() {
        var lru = ByteCostLRU<String, Int>(budget: 12)
        lru.insert(1, cost: 4, for: "a")
        lru.insert(2, cost: 4, for: "b")
        lru.insert(3, cost: 4, for: "c")
        _ = lru.value(for: "a")
        lru.setBudget(8)
        XCTAssertEqual(lru.keys, ["a", "c"], "b was least recently used")
        XCTAssertEqual(lru.budget, 8)
        lru.setBudget(0)
        XCTAssertEqual(lru.count, 0)
        XCTAssertEqual(lru.totalCost, 0)
    }

    @MainActor
    func testSetTextureBudgetTrimsImmediately() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("needs a Metal device") }
        let url = dir.appendingPathComponent("budget.lif")
        try SyntheticLIFFile.write([SyntheticLIFFile.Series(name: "B", width: 16, height: 16, channels: 1, depth: 4)],
                                   to: url)
        let service = RenderService(textureBudgetBytes: 4096)
        let doc = try await ViewerState(renderService: service).open(url: url)
        for z in 0..<4 {
            try doc.setZ(z)
            _ = try await doc.renderCurrent()
        }
        doc.setProjection(.max)
        _ = try await doc.renderCurrent()
        var bytes = await service.cachedTextureBytes()
        XCTAssertEqual(bytes, 4 * 256)
        let projected = await service.cachedProjectionBytes()
        XCTAssertGreaterThan(projected, 0)

        await service.setTextureBudget(600)
        bytes = await service.cachedTextureBytes()
        XCTAssertEqual(bytes, 512, "two planes fit, the oldest two go")
        let budget = await service.textureBudgetBytes
        XCTAssertEqual(budget, 600)

        await service.setTextureBudget(0)
        bytes = await service.cachedTextureBytes()
        let projectedAfter = await service.cachedProjectionBytes()
        XCTAssertEqual(bytes, 0)
        XCTAssertEqual(projectedAfter, 0)
    }
}
