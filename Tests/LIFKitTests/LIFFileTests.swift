import XCTest
@testable import LIFKit

final class LIFFileTests: XCTestCase {
    private var tmp: [URL] = []

    override func tearDown() {
        tmp.forEach { try? FileManager.default.removeItem(at: $0) }
        tmp = []
        super.tearDown()
    }

    private func write(_ data: Data) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("odak-\(UUID().uuidString).lif")
        try data.write(to: u)
        tmp.append(u)
        return u
    }

    private typealias X = SyntheticSeriesXML

    /// 4x3, 2 channels, Z=2, 8-bit; byte at offset i has value i.
    private func eightBitFile() throws -> LIFFile {
        let xml = X.document(X.series(name: "a", memory: "M1", size: 48,
            channels: [.init(bits: 8, inc: 0), .init(bits: 8, inc: 12)],
            dims: [.init(id: 1, count: 4, inc: 1), .init(id: 2, count: 3, inc: 4), .init(id: 3, count: 2, inc: 24)]))
        let bytes = Data((0..<48).map { UInt8($0) })
        return try LIFFile(url: write(SyntheticLIF.make(xml: xml, blocks: [("M1", bytes)])))
    }

    func testPlaneSamples() throws {
        let f = try eightBitFile()
        XCTAssertTrue(f.unreadable.isEmpty)
        let p = try f.plane(series: 0, channel: 1, z: 1)
        XCTAssertEqual(p.sample(x: 3, y: 2), 12 + 24 + 2 * 4 + 3)
        XCTAssertEqual(p.sample(x: 0, y: 0), 36)
        XCTAssertEqual(try f.plane(series: 0, channel: 0, z: 0).sample(x: 1, y: 1), 5)
    }

    func testZOutOfRangeThrows() throws {
        let f = try eightBitFile()
        XCTAssertThrowsError(try f.plane(series: 0, channel: 0, z: 2)) {
            guard case LIFError.outOfRange = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try f.plane(series: 0, channel: 2, z: 0))
        XCTAssertThrowsError(try f.plane(series: 5, channel: 0, z: 0))
    }

    func testSinglePlaneSeriesOnlyZ0() throws {
        let xml = X.document(X.series(name: "a", memory: "M1", size: 12,
            channels: [.init(bits: 8, inc: 0)],
            dims: [.init(id: 1, count: 4, inc: 1), .init(id: 2, count: 3, inc: 4)]))
        let f = try LIFFile(url: write(SyntheticLIF.make(xml: xml, blocks: [("M1", Data(repeating: 7, count: 12))])))
        XCTAssertEqual(try f.plane(series: 0, channel: 0, z: 0).sample(x: 2, y: 2), 7)
        XCTAssertThrowsError(try f.plane(series: 0, channel: 0, z: 1)) {
            guard case LIFError.outOfRange = $0 else { return XCTFail("\($0)") }
        }
    }

    func testSixteenBitSample() throws {
        let xml = X.document(X.series(name: "a", memory: "M1", size: 24,
            channels: [.init(bits: 12, inc: 0)],
            dims: [.init(id: 1, count: 4, inc: 2), .init(id: 2, count: 3, inc: 8)]))
        var bytes = Data(repeating: 0, count: 24)
        bytes[1 * 8 + 1 * 2] = 0xff   // (x:1, y:1) = 0x0fff
        bytes[1 * 8 + 1 * 2 + 1] = 0x0f
        let f = try LIFFile(url: write(SyntheticLIF.make(xml: xml, blocks: [("M1", bytes)])))
        let p = try f.plane(series: 0, channel: 0, z: 0)
        XCTAssertEqual(p.bytesPerSample, 2)
        XCTAssertEqual(p.sample(x: 1, y: 1), 4095)
        XCTAssertEqual(p.sample(x: 0, y: 0), 0)
        let h = try f.histogram(series: 0, channel: 0, z: 0)
        XCTAssertEqual(h[255], 1)   // 4095 >> 4
        XCTAssertEqual(h[0], 11)
    }

    func testTruncatedBlockMarksSeriesUnreadable() throws {
        let big = X.series(name: "big", memory: "M1", size: 1_048_576,
            channels: [.init(bits: 8, inc: 0)],
            dims: [.init(id: 1, count: 1024, inc: 1), .init(id: 2, count: 1024, inc: 1024)])
        let ok = X.series(name: "ok", memory: "M2", size: 12,
            channels: [.init(bits: 8, inc: 0)],
            dims: [.init(id: 1, count: 4, inc: 1), .init(id: 2, count: 3, inc: 4)])
        let missing = X.series(name: "gone", memory: "M3", size: 12,
            channels: [.init(bits: 8, inc: 0)],
            dims: [.init(id: 1, count: 4, inc: 1), .init(id: 2, count: 3, inc: 4)])
        let xml = X.document(big, ok, missing)
        let f = try LIFFile(url: write(SyntheticLIF.make(xml: xml, blocks: [
            ("M1", Data(repeating: 1, count: 100)), ("M2", Data(repeating: 2, count: 12))])))
        guard case .truncated = f.unreadable[0] else { return XCTFail("\(String(describing: f.unreadable[0]))") }
        XCTAssertEqual(f.unreadable[2], .missingBlock("M3"))
        XCTAssertNil(f.unreadable[1])
        XCTAssertThrowsError(try f.plane(series: 0, channel: 0, z: 0))
        XCTAssertEqual(try f.plane(series: 1, channel: 0, z: 0).sample(x: 0, y: 0), 2)
    }

    /// A file cut mid-payload (an interrupted copy) opens: intact series read, the cut one is truncated,
    /// and the one whose block never arrived is missing.
    func testFileCutMidBlockOpensIntactSeries() throws {
        let s = { (name: String, mem: String) in
            X.series(name: name, memory: mem, size: 12, channels: [.init(bits: 8, inc: 0)],
                     dims: [.init(id: 1, count: 4, inc: 1), .init(id: 2, count: 3, inc: 4)])
        }
        let full = SyntheticLIF.make(xml: X.document(s("a", "M1"), s("b", "M2"), s("c", "M3")), blocks: [
            ("M1", Data(repeating: 1, count: 12)), ("M2", Data(repeating: 2, count: 12)),
            ("M3", Data(repeating: 3, count: 12))])
        let blockTail = 4 + 4 + 1 + 8 + 1 + 4 + 2 * 2 + 12   // one whole "M3" block
        let f = try LIFFile(url: write(Data(full.prefix(full.count - blockTail - 5))))  // 5 bytes into M2's payload
        XCTAssertEqual(f.series.count, 3)
        XCTAssertNil(f.unreadable[0])
        XCTAssertEqual(try f.plane(series: 0, channel: 0, z: 0).sample(x: 3, y: 2), 1)
        guard case .truncated = f.unreadable[1] else { return XCTFail("\(String(describing: f.unreadable[1]))") }
        XCTAssertEqual(f.unreadable[2], .missingBlock("M3"))
        XCTAssertThrowsError(try f.plane(series: 1, channel: 0, z: 0))
    }

    func testHostileSizesDoNotTrap() throws {
        let xml = X.document(X.series(name: "evil", memory: "M1", size: 24,
            channels: [.init(bits: 16, inc: 0)],
            dims: [.init(id: 1, count: Int.max, inc: 2), .init(id: 2, count: 3, inc: 8)]))
        let f = try LIFFile(url: write(SyntheticLIF.make(xml: xml, blocks: [("M1", Data(repeating: 0, count: 24))])))
        XCTAssertEqual(f.unreadable[0], .outOfRange("size overflow"))
        XCTAssertThrowsError(try f.plane(series: 0, channel: 0, z: 0))
    }

    func testHistogramAndAutoContrast() throws {
        let xml = X.document(X.series(name: "a", memory: "M1", size: 256,
            channels: [.init(bits: 8, inc: 0)],
            dims: [.init(id: 1, count: 16, inc: 1), .init(id: 2, count: 16, inc: 16)]))
        let f = try LIFFile(url: write(SyntheticLIF.make(xml: xml, blocks: [("M1", Data((0..<256).map { UInt8($0) }))])))
        XCTAssertEqual(try f.histogram(series: 0, channel: 0, z: 0), [Int](repeating: 1, count: 256))
        let r = try f.autoContrast(series: 0, channel: 0, z: 0)
        XCTAssertLessThanOrEqual(abs(r.min - 0), 1)
        XCTAssertLessThanOrEqual(abs(r.max - 255), 1)
    }

    func testOpensRealSampleIfPresent() throws {
        let env = ProcessInfo.processInfo.environment["LIF_SAMPLE"] ?? ""
        try XCTSkipUnless(!env.isEmpty, "LIF_SAMPLE not set")
        let path = env
        let start = Date()
        let f = try LIFFile(url: URL(fileURLWithPath: path))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertEqual(f.series.count, 29)
        XCTAssertEqual(f.series[0].depth, 5)
        XCTAssertTrue(f.unreadable.isEmpty)
    }
}
